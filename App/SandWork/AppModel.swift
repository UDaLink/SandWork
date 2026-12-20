import Foundation
import SwiftUI
import AppKit
import Combine
import SandWorkKit

enum AISidebarTab: String, CaseIterable {
    case chat = "对话"
    case rules = "规则守卫"
}

enum DefaultAppLayoutStatus: Equatable {
    case idle
    case opening
    case needsAccessibility
    case needsScreenRecording
    case arranged(appName: String)
    case failed(String)
}

@MainActor
final class AppModel: ObservableObject {
    let paths: AppPaths
    let workspaceManager: WorkspaceManager
    let ruleStore: RuleStore
    let settingsStore: SettingsStore
    let conversationStore: ConversationStore
    let secretStore: SecretStore
    let speechReader: SpeechReader
    let voice: VoiceInputService
    let computerController: ComputerUseController

    // MARK: - Workspaces & files

    @Published var workspaces: [Workspace] = []
    @Published var selectedWorkspaceID: UUID?
    @Published var currentWorkspace: Workspace?
    @Published var selectedFileID: UUID?
    @Published var editorText: String = ""
    @Published var editorLoadedFileID: UUID?
    @Published var isEditorDirty: Bool = false
    @Published var previewRefreshToken = UUID()
    @Published var defaultAppStatus: DefaultAppLayoutStatus = .idle
    @Published var virtualAppWindowImage: CGImage?
    @Published var virtualAppWindowSize: CGSize = .zero
    @Published var virtualAppWindowPhase: VirtualAppWindowPhase = .none
    @Published var isImporting: Bool = false
    @Published var showRenameWorkspace = false
    @Published var renameWorkspaceText = ""
    @Published var showDeleteWorkspaceConfirm = false

    // MARK: - Sidebars

    @Published var showFileSidebar = true
    @Published var showAISidebar = true
    @Published var sidebarTab: AISidebarTab = .chat
    @Published var conversations: [Conversation] = []
    @Published var selectedConversationID: UUID?
    @Published var composerText: String = ""
    @Published var isRunning: Bool = false
    @Published var streamingText: String = ""
    @Published var activeToolNote: String?
    @Published var pendingConfirmation: ConfirmationRequest?
    @Published var handsFreeActive: Bool = false

    // MARK: - Computer takeover / virtual interface

    @Published var isComputerTakeoverActive: Bool = false
    @Published var pendingComputerTakeover: Bool = false
    @Published var computerActionLog: [String] = []
    @Published var computerPermissionRevision: Int = 0

    // MARK: - Rules & settings

    @Published var globalRules: [Rule] = []
    @Published var settings: AppSettings = AppSettings()

    // MARK: - Sheets & alerts

    @Published var errorMessage: String?
    @Published var infoMessage: String?
    @Published var pushPreview: PushPreview?
    @Published var pushFileID: UUID?
    @Published var showPushSheet = false
    @Published var versionDiff: VersionDiff?
    @Published var versionDiffTitle: String = ""
    @Published var showDiffSheet = false

    // MARK: - Private state

    private var lastSavedEditorText: String = ""
    private var generationTask: Task<Void, Never>?
    private var confirmationContinuation: CheckedContinuation<Bool, Never>?
    private var observedStamps: [String: String] = [:]
    private let defaultAppController = DefaultAppWindowController()
    private var defaultAppArrangementTask: Task<Void, Never>?
    private var dockAnchorScreenRect: NSRect?
    private var lastArrangedLayoutKey: String?
    private var hasPromptedAccessibility = false
    private var hasPromptedScreenRecording = false
    private weak var virtualManagedWindow: NSWindow?
    private var savedWindowLevel: NSWindow.Level?
    private var virtualWindowElevated = false
    private static let computerLogFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    init() {
        let paths = AppPaths()
        self.paths = paths
        do {
            self.workspaceManager = try WorkspaceManager(paths: paths)
            self.ruleStore = try RuleStore(paths: paths)
            self.settingsStore = try SettingsStore(paths: paths)
        } catch {
            fatalError("SandWork 无法初始化本地数据目录：\(error.localizedDescription)")
        }
        self.conversationStore = ConversationStore(paths: paths)
        self.secretStore = KeychainSecretStore()
        self.speechReader = SpeechReader()
        self.voice = VoiceInputService()
        self.computerController = ComputerUseController()

        self.settings = (try? settingsStore.load()) ?? AppSettings()
        self.globalRules = (try? ruleStore.load()) ?? []
        self.workspaces = (try? workspaceManager.listWorkspaces()) ?? []

        if workspaces.isEmpty {
            if let workspace = try? workspaceManager.createWorkspace(name: "我的工作区") {
                workspaces = [workspace]
            }
        }
        let initialID = settings.lastWorkspaceID.flatMap { id in workspaces.first { $0.id == id }?.id } ?? workspaces.first?.id
        if let initialID {
            Task { await selectWorkspaceAndLoad(initialID) }
        }

        voice.onVolatile = { [weak self] text in
            self?.handleVoiceVolatile(text)
        }
        voice.onFinal = { [weak self] text in
            self?.handleVoiceFinal(text)
        }
        HotKeyManager.shared.register(callback: { [weak self] in
            self?.toggleVoiceInput()
        }, stopTakeover: { [weak self] in
            self?.stopComputerTakeover(reason: "已通过快捷键 ⌃⌥⌘. 停止接管电脑。")
        })
        computerController.onAction = { [weak self] text in
            Task { @MainActor [weak self] in
                self?.appendComputerLog(text)
            }
        }
        computerController.beforeSyntheticInput = { [weak self] _ in
            let apply: @MainActor () -> Void = { [weak self] in
                self?.setSyntheticInputPassThrough(true)
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated { apply() }
            } else {
                DispatchQueue.main.sync {
                    MainActor.assumeIsolated { apply() }
                }
            }
        }
        computerController.afterSyntheticInput = { [weak self] in
            let apply: @MainActor () -> Void = { [weak self] in
                self?.setSyntheticInputPassThrough(false)
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated { apply() }
            } else {
                DispatchQueue.main.sync {
                    MainActor.assumeIsolated { apply() }
                }
            }
        }
        defaultAppController.onWindowLost = { [weak self] in
            guard let self else { return }
            self.defaultAppStatus = .idle
            self.lastArrangedLayoutKey = nil
        }
        defaultAppController.onVirtualFrame = { [weak self] image in
            self?.virtualAppWindowImage = image
        }
        defaultAppController.onVirtualPhaseChange = { [weak self] phase in
            guard let self else { return }
            self.virtualAppWindowPhase = phase
            if phase != .live {
                self.virtualAppWindowImage = nil
            }
        }
        defaultAppController.onVirtualWindowSizeChange = { [weak self] size in
            self?.virtualAppWindowSize = size
        }
        defaultAppController.onUserRestoredToDesktop = { [weak self] fileURL in
            self?.handleUserRestoredVirtualWindow(fileURL: fileURL)
        }
        defaultAppController.onRequestPreviewMode = { [weak self] in
            self?.setEditorMode(.preview)
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                               object: nil,
                                               queue: .main) { [weak self] _ in
            Task { @MainActor in
                await self?.handleAppBecameActive()
            }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                               object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.stopComputerTakeover(silent: true)
                self?.defaultAppController.shutdownRestoringAllWindows()
            }
        }
    }

    // MARK: - Derived state

    var selectedFile: WorkspaceFile? {
        guard let id = selectedFileID else { return nil }
        return currentWorkspace?.file(id: id)
    }

    var currentConversation: Conversation? {
        guard let id = selectedConversationID else { return nil }
        return conversations.first { $0.id == id }
    }

    var activeProviderConfig: AIProviderConfig? {
        settings.activeProvider
    }

    var selectedFileScopeIDs: Set<UUID> {
        Set(currentConversation?.fileIDs ?? [])
    }

    // MARK: - Workspace lifecycle

    func selectWorkspace(_ id: UUID) {
        Task { await selectWorkspaceAndLoad(id) }
    }

    private func selectWorkspaceAndLoad(_ id: UUID) async {
        if selectedWorkspaceID != id {
            await saveEditorIfNeededAsync()
        }
        selectedWorkspaceID = id
        await reloadWorkspace(workspaceID: id)
        settings.lastWorkspaceID = id
        try? settingsStore.save(settings)

        selectedConversationID = nil
        reloadConversations()
        if selectedFileID == nil || currentWorkspace?.file(id: selectedFileID!) == nil {
            selectedFileID = currentWorkspace?.files.first?.id
        }
        loadSelectedFile()
    }

    func reloadWorkspace(workspaceID: UUID? = nil) async {
        guard let id = workspaceID ?? selectedWorkspaceID else { return }
        let manager = workspaceManager
        let workspace: Workspace? = try? await Task.detached { try manager.workspace(id: id) }.value
        let all: [Workspace] = (try? await Task.detached { try manager.listWorkspaces() }.value) ?? workspaces
        guard selectedWorkspaceID == id else { return }
        if let workspace {
            currentWorkspace = workspace
        }
        workspaces = all
    }

    func createWorkspace() {
        let name = "工作区 \(workspaces.count + 1)"
        do {
            let workspace = try workspaceManager.createWorkspace(name: name)
            workspaces = try workspaceManager.listWorkspaces()
            selectedFileID = nil
            selectWorkspace(workspace.id)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func revealWorkspaceInFinder() {
        guard let id = selectedWorkspaceID else { return }
        let dir = paths.workspaceDirectory(id)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            NSWorkspace.shared.open(dir)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func beginRenameWorkspace() {
        renameWorkspaceText = currentWorkspace?.name ?? ""
        showRenameWorkspace = true
    }

    func confirmRenameWorkspace() {
        guard let id = selectedWorkspaceID else { return }
        let name = renameWorkspaceText
        showRenameWorkspace = false
        Task {
            do {
                try await Task.detached { [manager = workspaceManager] in
                    try manager.renameWorkspace(id: id, name: name)
                }.value
                await reloadWorkspace(workspaceID: id)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func deleteCurrentWorkspace() {
        guard let id = selectedWorkspaceID else { return }
        showDeleteWorkspaceConfirm = false
        Task {
            do {
                try await Task.detached { [manager = workspaceManager, store = conversationStore] in
                    try manager.deleteWorkspace(id: id)
                    _ = store
                }.value
                var remaining = (try? workspaceManager.listWorkspaces()) ?? []
                if remaining.isEmpty, let fresh = try? workspaceManager.createWorkspace(name: "我的工作区") {
                    remaining = [fresh]
                }
                workspaces = remaining
                selectedFileID = nil
                if let next = remaining.first?.id {
                    await selectWorkspaceAndLoad(next)
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: - Import & file selection

    func presentImportPanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "引用"
        panel.message = "选择要引用的文件或文件夹。SandWork 只会拷贝到工作区，不会修改源文件。"
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        Task { await importURLs(urls) }
    }

    func importURLs(_ urls: [URL]) async {
        guard let wsID = selectedWorkspaceID else { return }
        isImporting = true
        defer { isImporting = false }

        var files: [URL] = []
        let fm = FileManager.default
        for url in urls {
            var isDirectory: ObjCBool = false
            if fm.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
                if let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) {
                    for case let fileURL as URL in enumerator {
                        if (try? fileURL.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
                            files.append(fileURL)
                        }
                    }
                }
            } else {
                files.append(url)
            }
        }
        guard !files.isEmpty else { return }

        do {
            let imported = try await Task.detached { [manager = workspaceManager] in
                try manager.importFiles(files, into: wsID)
            }.value
            await reloadWorkspace(workspaceID: wsID)
            if selectedFileID == nil, let first = imported.first {
                selectedFileID = first.id
                loadSelectedFile()
            }
            infoMessage = "已引用 \(imported.count) 个文件（源文件未被修改）"
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func selectFile(_ id: UUID) {
        guard selectedFileID != id else { return }
        Task {
            await saveEditorIfNeededAsync()
            selectedFileID = id
            loadSelectedFile()
        }
    }

    func loadSelectedFile() {
        guard let ws = currentWorkspace, let fid = selectedFileID, let file = ws.file(id: fid) else {
            editorText = ""
            editorLoadedFileID = nil
            isEditorDirty = false
            defaultAppController.suspendCurrentPresentation()
            defaultAppStatus = .idle
            lastArrangedLayoutKey = nil
            virtualAppWindowImage = nil
            virtualAppWindowSize = .zero
            virtualAppWindowPhase = .none
            return
        }
        editorLoadedFileID = fid
        isEditorDirty = false
        editorText = ""
        lastSavedEditorText = ""
        previewRefreshToken = UUID()

        let manager = workspaceManager
        let wsID = ws.id
        if file.kind.opensInDefaultApp {
            let url = manager.workingCopyURL(workspaceID: wsID, file: file)
            observedStamps[stampKey(wsID, fid)] = FileOperations.modificationStamp(of: url)
        }
        if file.kind.isBuiltInEditable {
            Task.detached { [weak self] in
                let text = (try? manager.readWorkingText(workspaceID: wsID, fileID: fid)) ?? ""
                await MainActor.run {
                    guard let self, self.selectedFileID == fid, self.selectedWorkspaceID == wsID else { return }
                    self.editorText = text
                    self.lastSavedEditorText = text
                    self.isEditorDirty = false
                }
            }
        }
        scheduleEditorModeForSelectedFile(file: file, workspace: ws)
    }

    func refreshSelectedPreview() {
        previewRefreshToken = UUID()
    }

    // MARK: - Editing & snapshots

    func updateEditorText(_ text: String) {
        editorText = text
        isEditorDirty = text != lastSavedEditorText
    }

    func saveCurrentFile() {
        if let file = selectedFile, file.kind.isBuiltInEditable {
            Task { await saveEditorIfNeededAsync() }
        } else {
            manualSnapshot()
        }
    }

    func saveEditorIfNeededAsync() async {
        guard isEditorDirty,
              let ws = currentWorkspace,
              let fid = selectedFileID,
              let file = ws.file(id: fid),
              file.kind.isBuiltInEditable else { return }
        let text = editorText
        let wsID = ws.id
        do {
            let version: FileVersion? = try await Task.detached { [manager = workspaceManager] in
                try manager.saveWorkingText(text, workspaceID: wsID, fileID: fid, reason: .manualSave, actor: .user, summary: "手动保存")
            }.value
            isEditorDirty = false
            lastSavedEditorText = text
            await reloadWorkspace(workspaceID: wsID)
            if let version {
                infoMessage = "已保存并生成 \(version.label)"
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func manualSnapshot() {
        guard let ws = currentWorkspace, let fid = selectedFileID else { return }
        let wsID = ws.id
        Task {
            do {
                let version: FileVersion? = try await Task.detached { [manager = workspaceManager] in
                    try manager.snapshot(workspaceID: wsID, fileID: fid, reason: .manualSave, actor: .user, summary: "手动保存版本")
                }.value
                await reloadWorkspace(workspaceID: wsID)
                updateObservedStamp(for: fid, workspaceID: wsID)
                if let version {
                    infoMessage = "已生成 \(version.label)"
                } else {
                    infoMessage = "内容没有变化，无需生成新版本"
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func rollback(to versionID: UUID) {
        guard let ws = currentWorkspace, let fid = selectedFileID, let file = ws.file(id: fid) else { return }
        guard let target = file.versions.first(where: { $0.id == versionID }) else { return }
        let wsID = ws.id
        Task {
            await saveEditorIfNeededAsync()
            do {
                let newVersion: FileVersion = try await Task.detached { [manager = workspaceManager] in
                    try manager.rollback(workspaceID: wsID, fileID: fid, to: versionID)
                }.value
                await reloadWorkspace(workspaceID: wsID)
                updateObservedStamp(for: fid, workspaceID: wsID)
                loadSelectedFile()
                infoMessage = "已回滚到 \(target.label)，并生成 \(newVersion.label)"
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func compare(versionID: UUID) {
        guard let ws = currentWorkspace, let fid = selectedFileID, let file = ws.file(id: fid), let current = file.currentVersion else { return }
        guard versionID != current.id else {
            infoMessage = "这已经是当前版本"
            return
        }
        let wsID = ws.id
        Task {
            do {
                let diff: VersionDiff = try await Task.detached { [manager = workspaceManager] in
                    try manager.diff(workspaceID: wsID, fileID: fid, fromVersionID: versionID, toVersionID: current.id)
                }.value
                versionDiff = diff
                versionDiffTitle = "\(file.displayName) · \(diff.fromLabel) → \(diff.toLabel)"
                showDiffSheet = true
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func openInDefaultApp() {
        guard let ws = currentWorkspace, let file = selectedFile else { return }
        let url = workspaceManager.workingCopyURL(workspaceID: ws.id, file: file)
        guard FileManager.default.fileExists(atPath: url.path) else {
            errorMessage = "工作区副本不存在"
            return
        }
        observedStamps[stampKey(ws.id, file.id)] = FileOperations.modificationStamp(of: url)
        if (settings.editorMode == .appWindow || settings.editorMode == .sideBySide), file.kind.supportsContentModes {
            Task { await arrangeCurrentFileInDefaultApp(forceOpen: true) }
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - 内容区模式

    func setEditorMode(_ mode: EditorMode) {
        let previous = settings.editorMode
        guard previous != mode else {
            if mode == .virtual { elevateVirtualWindowIfNeeded() }
            return
        }
        settings.editorMode = mode
        try? settingsStore.save(settings)
        defaultAppArrangementTask?.cancel()
        defaultAppArrangementTask = nil
        switch previous {
        case .appWindow:
            if mode == .sideBySide {
                defaultAppController.restoreActiveVirtualWindow()
            } else {
                defaultAppController.parkActiveVirtualWindow()
            }
        case .sideBySide:
            defaultAppController.detach(restoreSplit: true)
        default:
            break
        }
        defaultAppStatus = .idle
        lastArrangedLayoutKey = nil
        dockAnchorScreenRect = nil
        virtualAppWindowImage = nil
        virtualAppWindowSize = .zero
        virtualAppWindowPhase = .none
        if mode == .virtual {
            elevateVirtualWindowIfNeeded()
        } else {
            restoreVirtualWindowPresentation()
        }
        guard mode == .appWindow || mode == .sideBySide,
              let file = selectedFile,
              file.kind.supportsContentModes else { return }
        Task { await arrangeCurrentFileInDefaultApp(forceOpen: true) }
    }

    // MARK: - 接管电脑 / 虚拟界面

    var computerPermissionsGranted: Bool {
        DefaultAppWindowController.isAccessibilityTrusted(prompt: false) && ScreenCaptureService.isAuthorized
    }

    func toggleComputerTakeover() {
        if isComputerTakeoverActive {
            stopComputerTakeover()
        } else {
            requestComputerTakeover()
        }
    }

    func requestComputerTakeover() {
        guard !isComputerTakeoverActive else { return }
        var missing: [String] = []
        if !DefaultAppWindowController.isAccessibilityTrusted(prompt: false) {
            _ = DefaultAppWindowController.isAccessibilityTrusted(prompt: true)
            missing.append("辅助功能")
        }
        if !ScreenCaptureService.isAuthorized {
            _ = ScreenCaptureService.requestAuthorization()
            missing.append("屏幕录制")
        }
        if settings.editorMode != .virtual {
            setEditorMode(.virtual)
        }
        if !missing.isEmpty {
            pendingComputerTakeover = true
            computerPermissionRevision += 1
            infoMessage = "接管电脑需要授权：\(missing.joined(separator: "、"))。请在系统设置中打开 SandWork 开关，完成后回到 SandWork 会自动开始接管。"
            return
        }
        activateComputerTakeover()
    }

    private func activateComputerTakeover() {
        pendingComputerTakeover = false
        syncComputerVisionSetting()
        computerController.setActive(true)
        isComputerTakeoverActive = true
        computerActionLog.removeAll()
        appendComputerLog("已接管电脑，等待你在对话框发送指令。")
        if settings.editorMode != .virtual {
            setEditorMode(.virtual)
        } else {
            elevateVirtualWindowIfNeeded()
        }
        computerPermissionRevision += 1
        if activeProviderConfig?.effectiveSupportsVision == true {
            infoMessage = "已接管电脑：AI 可操作整个桌面。点击“停止接管”或按 ⌃⌥⌘. 立即停止。"
        } else {
            infoMessage = "已接管电脑：当前模型未开启图片输入，AI 将只依赖控件树操作。点击“停止接管”或按 ⌃⌥⌘. 立即停止。"
        }
    }

    func stopComputerTakeover(reason: String? = nil, silent: Bool = false) {
        let wasActive = isComputerTakeoverActive || pendingComputerTakeover || computerController.isActive
        pendingComputerTakeover = false
        computerController.setActive(false)
        isComputerTakeoverActive = false
        restoreVirtualWindowPresentation()
        if wasActive {
            if !silent {
                appendComputerLog("已停止接管电脑。")
            }
            if isRunning {
                stopGeneration()
            }
            if !silent {
                infoMessage = reason ?? "已停止接管电脑。"
            }
        }
        computerPermissionRevision += 1
    }

    private func syncComputerVisionSetting() {
        computerController.setVisionEnabled(activeProviderConfig?.effectiveSupportsVision ?? false)
    }

    private func appendComputerLog(_ text: String) {
        let stamp = Self.computerLogFormatter.string(from: Date())
        computerActionLog.append("\(stamp) \(text)")
        if computerActionLog.count > 40 {
            computerActionLog.removeFirst(computerActionLog.count - 40)
        }
    }

    func elevateVirtualWindowIfNeeded() {
        guard isComputerTakeoverActive, settings.editorMode == .virtual else { return }
        guard let window = virtualManagedWindow ?? mainWindow else { return }
        virtualManagedWindow = window
        if !virtualWindowElevated {
            savedWindowLevel = window.level
            window.level = .floating
            window.collectionBehavior.insert(.canJoinAllSpaces)
            window.hidesOnDeactivate = false
            virtualWindowElevated = true
        }
        window.orderFrontRegardless()
    }

    private func restoreVirtualWindowPresentation() {
        guard let window = virtualManagedWindow else {
            virtualWindowElevated = false
            savedWindowLevel = nil
            return
        }
        window.ignoresMouseEvents = false
        if virtualWindowElevated {
            window.level = savedWindowLevel ?? .normal
            window.collectionBehavior.remove(.canJoinAllSpaces)
        }
        virtualManagedWindow = nil
        savedWindowLevel = nil
        virtualWindowElevated = false
    }

    private func setSyntheticInputPassThrough(_ active: Bool) {
        guard let window = virtualManagedWindow else { return }
        if isComputerTakeoverActive, settings.editorMode == .virtual, virtualWindowElevated {
            window.ignoresMouseEvents = active
        } else {
            window.ignoresMouseEvents = false
        }
    }

    func updateDockAnchor(_ screenRect: NSRect?) {
        if let old = dockAnchorScreenRect, let new = screenRect,
           abs(old.minX - new.minX) < 0.5,
           abs(old.minY - new.minY) < 0.5,
           abs(old.width - new.width) < 0.5,
           abs(old.height - new.height) < 0.5 {
            return
        }
        dockAnchorScreenRect = screenRect
        if settings.editorMode == .sideBySide {
            defaultAppController.updateDockAnchor(screenRect)
        }
    }

    func retryDefaultAppLayout() {
        if defaultAppStatus == .needsAccessibility {
            DefaultAppWindowController.openAccessibilitySettings()
        } else if defaultAppStatus == .needsScreenRecording {
            _ = ScreenCaptureService.requestAuthorization()
            ScreenCaptureService.openScreenRecordingSettings()
        } else {
            Task { await arrangeCurrentFileInDefaultApp(forceOpen: false) }
        }
    }

    func openAccessibilitySettings() {
        DefaultAppWindowController.openAccessibilitySettings()
    }

    func openScreenRecordingSettings() {
        _ = ScreenCaptureService.requestAuthorization()
        ScreenCaptureService.openScreenRecordingSettings()
    }

    // MARK: - 应用窗口区 interaction forwarding

    func virtualWindowMouseDown(at point: CGPoint, button: VirtualWindowMouseButton, clickCount: Int, modifiers: NSEvent.ModifierFlags) {
        defaultAppController.handleVirtualMouseDown(at: point, button: button, clickCount: clickCount, modifiers: modifiers)
    }

    func virtualWindowMouseDragged(at point: CGPoint, button: VirtualWindowMouseButton, modifiers: NSEvent.ModifierFlags) {
        defaultAppController.handleVirtualMouseDragged(at: point, button: button, modifiers: modifiers)
    }

    func virtualWindowMouseUp(at point: CGPoint, button: VirtualWindowMouseButton, clickCount: Int, modifiers: NSEvent.ModifierFlags) {
        defaultAppController.handleVirtualMouseUp(at: point, button: button, clickCount: clickCount, modifiers: modifiers)
    }

    func virtualWindowScroll(at point: CGPoint, deltaX: CGFloat, deltaY: CGFloat, precise: Bool, modifiers: NSEvent.ModifierFlags) {
        defaultAppController.handleVirtualScroll(at: point, deltaX: deltaX, deltaY: deltaY, precise: precise, modifiers: modifiers)
    }

    func virtualWindowInsertText(_ text: String) {
        defaultAppController.handleVirtualInsertText(text)
    }

    func virtualWindowKeyEvent(keyCode: UInt16, modifiers: NSEvent.ModifierFlags, isCommandLike: Bool) {
        defaultAppController.handleVirtualKeyEvent(keyCode: keyCode, modifiers: modifiers, isCommandLike: isCommandLike)
    }

    func reopenVirtualAppWindow() {
        defaultAppArrangementTask?.cancel()
        defaultAppArrangementTask = nil
        lastArrangedLayoutKey = nil
        defaultAppStatus = .opening
        virtualAppWindowPhase = .none
        virtualAppWindowImage = nil
        Task { await arrangeCurrentFileInDefaultApp(forceOpen: true) }
    }

    private func handleUserRestoredVirtualWindow(fileURL: URL) {
        guard settings.editorMode == .appWindow,
              let ws = currentWorkspace,
              let file = selectedFile else { return }
        let selectedURL = workspaceManager.workingCopyURL(workspaceID: ws.id, file: file).standardizedFileURL
        guard selectedURL == fileURL.standardizedFileURL else { return }
        settings.editorMode = .preview
        try? settingsStore.save(settings)
        defaultAppArrangementTask?.cancel()
        defaultAppArrangementTask = nil
        defaultAppStatus = .idle
        lastArrangedLayoutKey = nil
        virtualAppWindowImage = nil
        virtualAppWindowSize = .zero
        virtualAppWindowPhase = .none
    }

    private func handleAppBecameActive() async {
        computerPermissionRevision += 1
        if pendingComputerTakeover, !isComputerTakeoverActive, computerPermissionsGranted {
            activateComputerTakeover()
        }
        guard settings.editorMode == .appWindow || settings.editorMode == .sideBySide,
              let file = selectedFile,
              file.kind.supportsContentModes else { return }
        guard DefaultAppWindowController.isAccessibilityTrusted(prompt: false) else { return }
        if case .needsAccessibility = defaultAppStatus {
            await arrangeCurrentFileInDefaultApp(forceOpen: false)
        } else if case .needsScreenRecording = defaultAppStatus {
            if ScreenCaptureService.isAuthorized {
                await arrangeCurrentFileInDefaultApp(forceOpen: false)
            }
        } else if case .failed = defaultAppStatus {
            // Keep the error visible; the user can press 重试.
        }
    }

    private func scheduleEditorModeForSelectedFile(file: WorkspaceFile, workspace: Workspace) {
        let mode = settings.editorMode
        guard (mode == .appWindow || mode == .sideBySide), file.kind.supportsContentModes else {
            defaultAppArrangementTask?.cancel()
            defaultAppArrangementTask = nil
            defaultAppController.suspendCurrentPresentation()
            defaultAppStatus = .idle
            lastArrangedLayoutKey = nil
            virtualAppWindowImage = nil
            virtualAppWindowSize = .zero
            virtualAppWindowPhase = .none
            return
        }
        let url = workspaceManager.workingCopyURL(workspaceID: workspace.id, file: file)
        if mode == .appWindow, defaultAppController.isVirtualWindowActive(for: url) {
            return
        }
        let key = layoutKey(workspaceID: workspace.id, fileID: file.id, mode: mode)
        if mode == .sideBySide,
           lastArrangedLayoutKey == key,
           defaultAppController.managedElement != nil {
            defaultAppController.updateDockAnchor(dockAnchorScreenRect)
            return
        }
        if lastArrangedLayoutKey != nil || defaultAppController.hasActivePresentation {
            defaultAppArrangementTask?.cancel()
            defaultAppArrangementTask = nil
            if mode == .appWindow {
                defaultAppController.parkActiveVirtualWindow()
            } else {
                defaultAppController.detach(restoreSplit: true)
            }
            defaultAppStatus = .idle
            lastArrangedLayoutKey = nil
            virtualAppWindowImage = nil
            virtualAppWindowSize = .zero
            virtualAppWindowPhase = .none
        }
        Task { await arrangeCurrentFileInDefaultApp(forceOpen: true) }
    }

    private func arrangeCurrentFileInDefaultApp(forceOpen: Bool) async {
        guard let ws = currentWorkspace,
              let file = selectedFile,
              file.kind.supportsContentModes else { return }
        let mode = settings.editorMode
        guard mode == .appWindow || mode == .sideBySide else { return }
        let wsID = ws.id
        let fileID = file.id
        let url = workspaceManager.workingCopyURL(workspaceID: wsID, file: file)
        guard FileManager.default.fileExists(atPath: url.path) else {
            defaultAppStatus = .failed("工作区副本不存在")
            return
        }
        let key = layoutKey(workspaceID: wsID, fileID: fileID, mode: mode)
        if !forceOpen, mode == .sideBySide, lastArrangedLayoutKey == key, defaultAppController.managedElement != nil {
            defaultAppController.updateDockAnchor(dockAnchorScreenRect)
            return
        }

        defaultAppArrangementTask?.cancel()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            if !DefaultAppWindowController.isAccessibilityTrusted(prompt: false) {
                self.defaultAppStatus = .needsAccessibility
                self.lastArrangedLayoutKey = nil
                if !self.hasPromptedAccessibility {
                    self.hasPromptedAccessibility = true
                    _ = DefaultAppWindowController.isAccessibilityTrusted(prompt: true)
                }
                return
            }
            if mode == .appWindow && !ScreenCaptureService.isAuthorized {
                self.defaultAppStatus = .needsScreenRecording
                self.lastArrangedLayoutKey = nil
                if !self.hasPromptedScreenRecording {
                    self.hasPromptedScreenRecording = true
                    _ = ScreenCaptureService.requestAuthorization()
                }
                return
            }
            self.defaultAppStatus = .opening
            do {
                let info: DefaultAppInfo
                if mode == .appWindow, let parked = self.defaultAppController.parkedInfo(for: url) {
                    info = parked
                } else {
                    info = try await self.defaultAppController.openInDefaultApp(fileURL: url, activate: mode != .appWindow)
                }
                if Task.isCancelled { return }
                self.observedStamps[self.stampKey(wsID, fileID)] = FileOperations.modificationStamp(of: url)
                guard self.settings.editorMode == mode,
                      self.selectedWorkspaceID == wsID,
                      self.selectedFileID == fileID else { return }
                let window = self.mainWindow
                let appName = try await self.defaultAppController.attach(fileURL: url,
                                                                          mode: mode,
                                                                          info: info,
                                                                          sandWorkWindow: window,
                                                                          dockAnchor: self.dockAnchorScreenRect)
                if Task.isCancelled { return }
                guard self.settings.editorMode == mode,
                      self.selectedWorkspaceID == wsID,
                      self.selectedFileID == fileID else {
                    if mode == .sideBySide {
                        self.defaultAppController.detach(restoreSplit: true)
                    } else {
                        self.defaultAppController.parkActiveVirtualWindow()
                    }
                    return
                }
                self.defaultAppStatus = .arranged(appName: appName)
                self.lastArrangedLayoutKey = key
            } catch is CancellationError {
                return
            } catch {
                if Task.isCancelled { return }
                if case DefaultAppLayoutError.screenRecordingNotTrusted = error {
                    self.defaultAppStatus = .needsScreenRecording
                } else {
                    self.defaultAppStatus = .failed(error.localizedDescription)
                }
                self.lastArrangedLayoutKey = nil
            }
        }
        defaultAppArrangementTask = task
        await task.value
    }

    private func layoutKey(workspaceID: UUID, fileID: UUID, mode: EditorMode) -> String {
        "\(workspaceID.uuidString)|\(fileID.uuidString)|\(mode.rawValue)"
    }

    private var mainWindow: NSWindow? {
        NSApp.mainWindow ?? NSApp.windows.first { $0.isVisible && $0.canBecomeMain && !($0 is NSPanel) }
    }

    private func stampKey(_ workspaceID: UUID, _ fileID: UUID) -> String {
        "\(workspaceID.uuidString)|\(fileID.uuidString)"
    }

    private func updateObservedStamp(for fileID: UUID, workspaceID: UUID) {
        guard let ws = currentWorkspace, ws.id == workspaceID, let file = ws.files.first(where: { $0.id == fileID }) else { return }
        let url = workspaceManager.workingCopyURL(workspaceID: workspaceID, file: file)
        observedStamps[stampKey(workspaceID, fileID)] = FileOperations.modificationStamp(of: url)
    }

    /// Polls the selected Office working copy for saves made by the system default app.
    func monitorExternalChanges() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1))
            guard let wsID = selectedWorkspaceID,
                  let file = selectedFile,
                  file.kind.opensInDefaultApp,
                  let ws = currentWorkspace,
                  ws.id == wsID,
                  !isRunning else { continue }
            let url = workspaceManager.workingCopyURL(workspaceID: wsID, file: file)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            let key = stampKey(wsID, file.id)
            let stamp = FileOperations.modificationStamp(of: url)
            if let previous = observedStamps[key], previous != stamp {
                observedStamps[key] = stamp
                do {
                    let version: FileVersion? = try await Task.detached { [manager = workspaceManager] in
                        try manager.snapshot(workspaceID: wsID, fileID: file.id, reason: .externalSave, actor: .system, summary: "外部应用保存")
                    }.value
                    await reloadWorkspace(workspaceID: wsID)
                    if selectedFileID == file.id { refreshSelectedPreview() }
                    if let version {
                        infoMessage = "检测到 \(file.displayName) 在外部应用中保存，已生成 \(version.label)"
                    }
                } catch {
                    errorMessage = error.localizedDescription
                }
            } else {
                observedStamps[key] = stamp
            }
        }
    }

    // MARK: - Push

    func openPushSheet() {
        guard let ws = currentWorkspace, let fid = selectedFileID else { return }
        let wsID = ws.id
        Task {
            await saveEditorIfNeededAsync()
            do {
                let preview: PushPreview = try await Task.detached { [manager = workspaceManager] in
                    try manager.previewPush(workspaceID: wsID, fileID: fid)
                }.value
                pushPreview = preview
                pushFileID = fid
                showPushSheet = true
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func performPush(mode: PushMode, replaceConfirmed: Bool) async -> Bool {
        guard let ws = currentWorkspace, let fid = pushFileID ?? selectedFileID else { return false }
        let wsID = ws.id
        do {
            let result: PushResult = try await Task.detached { [manager = workspaceManager] in
                try manager.push(workspaceID: wsID, fileID: fid, mode: mode, replaceConfirmed: replaceConfirmed)
            }.value
            showPushSheet = false
            pushPreview = nil
            pushFileID = nil
            await reloadWorkspace(workspaceID: wsID)
            updateObservedStamp(for: fid, workspaceID: wsID)
            var message = "已推送（\(mode.displayName)）：\(result.destinationURL.path)"
            if let backup = result.backupURL {
                message += "\n原文件备份：\(backup.path)"
            }
            infoMessage = message
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    // MARK: - Conversations

    func reloadConversations() {
        guard let wsID = selectedWorkspaceID else {
            conversations = []
            selectedConversationID = nil
            return
        }
        var list = (try? conversationStore.list(workspaceID: wsID)) ?? []
        if list.isEmpty {
            let fileIDs = selectedFileID.map { [$0] } ?? []
            if let created = try? conversationStore.create(workspaceID: wsID, fileIDs: fileIDs) {
                list = [created]
            }
        }
        conversations = list
        if selectedConversationID == nil || !list.contains(where: { $0.id == selectedConversationID }) {
            selectedConversationID = list.first?.id
        }
    }

    func selectConversation(_ id: UUID) {
        guard !isRunning else { return }
        selectedConversationID = id
        streamingText = ""
    }

    func newConversation() {
        guard let wsID = selectedWorkspaceID, !isRunning else { return }
        do {
            let conversation = try conversationStore.create(workspaceID: wsID, fileIDs: selectedFileID.map { [$0] } ?? [])
            conversations.insert(conversation, at: 0)
            selectedConversationID = conversation.id
            streamingText = ""
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func deleteCurrentConversation() {
        guard !isRunning, let conversation = currentConversation else { return }
        do {
            try conversationStore.delete(conversation)
            conversations.removeAll { $0.id == conversation.id }
            if conversations.isEmpty {
                reloadConversations()
            } else {
                selectedConversationID = conversations.first?.id
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func updateCurrentConversation(_ mutate: (inout Conversation) -> Void) {
        guard let id = selectedConversationID, let index = conversations.firstIndex(where: { $0.id == id }) else { return }
        mutate(&conversations[index])
        conversations[index].updatedAt = Date()
        try? conversationStore.save(conversations[index])
    }

    func replaceConversation(_ conversation: Conversation) {
        if let index = conversations.firstIndex(where: { $0.id == conversation.id }) {
            conversations[index] = conversation
        } else {
            conversations.insert(conversation, at: 0)
        }
        try? conversationStore.save(conversation)
    }

    func toggleScope(fileID: UUID) {
        guard !isRunning else { return }
        updateCurrentConversation { conversation in
            if let index = conversation.fileIDs.firstIndex(of: fileID) {
                conversation.fileIDs.remove(at: index)
            } else {
                conversation.fileIDs.append(fileID)
            }
        }
    }

    // MARK: - Rules

    func addGlobalRule(title: String, content: String) {
        do {
            _ = try ruleStore.add(title: title, content: content)
            globalRules = try ruleStore.load()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func updateGlobalRule(_ rule: Rule) {
        guard let index = globalRules.firstIndex(where: { $0.id == rule.id }) else { return }
        globalRules[index] = rule
        try? ruleStore.save(globalRules)
    }

    func deleteGlobalRule(id: UUID) {
        globalRules.removeAll { $0.id == id }
        try? ruleStore.save(globalRules)
    }

    func toggleGlobalRule(id: UUID) {
        guard let index = globalRules.firstIndex(where: { $0.id == id }) else { return }
        globalRules[index].isEnabled.toggle()
        try? ruleStore.save(globalRules)
    }

    func addSessionRule(title: String, content: String) {
        let rule = Rule(title: title.isEmpty ? "未命名规则" : title, content: content)
        updateCurrentConversation { $0.sessionRules.append(rule) }
    }

    func updateSessionRule(_ rule: Rule) {
        updateCurrentConversation { conversation in
            if let index = conversation.sessionRules.firstIndex(where: { $0.id == rule.id }) {
                conversation.sessionRules[index] = rule
            }
        }
    }

    func deleteSessionRule(id: UUID) {
        updateCurrentConversation { $0.sessionRules.removeAll { $0.id == id } }
    }

    func toggleSessionRule(id: UUID) {
        updateCurrentConversation { conversation in
            if let index = conversation.sessionRules.firstIndex(where: { $0.id == id }) {
                conversation.sessionRules[index].isEnabled.toggle()
            }
        }
    }

    // MARK: - AI chat

    func sendMessage(_ rawText: String? = nil) {
        let text = (rawText ?? composerText).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isRunning else { return }
        guard let ws = currentWorkspace, let conversation = currentConversation else { return }
        guard let config = activeProviderConfig else {
            errorMessage = "请先在“设置 → 模型”中添加并选择模型提供商。"
            return
        }
        let provider: AIProvider
        do {
            provider = try AIClientFactory.makeProvider(config: config, secretStore: secretStore)
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        if rawText == nil {
            composerText = ""
        }
        var updated = conversation
        updated.messages.append(.user(text))
        updated.updatedAt = Date()
        replaceConversation(updated)

        streamingText = ""
        activeToolNote = nil
        isRunning = true

        let wsID = ws.id
        let rulesSnapshot = globalRules
        computerController.setVisionEnabled(config.effectiveSupportsVision)
        let runner = AgentRunner(manager: workspaceManager, maxIterations: settings.maxToolIterations)
        generationTask = Task { [weak self] in
            guard let self else { return }
            let stream = runner.run(workspaceID: wsID,
                                    conversation: updated,
                                    globalRules: rulesSnapshot,
                                    provider: provider,
                                    computerController: self.computerController) { [weak self] request in
                guard let self else { return false }
                return await self.askConfirmation(request)
            }
            do {
                for try await event in stream {
                    switch event {
                    case .textDelta(let delta):
                        self.streamingText += delta
                    case .toolStarted(let name, let detail):
                        self.activeToolNote = "正在执行 \(name)：\(detail)"
                    case .toolFinished(let name, let summary):
                        self.activeToolNote = "\(name)：\(summary)"
                    case .contextCompacted(let omittedMessages):
                        self.activeToolNote = "已自动压缩较早上下文：省略 \(omittedMessages) 条旧消息以节省 Token（界面完整记录仍保留）"
                    case .turnCompleted(let result):
                        await self.finishTurn(result)
                    }
                }
            } catch {
                self.errorMessage = error.localizedDescription
            }
            self.isRunning = false
            self.generationTask = nil
        }
    }

    private func askConfirmation(_ request: ConfirmationRequest) async -> Bool {
        await withCheckedContinuation { continuation in
            self.pendingConfirmation = request
            self.confirmationContinuation = continuation
        }
    }

    func resolveConfirmation(_ approved: Bool) {
        let continuation = confirmationContinuation
        confirmationContinuation = nil
        pendingConfirmation = nil
        continuation?.resume(returning: approved)
    }

    func stopGeneration() {
        generationTask?.cancel()
        speechReader.stop()
    }

    private func finishTurn(_ result: AgentTurnResult) async {
        replaceConversation(result.conversation)
        streamingText = ""
        activeToolNote = nil
        let wsID = result.conversation.workspaceID
        await reloadWorkspace(workspaceID: wsID)
        if let selectedFileID, result.changedFileIDs.contains(selectedFileID) {
            updateObservedStamp(for: selectedFileID, workspaceID: wsID)
            if selectedFile?.kind.isBuiltInEditable == true {
                loadSelectedFile()
            } else {
                refreshSelectedPreview()
            }
        }
        if let error = result.errorMessage {
            if error == "已停止生成。" {
                infoMessage = error
            } else {
                errorMessage = error
            }
        } else if !result.newVersions.isEmpty {
            let labels = result.newVersions.map(\.label).joined(separator: "、")
            infoMessage = "AI 已修改文件并生成版本：\(labels)"
        }
        if settings.voice.readRepliesAloud, result.errorMessage == nil, !result.finalText.isEmpty {
            speechReader.speak(result.finalText)
        }
    }

    // MARK: - Voice

    func toggleVoiceInput() {
        if voice.isListening || voice.isPreparing {
            Task { await voice.stop() }
        } else {
            Task { await voice.start(localeIdentifier: settings.voice.localeIdentifier) }
        }
    }

    func toggleHandsFree() {
        if handsFreeActive {
            handsFreeActive = false
            settings.voice.handsFreeEnabled = false
            try? settingsStore.save(settings)
            if voice.isListening || voice.isPreparing {
                Task { await voice.stop() }
            }
        } else {
            handsFreeActive = true
            settings.voice.handsFreeEnabled = true
            try? settingsStore.save(settings)
            speechReader.stop()
            if !voice.isListening && !voice.isPreparing {
                Task { await voice.start(localeIdentifier: settings.voice.localeIdentifier) }
            }
        }
    }

    private func handleVoiceVolatile(_ text: String) {
        guard handsFreeActive, !text.isEmpty else { return }
        // Barge-in: any speech while the AI is speaking or generating interrupts it.
        if speechReader.isSpeaking {
            speechReader.stop()
        }
        if isRunning {
            stopGeneration()
        }
    }

    private func handleVoiceFinal(_ text: String) {
        if handsFreeActive {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            Task { [weak self] in
                guard let self else { return }
                var waited = 0
                while self.isRunning && waited < 30 {
                    try? await Task.sleep(for: .milliseconds(100))
                    waited += 1
                }
                self.sendMessage(trimmed)
            }
        } else {
            composerText += text
        }
    }

    // MARK: - Settings & providers

    func persistSettings() {
        try? settingsStore.save(settings)
    }

    func setMaxToolIterations(_ value: Int) {
        let clamped = AppSettings.clampedMaxToolIterations(value)
        guard settings.maxToolIterations != clamped else { return }
        settings.maxToolIterations = clamped
        persistSettings()
    }

    func loadAPIKey(for config: AIProviderConfig) -> String {
        ((try? secretStore.secret(for: config.secretID)) ?? nil) ?? ""
    }

    func saveProvider(_ config: AIProviderConfig, apiKey: String) {
        do {
            try secretStore.setSecret(apiKey.isEmpty ? nil : apiKey, for: config.secretID)
            if let index = settings.providers.firstIndex(where: { $0.id == config.id }) {
                settings.providers[index] = config
            } else {
                settings.providers.append(config)
            }
            if settings.activeProviderID == nil {
                settings.activeProviderID = config.id
            }
            try settingsStore.save(settings)
            if settings.activeProviderID == config.id {
                syncComputerVisionSetting()
            }
            infoMessage = "已保存模型提供商：\(config.name)"
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func deleteProvider(_ config: AIProviderConfig) {
        try? secretStore.setSecret(nil, for: config.secretID)
        settings.providers.removeAll { $0.id == config.id }
        if settings.activeProviderID == config.id {
            settings.activeProviderID = settings.providers.first?.id
        }
        try? settingsStore.save(settings)
    }

    func setActiveProvider(_ id: UUID) {
        settings.activeProviderID = id
        try? settingsStore.save(settings)
        syncComputerVisionSetting()
    }
}