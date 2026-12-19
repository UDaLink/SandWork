import Foundation
import SwiftUI
import AppKit
import Combine
import SandWorkKit

enum AISidebarTab: String, CaseIterable {
    case chat = "对话"
    case rules = "规则守卫"
}

@MainActor
final class AppModel: ObservableObject {
    let paths: AppPaths
    let workspaceManager: WorkspaceManager
    let ruleStore: RuleStore
    let settingsStore: SettingsStore
    let conversationStore: ConversationStore
    let secretStore: SecretStore
    let agentRunner: AgentRunner
    let speechReader: SpeechReader
    let voice: VoiceInputService

    // MARK: - Workspaces & files

    @Published var workspaces: [Workspace] = []
    @Published var selectedWorkspaceID: UUID?
    @Published var currentWorkspace: Workspace?
    @Published var selectedFileID: UUID?
    @Published var editorText: String = ""
    @Published var editorLoadedFileID: UUID?
    @Published var isEditorDirty: Bool = false
    @Published var previewText: String = ""
    @Published var isPreviewTruncated: Bool = false
    @Published var isLoadingPreview: Bool = false
    @Published var isImporting: Bool = false
    @Published var showRenameWorkspace = false
    @Published var renameWorkspaceText = ""
    @Published var showDeleteWorkspaceConfirm = false

    // MARK: - AI sidebar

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
        self.agentRunner = AgentRunner(manager: self.workspaceManager)
        self.speechReader = SpeechReader()
        self.voice = VoiceInputService()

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
        HotKeyManager.shared.register { [weak self] in
            self?.toggleVoiceInput()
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
            previewText = ""
            isLoadingPreview = false
            return
        }
        editorLoadedFileID = fid
        isEditorDirty = false
        editorText = ""
        lastSavedEditorText = ""
        previewText = ""
        isPreviewTruncated = false
        isLoadingPreview = !file.kind.isBuiltInEditable && file.kind != .other

        let manager = workspaceManager
        let wsID = ws.id
        if file.kind.opensInDefaultApp {
            let url = manager.workingCopyURL(workspaceID: wsID, file: file)
            observedStamps[stampKey(wsID, fid)] = FileOperations.modificationStamp(of: url)
        }
        Task.detached { [weak self] in
            if file.kind.isBuiltInEditable {
                let text = (try? manager.readWorkingText(workspaceID: wsID, fileID: fid)) ?? ""
                await MainActor.run {
                    guard let self, self.selectedFileID == fid, self.selectedWorkspaceID == wsID else { return }
                    self.editorText = text
                    self.lastSavedEditorText = text
                    self.isEditorDirty = false
                }
            } else if file.kind != .other {
                let text = (try? manager.readWorkingText(workspaceID: wsID, fileID: fid)) ?? ""
                await MainActor.run {
                    guard let self, self.selectedFileID == fid, self.selectedWorkspaceID == wsID else { return }
                    let limit = 200_000
                    self.previewText = text.count > limit ? String(text.prefix(limit)) : text
                    self.isPreviewTruncated = text.count > limit
                    self.isLoadingPreview = false
                }
            }
        }
    }

    func refreshSelectedPreview() {
        guard let file = selectedFile, !file.kind.isBuiltInEditable, file.kind != .other else { return }
        let manager = workspaceManager
        guard let wsID = selectedWorkspaceID else { return }
        let fid = file.id
        isLoadingPreview = true
        Task.detached { [weak self] in
            let text = (try? manager.readWorkingText(workspaceID: wsID, fileID: fid)) ?? ""
            await MainActor.run {
                guard let self, self.selectedFileID == fid, self.selectedWorkspaceID == wsID else { return }
                let limit = 200_000
                self.previewText = text.count > limit ? String(text.prefix(limit)) : text
                self.isPreviewTruncated = text.count > limit
                self.isLoadingPreview = false
            }
        }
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
        NSWorkspace.shared.open(url)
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
        let runner = agentRunner
        generationTask = Task { [weak self] in
            guard let self else { return }
            let stream = runner.run(workspaceID: wsID,
                                    conversation: updated,
                                    globalRules: rulesSnapshot,
                                    provider: provider) { [weak self] request in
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
    }
}