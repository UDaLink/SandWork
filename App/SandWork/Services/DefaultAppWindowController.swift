import AppKit
import ApplicationServices
import CoreGraphics
import SandWorkKit

struct DefaultAppInfo {
    let appURL: URL
    let appName: String
    let bundleIdentifier: String?
}

enum DefaultAppLayoutError: LocalizedError {
    case noDefaultApplication
    case accessibilityNotTrusted
    case screenRecordingNotTrusted
    case appDidNotLaunch(String)
    case windowNotFound(String, Int)

    var errorDescription: String? {
        switch self {
        case .noDefaultApplication:
            return "这个文件没有可用的默认应用"
        case .accessibilityNotTrusted:
            return "需要“辅助功能”权限才能使用应用窗口区或并排默认应用窗口"
        case .screenRecordingNotTrusted:
            return "需要“屏幕录制”权限才能在应用窗口区显示默认应用窗口"
        case .appDidNotLaunch(let name):
            return "默认应用“\(name)”没有成功启动"
        case .windowNotFound(let name, let count):
            if count > 1 {
                return "没有在“\(name)”中找到当前文件的窗口"
            }
            return "没有找到“\(name)”的窗口"
        }
    }
}

/// Lifecycle phase of the virtual app window shown in 应用窗口区.
enum VirtualAppWindowPhase: Equatable {
    case none
    case live
    case closed
    case fullScreen
    case dialog
}

enum VirtualTrafficLight {
    case close
    case minimize
    case zoom
}

enum VirtualWindowMouseButton {
    case left
    case right
    case other
}

/// Drives the default application's real window for both 应用窗口区 and 并排 modes.
///
/// In 应用窗口区 mode the real window is minimized to the Dock and a live, interactive
/// single-window capture is embedded in SandWork's content pane. The real window is only
/// temporarily restored off-screen while user input is being forwarded to it.
/// In 并排 mode the existing Accessibility-driven left/right tiling is kept.
@MainActor
final class DefaultAppWindowController {
    // MARK: - Callbacks

    var onWindowLost: (() -> Void)?
    var onVirtualFrame: ((CGImage) -> Void)?
    var onVirtualPhaseChange: ((VirtualAppWindowPhase) -> Void)?
    var onVirtualWindowSizeChange: ((CGSize) -> Void)?
    var onUserRestoredToDesktop: ((URL) -> Void)?
    var onRequestPreviewMode: (() -> Void)?

    // MARK: - Active managed window

    private(set) var managedElement: AXUIElement?
    private(set) var managedFileURL: URL?
    private(set) var managedAppName: String?
    private(set) var layoutMode: EditorMode = .preview

    private var managedPID: pid_t?
    private var managedAppInfo: DefaultAppInfo?
    private weak var weakSandWorkWindow: NSWindow?
    private var timer: Timer?

    // MARK: - 并排 state

    private var splitRestoreFrame: NSRect?
    private var splitAppliedFrame: NSRect?
    private var managedOriginalFrame: CGRect?
    private var managedAppliedFrame: CGRect?
    private var lastRequestedFrame: CGRect?
    private var lastKnownFrame: CGRect?

    // MARK: - 应用窗口区 state

    private struct ActiveVirtualWindow {
        var element: AXUIElement
        let pid: pid_t
        let appName: String
        let info: DefaultAppInfo
        let fileURL: URL
        let originalFrame: CGRect
        let windowNumber: CGWindowID?
        var isMinimizedByController: Bool = true
        var isInputSession: Bool = false
        var isDialogPresented: Bool = false
        var isFullScreen: Bool = false
        var fullScreenRequestedAt: Date?
        var isClosed: Bool = false
    }

    private struct ParkedWindow {
        let element: AXUIElement
        let pid: pid_t
        let appName: String
        let info: DefaultAppInfo
        let fileURL: URL
        let originalFrame: CGRect
        var isMinimizedByController: Bool
    }

    private var activeVirtual: ActiveVirtualWindow?
    private var parkedWindows: [String: ParkedWindow] = [:]
    private var virtualPhase: VirtualAppWindowPhase = .none
    private var virtualCapture: VirtualAppWindowCapture?
    private var virtualWindowSize: CGSize = .zero
    private var trafficButtonRects: [VirtualTrafficLight: CGRect] = [:]
    private var suppressMouseUntilUp = false
    private var virtualMouseIsDown = false
    private var reactivationGeneration = 0
    private var inputIdleTask: Task<Void, Never>?
    private var sandWorkRaisedForInput = false
    private var savedSandWorkLevelForInput: NSWindow.Level?

    // MARK: - Permissions

    static func isAccessibilityTrusted(prompt: Bool) -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Default application

    func defaultAppInfo(for fileURL: URL) -> DefaultAppInfo? {
        guard let appURL = NSWorkspace.shared.urlForApplication(toOpen: fileURL) else { return nil }
        let bundle = Bundle(url: appURL)
        let name = (bundle?.localizedInfoDictionary?["CFBundleDisplayName"] as? String)
            ?? (bundle?.localizedInfoDictionary?["CFBundleName"] as? String)
            ?? (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? FileManager.default.displayName(atPath: appURL.path)
        return DefaultAppInfo(appURL: appURL, appName: name, bundleIdentifier: bundle?.bundleIdentifier)
    }

    func openInDefaultApp(fileURL: URL, activate: Bool = true) async throws -> DefaultAppInfo {
        guard let info = defaultAppInfo(for: fileURL) else {
            throw DefaultAppLayoutError.noDefaultApplication
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = activate
        configuration.addsToRecentItems = false
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            NSWorkspace.shared.open([fileURL], withApplicationAt: info.appURL, configuration: configuration) { _, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
        return info
    }

    /// Whether SandWork is currently presenting or arranging any default-app window.
    var hasActivePresentation: Bool {
        activeVirtual != nil || managedElement != nil || layoutMode == .sideBySide
    }

    /// Whether the currently presented virtual window belongs to `fileURL`.
    func isVirtualWindowActive(for fileURL: URL) -> Bool {
        guard layoutMode == .appWindow, let record = activeVirtual, !record.isClosed else { return false }
        return record.fileURL.standardizedFileURL == fileURL.standardizedFileURL
    }

    /// Returns the default-app info when a window for this file is already parked in the Dock.
    func parkedInfo(for fileURL: URL) -> DefaultAppInfo? {
        let key = parkedKey(fileURL)
        guard let parked = parkedWindows[key] else { return nil }
        if !windowStillExists(parked.element, pid: parked.pid) {
            parkedWindows.removeValue(forKey: key)
            return nil
        }
        return parked.info
    }

    // MARK: - Attach / detach

    func attach(fileURL: URL,
                mode: EditorMode,
                info: DefaultAppInfo,
                sandWorkWindow: NSWindow?,
                dockAnchor: NSRect?) async throws -> String {
        guard mode == .appWindow || mode == .sideBySide else {
            throw DefaultAppLayoutError.accessibilityNotTrusted
        }
        guard Self.isAccessibilityTrusted(prompt: false) else {
            throw DefaultAppLayoutError.accessibilityNotTrusted
        }
        if mode == .appWindow && !ScreenCaptureService.isAuthorized {
            throw DefaultAppLayoutError.screenRecordingNotTrusted
        }
        switch mode {
        case .appWindow:
            return try await attachVirtualWindow(fileURL: fileURL, info: info, sandWorkWindow: sandWorkWindow)
        case .sideBySide:
            return try await attachSideBySide(fileURL: fileURL, info: info, sandWorkWindow: sandWorkWindow)
        default:
            throw DefaultAppLayoutError.accessibilityNotTrusted
        }
    }

    /// Keeps the current virtual window minimized in the Dock and stops presenting it.
    /// Used when switching to 预览 / 虚拟界面 or switching to another file.
    func parkActiveVirtualWindow() {
        cancelInputIdleTask()
        virtualCapture?.stop()
        virtualCapture = nil
        stopTimer()
        restoreSandWorkInputLevel()

        guard let record = activeVirtual else {
            layoutMode = .preview
            return
        }
        activeVirtual = nil
        managedElement = nil
        managedFileURL = nil
        managedAppName = nil
        managedAppInfo = nil
        managedPID = nil
        layoutMode = .preview
        virtualWindowSize = .zero
        trafficButtonRects.removeAll()
        onVirtualWindowSizeChange?(.zero)
        setVirtualPhase(.none)

        guard !record.isClosed, let element = resolvedElement(for: record) else {
            parkedWindows.removeValue(forKey: parkedKey(record.fileURL))
            return
        }
        if record.isDialogPresented || record.isFullScreen || record.isInputSession {
            // Leave the user's visible state alone for dialogs/full screen; for an active
            // input session put the window back into the Dock first.
            if record.isInputSession && !record.isDialogPresented && !record.isFullScreen {
                _ = setAXMinimized(element, true)
                setFrame(record.originalFrame, on: element)
            } else if record.isFullScreen {
                _ = AXUIElementSetAttributeValue(element, "AXFullScreen" as CFString, kCFBooleanFalse)
            } else if record.isDialogPresented {
                // The real window/dialog is on screen; park it back into the Dock as well.
                setFrame(record.originalFrame, on: element)
                _ = setAXMinimized(element, true)
            }
        } else {
            setFrame(record.originalFrame, on: element)
            _ = setAXMinimized(element, true)
        }
        parkedWindows[parkedKey(record.fileURL)] = ParkedWindow(
            element: element,
            pid: record.pid,
            appName: record.appName,
            info: record.info,
            fileURL: record.fileURL,
            originalFrame: record.originalFrame,
            isMinimizedByController: true
        )
    }

    /// Restores the active virtual window to its original on-screen frame (used when
    /// switching from 应用窗口区 to 并排, or before opening the same file in another way).
    func restoreActiveVirtualWindow() {
        cancelInputIdleTask()
        virtualCapture?.stop()
        virtualCapture = nil
        stopTimer()
        restoreSandWorkInputLevel()

        guard let record = activeVirtual else {
            layoutMode = .preview
            return
        }
        activeVirtual = nil
        managedElement = nil
        managedFileURL = nil
        managedAppName = nil
        managedAppInfo = nil
        managedPID = nil
        layoutMode = .preview
        virtualWindowSize = .zero
        trafficButtonRects.removeAll()
        onVirtualWindowSizeChange?(.zero)
        setVirtualPhase(.none)
        parkedWindows.removeValue(forKey: parkedKey(record.fileURL))

        guard let element = resolvedElement(for: record) else { return }
        if record.isFullScreen {
            _ = AXUIElementSetAttributeValue(element, "AXFullScreen" as CFString, kCFBooleanFalse)
        }
        _ = AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        setFrame(record.originalFrame, on: element)
    }

    /// Stops presenting the current file without restoring its app window.
    /// 应用窗口区 windows stay minimized in the Dock; 并排 restores its split layout.
    func suspendCurrentPresentation() {
        switch layoutMode {
        case .appWindow:
            parkActiveVirtualWindow()
        case .sideBySide:
            detach(restoreSplit: true)
        default:
            break
        }
    }

    /// Restores every real app window controlled by SandWork (called when SandWork quits).
    func shutdownRestoringAllWindows() {
        cancelInputIdleTask()
        virtualCapture?.stop()
        virtualCapture = nil
        stopTimer()
        restoreSandWorkInputLevel()

        if let record = activeVirtual {
            if let element = resolvedElement(for: record) {
                if record.isFullScreen {
                    _ = AXUIElementSetAttributeValue(element, "AXFullScreen" as CFString, kCFBooleanFalse)
                }
                setFrame(record.originalFrame, on: element)
                // WPS occasionally ignores the first deminimize while its window is
                // transitioning; retry briefly so quitting never leaves it stuck in the Dock.
                for attempt in 0..<5 {
                    _ = AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                    Thread.sleep(forTimeInterval: 0.06)
                    let stillMinimized = (attribute(element, kAXMinimizedAttribute as CFString) as? Bool) ?? false
                    if !stillMinimized { break }
                    if attempt == 2 {
                        NSRunningApplication(processIdentifier: record.pid)?.activate(options: [.activateAllWindows])
                    }
                }
            }
            activeVirtual = nil
        }
        for (_, parked) in parkedWindows {
            guard let app = NSRunningApplication(processIdentifier: parked.pid), !app.isTerminated else { continue }
            let windows = axWindows(pid: parked.pid)
            let baseName = parked.fileURL.deletingPathExtension().lastPathComponent
            let element = windows.first(where: { CFEqual($0, parked.element) })
                ?? windows.first(where: {
                    let role = axString($0, kAXRoleAttribute as CFString) ?? ""
                    let title = axString($0, kAXTitleAttribute as CFString) ?? ""
                    return role == "AXWindow" && !title.isEmpty && title.contains(baseName)
                })
            guard let element else { continue }
            if parked.isMinimizedByController {
                _ = AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            }
            setFrame(parked.originalFrame, on: element)
        }
        parkedWindows.removeAll()

        if layoutMode == .sideBySide {
            detach(restoreSplit: true)
        }
        managedElement = nil
        managedFileURL = nil
        managedAppName = nil
        managedAppInfo = nil
        managedPID = nil
        layoutMode = .preview
        virtualWindowSize = .zero
        trafficButtonRects.removeAll()
        if virtualPhase != .none {
            virtualPhase = .none
            onVirtualPhaseChange?(.none)
        }
    }

    /// Restores the side-by-side window or cleans up; kept as the common detach entry.
    func detach(restoreSplit: Bool) {
        cancelInputIdleTask()
        virtualCapture?.stop()
        virtualCapture = nil
        stopTimer()
        restoreSandWorkInputLevel()

        if layoutMode == .appWindow {
            restoreActiveVirtualWindow()
            return
        }

        restoreManagedWindowIfOwned()
        if restoreSplit {
            restoreSplitIfOwned()
        } else {
            splitRestoreFrame = nil
            splitAppliedFrame = nil
        }
        restoreSandWorkWindowLevel()
        removeWindowLevelObservers()
        managedElement = nil
        managedFileURL = nil
        managedAppName = nil
        managedAppInfo = nil
        managedPID = nil
        layoutMode = .preview
        weakSandWorkWindow = nil
        lastKnownFrame = nil
        lastRequestedFrame = nil
        managedOriginalFrame = nil
        managedAppliedFrame = nil
    }

    func updateDockAnchor(_ screenRect: NSRect?) {
        // 应用窗口区 renders inside SandWork itself and no longer needs a screen anchor.
    }

    // MARK: - 并排 attach

    private func attachSideBySide(fileURL: URL,
                                  info: DefaultAppInfo,
                                  sandWorkWindow: NSWindow?) async throws -> String {
        if activeVirtual != nil {
            parkActiveVirtualWindow()
        }
        stopTimer()
        managedElement = nil
        managedFileURL = fileURL
        managedAppName = info.appName
        managedAppInfo = info
        managedPID = nil
        layoutMode = .sideBySide
        weakSandWorkWindow = sandWorkWindow ?? Self.mainWindow()

        let element = try await findManagedWindow(fileURL: fileURL, info: info)
        guard layoutMode == .sideBySide, managedFileURL == fileURL else {
            throw CancellationError()
        }
        if let key = parkedWindows.keys.first(where: { parkedWindows[$0]?.fileURL == fileURL }) {
            if let parked = parkedWindows.removeValue(forKey: key) {
                managedOriginalFrame = parked.originalFrame
            }
        }
        if axIsMinimized(element) == true {
            _ = AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            if let pid = managedPID, let running = NSRunningApplication(processIdentifier: pid) {
                running.activate(options: [.activateAllWindows])
            }
            try? await Task.sleep(for: .milliseconds(150))
        }

        managedElement = element
        lastKnownFrame = nil
        lastRequestedFrame = nil
        managedAppliedFrame = nil
        if managedOriginalFrame == nil {
            managedOriginalFrame = currentAXFrame(element)
        }

        applyDockedSandWorkLevel()
        if splitRestoreFrame == nil, let window = self.sandWorkWindow() {
            splitRestoreFrame = window.frame
        }
        applySplitLayout(force: true)
        startTimer()
        return info.appName
    }

    // MARK: - 应用窗口区 attach & capture

    private func attachVirtualWindow(fileURL: URL,
                                     info: DefaultAppInfo,
                                     sandWorkWindow: NSWindow?) async throws -> String {
        if activeVirtual != nil {
            parkActiveVirtualWindow()
        }
        if layoutMode == .sideBySide {
            detach(restoreSplit: true)
        }
        cancelInputIdleTask()
        virtualCapture?.stop()
        virtualCapture = nil
        stopTimer()

        layoutMode = .appWindow
        managedFileURL = fileURL
        managedAppName = info.appName
        managedAppInfo = info
        managedPID = nil
        weakSandWorkWindow = sandWorkWindow ?? Self.mainWindow()
        setVirtualPhase(.none)

        let element = try await findManagedWindow(fileURL: fileURL, info: info)
        guard layoutMode == .appWindow, managedFileURL == fileURL else {
            throw CancellationError()
        }
        guard let pid = managedPID ?? runningPID(for: info) else {
            throw DefaultAppLayoutError.appDidNotLaunch(info.appName)
        }

        let key = parkedKey(fileURL)
        let current = currentAXFrame(element)
        var original: CGRect
        if let parked = parkedWindows[key], CFEqual(parked.element, element) {
            original = parked.originalFrame
            parkedWindows.removeValue(forKey: key)
        } else {
            parkedWindows.removeValue(forKey: key)
            original = current ?? .zero
        }
        guard original.width > 10, original.height > 10 else {
            throw DefaultAppLayoutError.windowNotFound(info.appName, 1)
        }

        managedElement = element
        managedPID = pid
        managedOriginalFrame = original
        trafficButtonRects = readTrafficButtons(window: element)
        virtualWindowSize = original.size
        onVirtualWindowSizeChange?(original.size)

        let record = ActiveVirtualWindow(
            element: element,
            pid: pid,
            appName: info.appName,
            info: info,
            fileURL: fileURL,
            originalFrame: original,
            windowNumber: findWindowNumber(pid: pid, frame: original)
        )
        activeVirtual = record

        // Minimize to the Dock; keep the original frame as the restore target.
        if axIsMinimized(element) != true {
            _ = setAXMinimized(element, true)
        }
        setFrame(original, on: element)

        startVirtualCapture()
        startTimer()
        setVirtualPhase(.live)
        activateSandWorkNow()
        return info.appName
    }

    private func startVirtualCapture() {
        virtualCapture?.stop()
        guard let record = activeVirtual, !record.isClosed else { return }
        let frame = record.originalFrame
        let scale = max(1.0, NSScreen.main?.backingScaleFactor ?? 2.0)
        let maxWidth: CGFloat = 1800
        let ratio = min(1.0, maxWidth / max(frame.width * scale, 1))
        let pixelSize = CGSize(
            width: max(64, (frame.width * scale * ratio).rounded()),
            height: max(64, (frame.height * scale * ratio).rounded())
        )
        let capture = VirtualAppWindowCapture(
            pid: record.pid,
            frame: frame,
            titleHint: record.fileURL.lastPathComponent,
            pixelSize: pixelSize
        )
        capture.onFrame = { [weak self] image in
            guard let self else { return }
            guard self.layoutMode == .appWindow,
                  let active = self.activeVirtual,
                  !active.isClosed,
                  !active.isDialogPresented,
                  !active.isFullScreen else { return }
            // Some apps (e.g. WPS selection toolbar) open a separate popup
            // that blanks a hole in the window capture; keep the last clean
            // frame while such a popup is visible over the virtual window.
            if self.hasFloatingPopup(for: active) { return }
            self.onVirtualFrame?(image)
        }
        capture.start()
        virtualCapture = capture
    }

    private func stopVirtualCapture() {
        virtualCapture?.stop()
        virtualCapture = nil
    }

    private func setVirtualPhase(_ phase: VirtualAppWindowPhase) {
        guard virtualPhase != phase else { return }
        virtualPhase = phase
        onVirtualPhaseChange?(phase)
    }

    // MARK: - Timer

    private func startTimer() {
        stopTimer()
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func tick() {
        switch layoutMode {
        case .sideBySide:
            tickSideBySide()
        case .appWindow:
            tickVirtualWindow()
        default:
            stopTimer()
        }
    }

    // MARK: - 应用窗口区 state machine

    private func tickVirtualWindow() {
        guard layoutMode == .appWindow, let current = activeVirtual else {
            stopTimer()
            return
        }
        if current.isClosed { return }
        guard let resolved = resolvedElement(for: current) else {
            handleVirtualWindowClosed(current)
            return
        }
        var record = current
        record.element = resolved
        let minimizedNow = axIsMinimized(record.element) ?? true
        let fullNow = axIsFullScreen(record.element)

        // Full screen presentation (green button).
        if record.isFullScreen {
            let elapsed = Date().timeIntervalSince(record.fullScreenRequestedAt ?? .distantPast)
            if fullNow {
                return
            }
            if elapsed < 1.2 {
                return
            }
            // Full screen was exited (or the request failed): return to the virtual window.
            finishFullScreenReturn(record)
            return
        }

        // Independent dialogs / sheets (save panels, confirmations, etc.).
        if !record.isDialogPresented && hasDialogWindows(for: record) {
            presentRealWindowForDialog(record)
            return
        }
        if record.isDialogPresented {
            if !hasDialogWindows(for: record) {
                finishDialogReturnToVirtual(record)
            }
            return
        }

        // The user clicked the Dock icon to restore the real window (or the app restored itself).
        if !minimizedNow && record.isMinimizedByController && !record.isInputSession {
            handleUserRestoredToDesktop(record)
            return
        }

        activeVirtual = record
        _ = minimizedNow
    }

    private func handleVirtualWindowClosed(_ record: ActiveVirtualWindow) {
        stopVirtualCapture()
        cancelInputIdleTask()
        restoreSandWorkInputLevel()
        stopTimer()
        parkedWindows.removeValue(forKey: parkedKey(record.fileURL))
        var updated = record
        updated.isClosed = true
        updated.isInputSession = false
        updated.isDialogPresented = false
        updated.isFullScreen = false
        activeVirtual = updated
        managedElement = nil
        setVirtualPhase(.closed)
    }

    private func handleUserRestoredToDesktop(_ record: ActiveVirtualWindow) {
        stopVirtualCapture()
        cancelInputIdleTask()
        restoreSandWorkInputLevel()
        stopTimer()
        parkedWindows.removeValue(forKey: parkedKey(record.fileURL))
        activeVirtual = nil
        managedElement = nil
        managedFileURL = nil
        managedAppName = nil
        managedAppInfo = nil
        managedPID = nil
        layoutMode = .preview
        virtualWindowSize = .zero
        trafficButtonRects.removeAll()
        onVirtualWindowSizeChange?(.zero)
        setVirtualPhase(.none)
        onUserRestoredToDesktop?(record.fileURL)
    }

    private func presentRealWindowForDialog(_ current: ActiveVirtualWindow) {
        var record = current
        record.isDialogPresented = true
        if record.isInputSession {
            record.isInputSession = false
            cancelInputIdleTask()
        }
        if let element = resolvedElement(for: record) {
            record.element = element
        }
        activeVirtual = record
        stopVirtualCapture()
        restoreSandWorkInputLevel()
        if let element = resolvedElement(for: record) {
            record.element = element
            setFrame(record.originalFrame, on: element)
            _ = AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            activeVirtual = record
            activateTargetApp(record)
            AXUIElementPerformAction(element, kAXRaiseAction as CFString)
        } else {
            activateTargetApp(record)
        }
        setVirtualPhase(.dialog)
    }

    private func finishDialogReturnToVirtual(_ current: ActiveVirtualWindow) {
        var record = current
        record.isDialogPresented = false
        guard let element = resolvedElement(for: record) else {
            activeVirtual = record
            handleVirtualWindowClosed(record)
            return
        }
        record.element = element
        activeVirtual = record
        setFrame(record.originalFrame, on: element)
        _ = setAXMinimized(element, true)
        setFrame(record.originalFrame, on: element)
        reactivateSandWork()
        startVirtualCapture()
        setVirtualPhase(.live)
    }

    private func finishFullScreenReturn(_ current: ActiveVirtualWindow) {
        var record = current
        record.isFullScreen = false
        record.fullScreenRequestedAt = nil
        guard let element = resolvedElement(for: record) else {
            activeVirtual = record
            handleVirtualWindowClosed(record)
            return
        }
        record.element = element
        activeVirtual = record
        setFrame(record.originalFrame, on: element)
        _ = setAXMinimized(element, true)
        setFrame(record.originalFrame, on: element)
        reactivateSandWork()
        startVirtualCapture()
        setVirtualPhase(.live)
    }

    private func hasDialogWindows(for record: ActiveVirtualWindow) -> Bool {
        if let sheets = attribute(record.element, "AXSheets" as CFString) as? [AXUIElement], !sheets.isEmpty {
            return true
        }
        let windows = axWindows(pid: record.pid)
        for window in windows where !isRecordMainWindow(window, record) {
            if axIsMinimized(window) == true { continue }
            let role = axString(window, kAXRoleAttribute as CFString) ?? ""
            guard role == "AXWindow" || role == "AXSheet" || role == "AXDialog" else { continue }
            let subrole = axString(window, kAXSubroleAttribute as CFString) ?? ""
            if subrole == "AXStandardWindow" || subrole == "AXSystemStandardWindow" { continue }
            if let frame = currentAXFrame(window), frame.width < 80 || frame.height < 60 { continue }
            // Selection mini-toolbars and similar popups are non-modal windows
            // without a title; they float over the virtual window by themselves
            // and must not put the whole presentation into dialog mode.
            let modal = (attribute(window, kAXModalAttribute as CFString) as? Bool) ?? false
            let title = (axString(window, kAXTitleAttribute as CFString) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if role != "AXSheet" && !modal && title.isEmpty { continue }
            return true
        }
        return false
    }

    /// AX references for the same window are not always CFEqual-stable across
    /// calls (WPS re-creates them after popups/minimize); also match by title
    /// or original frame so the document window is never mistaken for a dialog.
    private func isRecordMainWindow(_ window: AXUIElement, _ record: ActiveVirtualWindow) -> Bool {
        if CFEqual(window, record.element) { return true }
        let baseName = record.fileURL.deletingPathExtension().lastPathComponent
        if let title = axString(window, kAXTitleAttribute as CFString), !title.isEmpty, title.contains(baseName) {
            return true
        }
        if let frame = currentAXFrame(window),
           abs(frame.width - record.originalFrame.width) < 3,
           abs(frame.height - record.originalFrame.height) < 3 {
            return true
        }
        return false
    }

    private func hasFloatingPopup(for record: ActiveVirtualWindow) -> Bool {
        let windows = axWindows(pid: record.pid)
        for window in windows where !isRecordMainWindow(window, record) {
            if axIsMinimized(window) == true { continue }
            let role = axString(window, kAXRoleAttribute as CFString) ?? ""
            guard role == "AXWindow" || role == "AXDialog" else { continue }
            let subrole = axString(window, kAXSubroleAttribute as CFString) ?? ""
            if subrole == "AXStandardWindow" || subrole == "AXSystemStandardWindow" { continue }
            if let frame = currentAXFrame(window), frame.width < 80 || frame.height < 60 { continue }
            let modal = (attribute(window, kAXModalAttribute as CFString) as? Bool) ?? false
            let title = (axString(window, kAXTitleAttribute as CFString) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !modal && title.isEmpty { return true }
        }
        return false
    }

    // MARK: - 应用窗口区 traffic lights

    func performTrafficLight(_ light: VirtualTrafficLight) {
        guard layoutMode == .appWindow, let record = activeVirtual, !record.isClosed else { return }
        switch light {
        case .close:
            handleVirtualClose(record)
        case .minimize:
            onRequestPreviewMode?()
        case .zoom:
            enterFullScreen(record)
        }
    }

    private func handleVirtualClose(_ record: ActiveVirtualWindow) {
        if record.isDialogPresented {
            return
        }
        if let raw = attribute(record.element, kAXCloseButtonAttribute as CFString) {
            let button = unsafeBitCast(raw, to: AXUIElement.self)
            let result = AXUIElementPerformAction(button, kAXPressAction as CFString)
            if result != .success {
                _ = sendCloseShortcut(record)
            }
        } else {
            _ = sendCloseShortcut(record)
        }
    }

    @discardableResult
    private func sendCloseShortcut(_ record: ActiveVirtualWindow) -> Bool {
        // Temporarily restore and activate the app so the close menu action can run.
        ensureInputWindowOffscreen(record)
        activateTargetApp(record)
        usleep(45_000)
        postKeyCombo(pid: record.pid, keyCode: 13, flags: .maskCommand) // cmd+w
        usleep(35_000)
        reactivateSandWork()
        scheduleInputIdleEnd()
        return true
    }

    private func enterFullScreen(_ current: ActiveVirtualWindow) {
        cancelInputIdleTask()
        stopVirtualCapture()
        var record = current
        if record.isDialogPresented || record.isClosed { return }
        record.isInputSession = false
        record.isFullScreen = true
        record.fullScreenRequestedAt = Date()
        activeVirtual = record

        restoreSandWorkInputLevel()
        setFrame(record.originalFrame, on: record.element)
        _ = AXUIElementSetAttributeValue(record.element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        activateTargetApp(record)
        let error = AXUIElementSetAttributeValue(record.element, "AXFullScreen" as CFString, kCFBooleanTrue)
        if error != .success, let raw = attribute(record.element, kAXZoomButtonAttribute as CFString) {
            let button = unsafeBitCast(raw, to: AXUIElement.self)
            AXUIElementPerformAction(button, kAXPressAction as CFString)
        }
        setVirtualPhase(.fullScreen)
    }

    // MARK: - 应用窗口区 input forwarding

    func handleVirtualMouseDown(at point: CGPoint, button: VirtualWindowMouseButton, clickCount: Int, modifiers: NSEvent.ModifierFlags) {
        guard layoutMode == .appWindow, let record = activeVirtual,
              !record.isClosed, !record.isFullScreen, !record.isDialogPresented else { return }
        if button == .left, let light = trafficLightHit(point) {
            suppressMouseUntilUp = true
            performTrafficLight(light)
            return
        }
        suppressMouseUntilUp = false
        virtualMouseIsDown = true
        ensureInputWindowOffscreenAndActivate(record)
        guard let frame = activeVirtualFrameForInput() else { virtualMouseIsDown = false; return }
        let screenPoint = CGPoint(x: frame.minX + point.x, y: frame.minY + point.y)
        performMouseThrough(mouseDownType(button), at: screenPoint, button: button, clickCount: clickCount, flags: modifiers.cgEventFlags, settle: 0.014)
        reactivateSandWork()
        scheduleInputIdleEnd()
    }

    func handleVirtualMouseDragged(at point: CGPoint, button: VirtualWindowMouseButton, modifiers: NSEvent.ModifierFlags) {
        guard !suppressMouseUntilUp, layoutMode == .appWindow, let record = activeVirtual,
              !record.isClosed, !record.isFullScreen, !record.isDialogPresented else { return }
        guard let frame = activeVirtualFrameForInput() else { return }
        let screenPoint = CGPoint(x: frame.minX + point.x, y: frame.minY + point.y)
        performMouseThrough(mouseDraggedType(button), at: screenPoint, button: button, clickCount: 1, flags: modifiers.cgEventFlags, settle: 0.006)
        scheduleInputIdleEnd()
    }

    func handleVirtualMouseUp(at point: CGPoint, button: VirtualWindowMouseButton, clickCount: Int, modifiers: NSEvent.ModifierFlags) {
        virtualMouseIsDown = false
        if suppressMouseUntilUp {
            suppressMouseUntilUp = false
            return
        }
        guard layoutMode == .appWindow, let record = activeVirtual,
              !record.isClosed, !record.isFullScreen, !record.isDialogPresented else { return }
        if let frame = activeVirtualFrameForInput() {
            let screenPoint = CGPoint(x: frame.minX + point.x, y: frame.minY + point.y)
            performMouseThrough(mouseUpType(button), at: screenPoint, button: button, clickCount: clickCount, flags: modifiers.cgEventFlags, settle: 0.010)
        }
        reactivateSandWork()
        scheduleInputIdleEnd()
    }

    /// Some apps (e.g. WPS) ignore synthetic `postToPid` mouse events, and
    /// synthetic HID events are swallowed while our floating window covers
    /// the target. Briefly make SandWork transparent to mouse events and
    /// deliver the real HID event to the hidden window underneath, which sits
    /// at exactly the same on-screen frame as the virtual window.
    private func performMouseThrough(_ type: CGEventType, at screenPoint: CGPoint, button: VirtualWindowMouseButton, clickCount: Int, flags: CGEventFlags, settle: TimeInterval) {
        guard let widgetWindow = sandWorkWindow() else {
            postMouseEvent(type: type, at: screenPoint, button: button, clickCount: clickCount, flags: flags)
            return
        }
        widgetWindow.ignoresMouseEvents = true
        usleep(useconds_t(max(0.030, settle) * 1_000_000))
        postHIDMouseEvent(type: type, at: screenPoint, button: button, clickCount: clickCount, flags: flags)
        usleep(useconds_t(max(0.010, settle * 0.6) * 1_000_000))
        widgetWindow.ignoresMouseEvents = false
    }

    private func postHIDMouseEvent(type: CGEventType, at point: CGPoint, button: VirtualWindowMouseButton, clickCount: Int, flags: CGEventFlags) {
        guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: cgMouseButton(button)) else { return }
        event.setIntegerValueField(.mouseEventClickState, value: Int64(max(1, clickCount)))
        event.setIntegerValueField(.eventSourceUserData, value: VirtualHIDEventMarker.magic)
        event.flags = flags
        event.post(tap: .cghidEventTap)
    }

    func handleVirtualScroll(at point: CGPoint, deltaX: CGFloat, deltaY: CGFloat, precise: Bool, modifiers: NSEvent.ModifierFlags) {
        guard layoutMode == .appWindow, let record = activeVirtual,
              !record.isClosed, !record.isFullScreen, !record.isDialogPresented else { return }
        ensureInputWindowOffscreen(record, activate: false)
        guard let frame = activeVirtualFrameForInput() else { return }
        let screenPoint = CGPoint(x: frame.minX + point.x, y: frame.minY + point.y)
        let units: CGScrollEventUnit = precise ? .pixel : .line
        let wheel1 = Int32(deltaY.rounded())
        let wheel2 = Int32(deltaX.rounded())
        guard let widgetWindow = sandWorkWindow(),
              let event = CGEvent(scrollWheelEvent2Source: nil, units: units, wheelCount: 2, wheel1: wheel1, wheel2: wheel2, wheel3: 0) else { return }
        widgetWindow.ignoresMouseEvents = true
        usleep(30_000)
        event.location = screenPoint
        event.flags = modifiers.cgEventFlags
        event.setIntegerValueField(.eventSourceUserData, value: VirtualHIDEventMarker.magic)
        event.post(tap: .cghidEventTap)
        usleep(10_000)
        widgetWindow.ignoresMouseEvents = false
        scheduleInputIdleEnd()
    }

    func handleVirtualInsertText(_ text: String) {
        guard !text.isEmpty, layoutMode == .appWindow, let record = activeVirtual,
              !record.isClosed, !record.isFullScreen, !record.isDialogPresented else { return }
        // Most apps (e.g. WPS) only accept synthetic text while active. The real
        // window is hidden behind the floating SandWork window, so activate it
        // briefly and hand focus back to SandWork afterwards.
        ensureInputWindowOffscreen(record, activate: true)
        postUnicodeText(pid: record.pid, text: text)
        usleep(25_000)
        reactivateSandWork()
        scheduleInputIdleEnd()
    }

    func handleVirtualKeyEvent(keyCode: UInt16, modifiers: NSEvent.ModifierFlags, isCommandLike: Bool) {
        guard layoutMode == .appWindow, let record = activeVirtual,
              !record.isClosed, !record.isFullScreen, !record.isDialogPresented else { return }
        ensureInputWindowOffscreen(record, activate: true)
        postKeyCombo(pid: record.pid, keyCode: keyCode, flags: modifiers.cgEventFlags)
        usleep(isCommandLike ? 30_000 : 15_000)
        reactivateSandWork()
        scheduleInputIdleEnd()
    }

    private func ensureInputWindowOffscreenAndActivate(_ record: ActiveVirtualWindow) {
        cancelInputIdleTask()
        reactivationGeneration &+= 1
        if !record.isInputSession {
            ensureInputWindowOffscreen(record, activate: true)
        } else {
            // Clicking SandWork activates SandWork; re-activate the target app for this
            // forwarded mouse interaction while SandWork stays floating above it.
            raiseSandWorkForInput()
            activateTargetApp(record)
            usleep(45_000)
        }
    }

    private func ensureInputWindowOffscreen(_ inputRecord: ActiveVirtualWindow, activate: Bool = false) {
        cancelInputIdleTask()
        guard layoutMode == .appWindow, var record = activeVirtual, !record.isClosed else { return }
        if !record.isInputSession {
            record.isInputSession = true
            activeVirtual = record
            raiseSandWorkForInput()
            setFrame(hiddenInputFrame(for: record), on: record.element)
            _ = AXUIElementSetAttributeValue(record.element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            // Let the Dock restore animation finish; clicks posted during the
            // animation are ignored by some apps (e.g. WPS).
            usleep(260_000)
        }
        if activate {
            activateTargetApp(record)
            usleep(45_000)
        }
    }

    /// Keeps the real window on-screen but completely hidden behind the floating
    /// SandWork window during an input session. Off-screen coordinates are
    /// rejected by some Electron/Chromium apps (e.g. WPS), so prefer a frame
    /// fully covered by SandWork's own window; fall back to off-screen when the
    /// window does not fit.
    private func hiddenInputFrame(for record: ActiveVirtualWindow) -> CGRect {
        let size = record.originalFrame.size
        if let sand = sandWorkWindow()?.frame,
           sand.width > 200, sand.height > 200,
           sand.contains(record.originalFrame) {
            // Keep the real window exactly under the virtual window so the
            // cursor coordinates match 1:1 for real HID event forwarding.
            return record.originalFrame
        }
        if let sand = sandWorkWindow()?.frame,
           sand.width > 200, sand.height > 200,
           size.width <= sand.width, size.height <= sand.height {
            let x = min(max(sand.minX, sand.midX - size.width / 2), sand.maxX - size.width)
            let y = min(max(sand.minY, sand.midY - size.height / 2), sand.maxY - size.height)
            return CGRect(x: x, y: y, width: size.width, height: size.height)
        }
        return CGRect(x: -size.width + 40, y: 38, width: size.width, height: size.height)
    }

    /// Resolves the current AX reference for the tracked document window.
    /// WPS re-creates AX window objects after Dock minimize/restore or popups,
    /// so CFEqual alone is not reliable.
    private func resolvedElement(for record: ActiveVirtualWindow) -> AXUIElement? {
        guard let app = NSRunningApplication(processIdentifier: record.pid), !app.isTerminated else { return nil }
        let windows = axWindows(pid: record.pid)
        if let same = windows.first(where: { CFEqual($0, record.element) }) { return same }
        let baseName = record.fileURL.deletingPathExtension().lastPathComponent
        if let byTitle = windows.first(where: {
            let role = axString($0, kAXRoleAttribute as CFString) ?? ""
            let title = axString($0, kAXTitleAttribute as CFString) ?? ""
            return role == "AXWindow" && !title.isEmpty && title.contains(baseName)
        }) { return byTitle }
        if let byFrame = windows.first(where: { window in
            let role = axString(window, kAXRoleAttribute as CFString) ?? ""
            guard role == "AXWindow", let frame = currentAXFrame(window) else { return false }
            return abs(frame.width - record.originalFrame.width) < 3 && abs(frame.height - record.originalFrame.height) < 3
        }) { return byFrame }
        return nil
    }

    private func virtualWindowStillExists(_ record: ActiveVirtualWindow) -> Bool {
        resolvedElement(for: record) != nil
    }
    private func activeVirtualFrameForInput() -> CGRect? {
        guard let record = activeVirtual else { return nil }
        if let current = currentAXFrame(record.element) {
            return current
        }
        return record.originalFrame
    }

    private func scheduleInputIdleEnd() {
        cancelInputIdleTask()
        inputIdleTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                self?.finishInputSessionIfIdle()
            }
        }
    }

    private func cancelInputIdleTask() {
        inputIdleTask?.cancel()
        inputIdleTask = nil
    }

    private func finishInputSessionIfIdle() {
        inputIdleTask = nil
        if virtualMouseIsDown {
            // The real mouse-up is delivered straight to the target window
            // once the forwarded HID mouse-down takes over the drag session,
            // so our view never sees it. Use the global button state instead.
            let stillDown = CGEventSource.buttonState(.combinedSessionState, button: .left)
                || CGEventSource.buttonState(.combinedSessionState, button: .right)
                || CGEventSource.buttonState(.combinedSessionState, button: .center)
            if stillDown {
                scheduleInputIdleEnd()
                return
            }
            virtualMouseIsDown = false
        }
        guard layoutMode == .appWindow, var record = activeVirtual, record.isInputSession else { return }
        // If a dialog appeared while typing/saving, let the dialog state machine take over.
        if hasDialogWindows(for: record) {
            presentRealWindowForDialog(record)
            return
        }
        record.isInputSession = false
        activeVirtual = record
        setFrame(record.originalFrame, on: record.element)
        _ = setAXMinimized(record.element, true)
        setFrame(record.originalFrame, on: record.element)
        restoreSandWorkInputLevel()
        reactivateSandWork()
        startVirtualCapture()
    }

    private func raiseSandWorkForInput() {
        guard let window = sandWorkWindow() else { return }
        if !sandWorkRaisedForInput {
            savedSandWorkLevelForInput = window.level
            window.level = .floating
            sandWorkRaisedForInput = true
        }
        window.orderFrontRegardless()
    }

    private func restoreSandWorkInputLevel() {
        guard sandWorkRaisedForInput else { return }
        sandWorkRaisedForInput = false
        if let window = sandWorkWindow() {
            window.level = savedSandWorkLevelForInput ?? .normal
        }
        savedSandWorkLevelForInput = nil
    }

    private func activateTargetApp(_ record: ActiveVirtualWindow) {
        guard let app = NSRunningApplication(processIdentifier: record.pid) else { return }
        app.unhide()
        app.activate(options: [.activateAllWindows])
        // Activation is asynchronous; posting a click before the app has
        // actually become frontmost makes some apps treat it as a window-
        // activation click only (no caret placement). Wait briefly for the
        // frontmost switch so the first click lands precisely.
        let deadline = Date().addingTimeInterval(0.22)
        while NSWorkspace.shared.frontmostApplication?.processIdentifier != record.pid,
              Date() < deadline {
            usleep(8_000)
        }
        usleep(12_000)
    }

    private func reactivateSandWork() {
        reactivationGeneration &+= 1
        let generation = reactivationGeneration
        activateSandWorkNow()
        // The target app's asynchronous activation can complete after ours and
        // steal focus back; re-assert SandWork as the active app once it settles.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self, self.reactivationGeneration == generation else { return }
            guard self.layoutMode == .appWindow, let record = self.activeVirtual,
                  !record.isClosed, !record.isFullScreen, !record.isDialogPresented else { return }
            self.activateSandWorkNow()
        }
    }

    private func activateSandWorkNow() {
        NSApp.activate(ignoringOtherApps: true)
        if let window = sandWorkWindow() {
            window.orderFrontRegardless()
            window.makeKey()
        }
    }

    private func trafficLightHit(_ point: CGPoint) -> VirtualTrafficLight? {
        for (light, rect) in trafficButtonRects {
            if rect.insetBy(dx: -5, dy: -5).contains(point) {
                return light
            }
        }
        return nil
    }

    private func readTrafficButtons(window: AXUIElement) -> [VirtualTrafficLight: CGRect] {
        let frame = currentAXFrame(window) ?? .zero
        var result: [VirtualTrafficLight: CGRect] = [:]
        let mapping: [(VirtualTrafficLight, CFString)] = [
            (.close, kAXCloseButtonAttribute as CFString),
            (.minimize, kAXMinimizeButtonAttribute as CFString),
            (.zoom, kAXZoomButtonAttribute as CFString)
        ]
        for (light, attrName) in mapping {
            guard let raw = attribute(window, attrName) else { continue }
            let button = unsafeBitCast(raw, to: AXUIElement.self)
            guard let buttonFrame = currentAXFrame(button), buttonFrame.width > 0, buttonFrame.height > 0 else { continue }
            let local = CGRect(
                x: buttonFrame.minX - frame.minX,
                y: buttonFrame.minY - frame.minY,
                width: buttonFrame.width,
                height: buttonFrame.height
            )
            result[light] = local
        }
        // Fallback to the standard titlebar positions when an app does not expose its buttons.
        if result[.close] == nil {
            result[.close] = CGRect(x: 7, y: 9, width: 14, height: 14)
        }
        if result[.minimize] == nil {
            result[.minimize] = CGRect(x: 29, y: 9, width: 14, height: 14)
        }
        if result[.zoom] == nil {
            result[.zoom] = CGRect(x: 51, y: 9, width: 14, height: 14)
        }
        return result
    }

    private func findWindowNumber(pid: pid_t, frame: CGRect) -> CGWindowID? {
        guard let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else { return nil }
        var best: (CGWindowID, CGFloat)?
        for info in list {
            guard let owner = info[kCGWindowOwnerPID as String] as? NSNumber,
                  owner.int32Value == pid,
                  let layer = info[kCGWindowLayer as String] as? NSNumber,
                  layer.intValue == 0,
                  let number = info[kCGWindowNumber as String] as? NSNumber,
                  let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else { continue }
            guard bounds.width > 100, bounds.height > 100 else { continue }
            let dist = abs(bounds.width - frame.width) + abs(bounds.height - frame.height)
                + abs(bounds.midX - frame.midX) * 0.25 + abs(bounds.midY - frame.midY) * 0.25
            if best == nil || dist < best!.1 {
                best = (CGWindowID(number.uint32Value), dist)
            }
        }
        if let best, best.1 < 160 { return best.0 }
        return nil
    }

    private func mouseDownType(_ button: VirtualWindowMouseButton) -> CGEventType {
        switch button {
        case .left: return .leftMouseDown
        case .right: return .rightMouseDown
        case .other: return .otherMouseDown
        }
    }

    private func mouseDraggedType(_ button: VirtualWindowMouseButton) -> CGEventType {
        switch button {
        case .left: return .leftMouseDragged
        case .right: return .rightMouseDragged
        case .other: return .otherMouseDragged
        }
    }

    private func mouseUpType(_ button: VirtualWindowMouseButton) -> CGEventType {
        switch button {
        case .left: return .leftMouseUp
        case .right: return .rightMouseUp
        case .other: return .otherMouseUp
        }
    }

    private func cgMouseButton(_ button: VirtualWindowMouseButton) -> CGMouseButton {
        switch button {
        case .left: return .left
        case .right: return .right
        case .other: return .center
        }
    }

    private func postMouseEvent(type: CGEventType, at point: CGPoint, button: VirtualWindowMouseButton, clickCount: Int, flags: CGEventFlags) {
        guard let record = activeVirtual else { return }
        guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: cgMouseButton(button)) else { return }
        event.setIntegerValueField(.mouseEventClickState, value: Int64(max(1, clickCount)))
        if let wid = record.windowNumber {
            event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(wid))
            event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(wid))
        }
        event.flags = flags
        event.postToPid(record.pid)
    }

    private func postKeyCombo(pid: pid_t, keyCode: UInt16, flags: CGEventFlags) {
        if let down = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true) {
            down.flags = flags
            down.postToPid(pid)
        }
        usleep(25_000)
        if let up = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false) {
            up.flags = flags
            up.postToPid(pid)
        }
    }

    private func postUnicodeText(pid: pid_t, text: String) {
        var chunks: [[UInt16]] = []
        var current: [UInt16] = []
        for scalar in text.unicodeScalars {
            let units = Array(String(scalar).utf16)
            if current.count + units.count > 16 {
                chunks.append(current)
                current.removeAll(keepingCapacity: true)
            }
            current.append(contentsOf: units)
        }
        if !current.isEmpty { chunks.append(current) }
        for chunk in chunks {
            var utf16 = chunk
            if let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true) {
                down.flags = []
                down.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
                down.postToPid(pid)
            }
            usleep(15_000)
            if let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) {
                up.flags = []
                up.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
                up.postToPid(pid)
            }
            usleep(5_000)
        }
    }

    // MARK: - 并排 layout & timer

    private func tickSideBySide() {
        guard layoutMode == .sideBySide, let element = managedElement else {
            stopTimer()
            return
        }
        guard windowStillExists(element, pid: managedPID ?? 0) else {
            handleWindowLost()
            return
        }
        applySplitLayout(force: false)
    }

    private func handleWindowLost() {
        stopTimer()
        restoreSplitIfOwned()
        restoreSandWorkWindowLevel()
        removeWindowLevelObservers()
        managedElement = nil
        managedFileURL = nil
        managedAppName = nil
        managedAppInfo = nil
        managedPID = nil
        layoutMode = .preview
        weakSandWorkWindow = nil
        lastKnownFrame = nil
        lastRequestedFrame = nil
        managedOriginalFrame = nil
        managedAppliedFrame = nil
        onWindowLost?()
    }

    private func applySplitLayout(force: Bool) {
        guard layoutMode == .sideBySide,
              let element = managedElement,
              let window = sandWorkWindow() else { return }
        guard !window.styleMask.contains(.fullScreen) else { return }
        let frames = Self.splitFrames(for: window)

        if force || !Self.rectClose(window.frame, frames.left, tolerance: 2) {
            window.setFrame(frames.left, display: true)
            splitAppliedFrame = window.frame
        }

        let target = Self.axRect(fromCocoaScreenRect: frames.right)
        let current = currentAXFrame(element)
        if !force,
           let current,
           let applied = managedAppliedFrame,
           let requested = lastRequestedFrame,
           Self.cgRectClose(requested, target, tolerance: 0.5),
           Self.cgRectClose(current, applied, tolerance: 2) {
            return
        }
        if !force, let current, Self.cgRectClose(current, target, tolerance: 2) {
            lastRequestedFrame = target
            managedAppliedFrame = current
            return
        }
        if setFrame(target, on: element) {
            lastRequestedFrame = target
            managedAppliedFrame = currentAXFrame(element) ?? target
        }
    }

    private func restoreManagedWindowIfOwned() {
        guard let element = managedElement,
              let original = managedOriginalFrame,
              let applied = managedAppliedFrame else { return }
        _ = restoreWindow(element, originalFrame: original, appliedFrame: applied)
    }

    @discardableResult
    private func restoreWindow(_ element: AXUIElement,
                               originalFrame: CGRect?,
                               appliedFrame: CGRect?) -> Bool {
        guard let originalFrame, let appliedFrame,
              let current = currentAXFrame(element),
              Self.cgRectClose(current, appliedFrame, tolerance: 40) else { return false }
        return setFrame(originalFrame, on: element)
    }

    private func installWindowLevelObservers() {
        removeWindowLevelObservers()
        let center = NotificationCenter.default
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didBecomeMainNotification] {
            windowLevelObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.applyDockedSandWorkLevel()
                }
            })
        }
    }

    private var windowLevelObservers: [NSObjectProtocol] = []
    private var didLowerSandWorkWindow = false
    private static let dockedSandWorkLevel = NSWindow.Level(rawValue: NSWindow.Level.normal.rawValue - 1)

    private func removeWindowLevelObservers() {
        windowLevelObservers.forEach(NotificationCenter.default.removeObserver)
        windowLevelObservers.removeAll()
    }

    private func applyDockedSandWorkLevel() {
        guard layoutMode == .sideBySide, let window = sandWorkWindow() else { return }
        if window.attachedSheet != nil {
            if window.level != .normal {
                window.level = .normal
                window.orderFront(nil)
            }
        } else if window.level != Self.dockedSandWorkLevel {
            window.level = Self.dockedSandWorkLevel
            didLowerSandWorkWindow = true
        }
    }

    private func restoreSandWorkWindowLevel() {
        guard didLowerSandWorkWindow else { return }
        didLowerSandWorkWindow = false
        guard let window = weakSandWorkWindow ?? Self.mainWindow() else { return }
        window.level = .normal
        if NSApp.isActive {
            window.orderFront(nil)
        }
    }

    private func restoreSplitIfOwned() {
        defer {
            splitRestoreFrame = nil
            splitAppliedFrame = nil
        }
        guard let restore = splitRestoreFrame,
              let window = sandWorkWindow() else { return }
        if let applied = splitAppliedFrame, Self.rectClose(window.frame, applied, tolerance: 12) {
            window.setFrame(restore, display: true)
            if !window.frameAutosaveName.isEmpty {
                window.saveFrame(usingName: window.frameAutosaveName)
            }
        }
    }


    private func sandWorkWindow() -> NSWindow? {
        if let window = weakSandWorkWindow, window.windowNumber > 0 {
            return window
        }
        return Self.mainWindow()
    }

    private static func mainWindow() -> NSWindow? {
        NSApp.mainWindow ?? NSApp.windows.first { $0.isVisible && $0.canBecomeMain && !($0 is NSPanel) }
    }

    private static func splitFrames(for window: NSWindow) -> (left: NSRect, right: NSRect) {
        let screen = window.screen ?? NSScreen.main ?? NSScreen.screens[0]
        let visible = screen.visibleFrame.insetBy(dx: 6, dy: 6)
        let gap: CGFloat = 8
        let leftWidth = floor((visible.width - gap) / 2)
        let left = NSRect(x: visible.minX, y: visible.minY, width: leftWidth, height: visible.height)
        let right = NSRect(x: visible.maxX - (visible.width - leftWidth - gap), y: visible.minY, width: visible.width - leftWidth - gap, height: visible.height)
        return (left, right)
    }

    // MARK: - Accessibility helpers

    private func parkedKey(_ fileURL: URL) -> String {
        fileURL.standardizedFileURL.resolvingSymlinksInPath().path
    }

    private func runningPID(for info: DefaultAppInfo) -> pid_t? {
        let targetPath = info.appURL.standardizedFileURL.resolvingSymlinksInPath().path
        for app in NSWorkspace.shared.runningApplications {
            if let targetBundleID = info.bundleIdentifier,
               let bundleID = app.bundleIdentifier,
               bundleID == targetBundleID {
                return app.processIdentifier
            }
            if let url = app.bundleURL?.standardizedFileURL.resolvingSymlinksInPath(),
               url.path == targetPath {
                return app.processIdentifier
            }
        }
        return nil
    }

    private func findManagedWindow(fileURL: URL, info: DefaultAppInfo) async throws -> AXUIElement {
        let deadline = Date().addingTimeInterval(10)
        var singleWindowFallback: AXUIElement?
        var lastPID: pid_t?
        var lastWindowCount = 0

        while Date() < deadline {
            if Task.isCancelled { throw CancellationError() }
            if let pid = runningPID(for: info) {
                lastPID = pid
                let windows = axWindows(pid: pid)
                lastWindowCount = windows.count
                if let match = windows.first(where: { windowMatches($0, fileURL: fileURL) }) {
                    managedPID = pid
                    return match
                }
                if windows.count == 1 {
                    singleWindowFallback = windows[0]
                    managedPID = pid
                } else {
                    singleWindowFallback = nil
                }
            }
            try? await Task.sleep(for: .milliseconds(200))
        }

        if let fallback = singleWindowFallback {
            return fallback
        }
        if lastPID == nil || !isProcessRunning(pid: lastPID!) {
            throw DefaultAppLayoutError.appDidNotLaunch(info.appName)
        }
        throw DefaultAppLayoutError.windowNotFound(info.appName, lastWindowCount)
    }

    private func isProcessRunning(pid: pid_t) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
        return !app.isTerminated
    }

    private func windowStillExists(_ element: AXUIElement, pid: pid_t) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { return false }
        let windows = axWindows(pid: pid)
        return windows.contains { CFEqual($0, element) }
    }

    private func axWindows(pid: pid_t) -> [AXUIElement] {
        let appElement = AXUIElementCreateApplication(pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return [] }
        return windows
    }

    private func attribute(_ element: AXUIElement, _ name: CFString) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name, &value) == .success else { return nil }
        return value
    }

    private func axString(_ element: AXUIElement, _ name: CFString) -> String? {
        attribute(element, name) as? String
    }

    private func axIsMinimized(_ element: AXUIElement) -> Bool? {
        attribute(element, kAXMinimizedAttribute as CFString) as? Bool
    }

    private func axIsFullScreen(_ element: AXUIElement) -> Bool {
        if let value = attribute(element, "AXFullScreen" as CFString) as? Bool {
            return value
        }
        return false
    }

    @discardableResult
    private func setAXMinimized(_ element: AXUIElement, _ minimized: Bool) -> Bool {
        AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, minimized ? kCFBooleanTrue : kCFBooleanFalse) == .success
    }

    private func windowMatches(_ window: AXUIElement, fileURL: URL) -> Bool {
        let fileName = fileURL.lastPathComponent.lowercased()
        let baseName = fileURL.deletingPathExtension().lastPathComponent.lowercased()

        if let document = axString(window, "AXDocument" as CFString), !document.isEmpty {
            if document.lowercased().contains(fileName) || document.lowercased().contains(baseName) {
                return true
            }
        }
        if let title = axString(window, kAXTitleAttribute as CFString), !title.isEmpty {
            let lower = title.lowercased()
            if lower.contains(fileName) || lower.contains(baseName) {
                return true
            }
        }
        return false
    }

    private func currentAXFrame(_ element: AXUIElement) -> CGRect? {
        var positionValue: CFTypeRef?
        var sizeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionValue) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeValue) == .success,
              let positionValue, let sizeValue else { return nil }
        guard CFGetTypeID(positionValue) == AXValueGetTypeID(),
              CFGetTypeID(sizeValue) == AXValueGetTypeID() else { return nil }
        let positionAX = unsafeBitCast(positionValue, to: AXValue.self)
        let sizeAX = unsafeBitCast(sizeValue, to: AXValue.self)
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionAX, .cgPoint, &point),
              AXValueGetValue(sizeAX, .cgSize, &size) else { return nil }
        return CGRect(origin: point, size: size)
    }

    @discardableResult
    private func setFrame(_ rect: CGRect, on element: AXUIElement) -> Bool {
        guard rect.width >= 1, rect.height >= 1 else { return false }
        var point = CGPoint(x: rect.minX, y: rect.minY)
        var size = CGSize(width: rect.width, height: rect.height)
        guard let positionValue = AXValueCreate(.cgPoint, &point),
              let sizeValue = AXValueCreate(.cgSize, &size) else { return false }

        let positionError = AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, positionValue)
        let sizeError = AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, sizeValue)
        let settlePositionError = AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, positionValue)
        return positionError == .success && sizeError == .success && settlePositionError == .success
    }

    /// Converts an AppKit screen rect (origin bottom-left of the primary screen) to an AX rect
    /// (origin top-left of the primary screen, y grows downward).
    private static func axRect(fromCocoaScreenRect rect: NSRect) -> CGRect {
        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        return CGRect(
            x: rect.origin.x.rounded(),
            y: (primaryHeight - rect.origin.y - rect.height).rounded(),
            width: rect.width.rounded(),
            height: rect.height.rounded()
        )
    }

    private static func rectClose(_ a: NSRect, _ b: NSRect, tolerance: CGFloat) -> Bool {
        abs(a.minX - b.minX) <= tolerance
            && abs(a.minY - b.minY) <= tolerance
            && abs(a.width - b.width) <= tolerance
            && abs(a.height - b.height) <= tolerance
    }

    private static func cgRectClose(_ a: CGRect, _ b: CGRect, tolerance: CGFloat) -> Bool {
        abs(a.minX - b.minX) <= tolerance
            && abs(a.minY - b.minY) <= tolerance
            && abs(a.width - b.width) <= tolerance
            && abs(a.height - b.height) <= tolerance
    }
}

extension NSEvent.ModifierFlags {
    var cgEventFlags: CGEventFlags {
        var flags: CGEventFlags = []
        if contains(.command) { flags.insert(.maskCommand) }
        if contains(.shift) { flags.insert(.maskShift) }
        if contains(.option) { flags.insert(.maskAlternate) }
        if contains(.control) { flags.insert(.maskControl) }
        if contains(.function) { flags.insert(.maskSecondaryFn) }
        if contains(.capsLock) { flags.insert(.maskAlphaShift) }
        return flags
    }
}