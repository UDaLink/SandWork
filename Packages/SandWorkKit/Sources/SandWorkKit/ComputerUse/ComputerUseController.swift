import Foundation
import AppKit
import CoreGraphics

public struct ComputerActionOutcome: Sendable {
    public let text: String
    public let images: [ToolImage]?

    public init(text: String, images: [ToolImage]? = nil) {
        self.text = text
        self.images = images
    }
}

/// Owns the active "take over computer" session. While active, the agent can inspect
/// the accessibility tree, capture screenshots only when needed, and synthesize mouse /
/// keyboard input on the real desktop. All methods refuse to act once stopped.
public final class ComputerUseController: @unchecked Sendable {
    public var onAction: (@Sendable (String) -> Void)?
    /// Called right before synthetic input is posted. The app uses this to make its
    /// floating window click-through so the events reach the app underneath.
    public var beforeSyntheticInput: (@Sendable (pid_t?) -> Void)?
    /// Called right after synthetic input completes, restoring the app window's normal
    /// mouse handling.
    public var afterSyntheticInput: (@Sendable () -> Void)?

    private let lock = NSRecursiveLock()
    private var active = false
    private var visionEnabled = true
    private var lastElements: [Int: AXElementRecord] = [:]
    private var lastFingerprint = ""
    private var lastAppPID: pid_t?
    private var lastAppName: String?
    private var lastWindowFrame: CGRect = .zero
    private var unchangedStreak = 0

    public init() {}

    public var isActive: Bool {
        lock.lock(); defer { lock.unlock() }
        return active
    }

    public var isVisionEnabled: Bool {
        lock.lock(); defer { lock.unlock() }
        return visionEnabled
    }

    public var targetApplicationPID: pid_t? {
        lock.lock(); defer { lock.unlock() }
        return lastAppPID
    }

    public var targetApplicationName: String? {
        lock.lock(); defer { lock.unlock() }
        return lastAppName
    }

    public func setActive(_ value: Bool) {
        lock.lock()
        active = value
        if !value {
            lastElements = [:]
            lastFingerprint = ""
            lastAppPID = nil
            lastAppName = nil
            lastWindowFrame = .zero
            unchangedStreak = 0
        }
        lock.unlock()
    }

    public func setVisionEnabled(_ value: Bool) {
        lock.lock(); visionEnabled = value; lock.unlock()
    }

    // MARK: - Observation tools

    public func snapshot(appName: String? = nil) async -> ComputerActionOutcome {
        if let blocked = inactiveMessage() { return ComputerActionOutcome(text: blocked) }
        if let denied = accessibilityDeniedMessage() { return ComputerActionOutcome(text: denied) }
        guard let result = ComputerAccessibility.snapshot(appName: appName) else {
            return ComputerActionOutcome(text: "没有找到应用“\(appName ?? "前台应用")”的窗口。可先调用 computer_list_apps 查看正在运行的应用，或 computer_screenshot 查看当前屏幕。")
        }
        adopt(snapshot: result)
        emit("读取控件树：\(result.appName)（\(result.actionableCount) 个可交互控件）")
        var text = result.text
        text += "\n\n使用提示：computer_click 的 element 参数可传上方方括号编号；文本框/按钮也可以直接传坐标。操作后若界面发生变化，需要重新 computer_snapshot 获取最新编号。"
        if result.actionableCount < 2 {
            text += "\n注意：控件树中可交互控件很少，当前界面可能自绘或不可访问；如仍无法判断，请调用 computer_screenshot 查看画面。"
            if let auto = await autoScreenshot(note: "控件树信息不足，已自动附上当前屏幕截图。") {
                return ComputerActionOutcome(text: text + "\n" + auto.note, images: auto.image.map { [$0] })
            }
        }
        return ComputerActionOutcome(text: text)
    }

    public func screenshot() async -> ComputerActionOutcome {
        if let blocked = inactiveMessage() { return ComputerActionOutcome(text: blocked) }
        guard isVisionEnabledForUse() else {
            return ComputerActionOutcome(text: "当前对话模型未启用图片输入，无法查看截图。请继续使用 computer_snapshot 的控件树；或提示用户到“设置 → 模型”为当前服务商开启“支持图片输入（视觉）”，或切换到支持视觉的模型。")
        }
        guard ScreenCaptureService.isAuthorized else {
            return ComputerActionOutcome(text: ComputerUseError.screenRecordingDenied.localizedDescription)
        }
        do {
            let data = try await ScreenCaptureService.captureJPEG(maxWidth: 1280, compression: 0.68)
            let image = ToolImage(mimeType: "image/jpeg", base64: data.base64EncodedString())
            emit("截取当前屏幕")
            return ComputerActionOutcome(text: "当前桌面截图如下（已排除 SandWork 自身窗口；截图分辨率可能与屏幕点坐标不同，但截图的画面布局与真实屏幕一致）。请结合画面判断下一步操作。", images: [image])
        } catch {
            return ComputerActionOutcome(text: error.localizedDescription)
        }
    }

    public func listApps() -> ComputerActionOutcome {
        if let blocked = inactiveMessage() { return ComputerActionOutcome(text: blocked) }
        emit("查看正在运行的应用")
        return ComputerActionOutcome(text: ComputerAppLauncher.listRunningApps())
    }

    // MARK: - Action tools

    public func click(element: Int? = nil, x: Double? = nil, y: Double? = nil, button: String = "left", clicks: Int = 1) async -> ComputerActionOutcome {
        if let blocked = inactiveMessage() { return ComputerActionOutcome(text: blocked) }
        if let denied = accessibilityDeniedMessage() { return ComputerActionOutcome(text: denied) }
        let pointResult = resolvePoint(element: element, x: x, y: y)
        guard case .success(let point) = pointResult else {
            return ComputerActionOutcome(text: pointResult.failureMessage)
        }
        let label = element.map { "元素 [\($0)]" } ?? "坐标 (\(Int(point.x)), \(Int(point.y)))"
        emit("点击 \(label)（\(button == "right" ? "右键" : "左键")，\(max(1, min(clicks, 3))) 次）")
        await performSyntheticInput {
            ComputerInput.click(at: point, button: button, clicks: clicks)
        }
        await sleep(seconds: 0.28)
        return await checkAfterAction(prefix: "已点击 \(label)。")
    }

    public func drag(startElement: Int? = nil, fromX: Double? = nil, fromY: Double? = nil, toX: Double, toY: Double, duration: Double = 0.35) async -> ComputerActionOutcome {
        if let blocked = inactiveMessage() { return ComputerActionOutcome(text: blocked) }
        if let denied = accessibilityDeniedMessage() { return ComputerActionOutcome(text: denied) }
        let pointResult = resolvePoint(element: startElement, x: fromX, y: fromY)
        guard case .success(let start) = pointResult else {
            return ComputerActionOutcome(text: "无法确定拖拽起点。请传入有效的 element 编号或 from_x/from_y 坐标。")
        }
        let end = CGPoint(x: toX, y: toY)
        emit("拖拽 (\(Int(start.x)), \(Int(start.y))) → (\(Int(end.x)), \(Int(end.y)))")
        let safeDuration = max(0.12, min(duration, 2.0))
        await performSyntheticInput {
            ComputerInput.drag(from: start, to: end, duration: safeDuration)
        }
        await sleep(seconds: 0.28)
        return await checkAfterAction(prefix: "已完成拖拽：起点 (\(Int(start.x)), \(Int(start.y)))，终点 (\(Int(end.x)), \(Int(end.y)))。")
    }

    public func scroll(direction: String, amount: Int = 500) async -> ComputerActionOutcome {
        if let blocked = inactiveMessage() { return ComputerActionOutcome(text: blocked) }
        if let denied = accessibilityDeniedMessage() { return ComputerActionOutcome(text: denied) }
        let frame = currentWindowFrame()
        let cursor = CGEvent(source: nil)?.location
        let scrollPoint: CGPoint
        if let cursor, frame.width > 0, frame.height > 0, frame.contains(cursor) {
            scrollPoint = cursor
        } else if frame.width > 0, frame.height > 0 {
            scrollPoint = CGPoint(x: frame.midX, y: frame.midY)
        } else {
            scrollPoint = CGPoint(x: NSScreen.main?.frame.midX ?? 600, y: NSScreen.main?.frame.midY ?? 400)
        }
        emit("滚动 \(direction) \(amount) 像素")
        await performSyntheticInput {
            ComputerInput.movePointer(to: scrollPoint)
            ComputerInput.scroll(direction: direction, amount: amount)
        }
        await sleep(seconds: 0.25)
        return await checkAfterAction(prefix: "已向\(direction)滚动约 \(amount) 像素。")
    }

    public func type(text: String) async -> ComputerActionOutcome {
        if let blocked = inactiveMessage() { return ComputerActionOutcome(text: blocked) }
        if let denied = accessibilityDeniedMessage() { return ComputerActionOutcome(text: denied) }
        guard !text.isEmpty else { return ComputerActionOutcome(text: "没有可输入的文字。") }
        let preview = text.count > 50 ? String(text.prefix(50)) + "…" : text
        emit("输入文字（\(text.count) 字）：\(preview)")
        await performSyntheticInput {
            ComputerInput.typeText(text)
        }
        await sleep(seconds: 0.22)
        return await checkAfterAction(prefix: "已输入 \(text.count) 个字符：“\(preview)”。")
    }

    public func key(combo: String) async -> ComputerActionOutcome {
        if let blocked = inactiveMessage() { return ComputerActionOutcome(text: blocked) }
        if let denied = accessibilityDeniedMessage() { return ComputerActionOutcome(text: denied) }
        let normalized = combo.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return ComputerActionOutcome(text: "缺少按键组合，例如 cmd+s、cmd+shift+t、return。") }
        var pressed = false
        emit("按键 \(normalized)")
        await performSyntheticInput {
            pressed = ComputerInput.pressKey(normalized) != nil
        }
        guard pressed else {
            return ComputerActionOutcome(text: "无法识别按键“\(normalized)”。可用修饰键 cmd/shift/alt/ctrl 加单个按键，例如 cmd+c、cmd+shift+v、alt+tab、return、escape、tab、up/down/left/right、f1–f12。")
        }
        await sleep(seconds: 0.28)
        return await checkAfterAction(prefix: "已发送按键 \(normalized)。")
    }

    public func openApp(name: String) async -> ComputerActionOutcome {
        if let blocked = inactiveMessage() { return ComputerActionOutcome(text: blocked) }
        emit("打开/激活应用：\(name)")
        let message = ComputerAppLauncher.openOrActivate(name: name)
        if message.contains("没有找到") || message.contains("缺少") {
            return ComputerActionOutcome(text: message)
        }
        await sleep(seconds: 0.9)
        let snap = await snapshot(appName: name)
        return ComputerActionOutcome(text: message + "\n\n" + snap.text, images: snap.images)
    }

    public func wait(seconds: Double) async -> ComputerActionOutcome {
        if let blocked = inactiveMessage() { return ComputerActionOutcome(text: blocked) }
        let clamped = max(0.2, min(seconds, 10.0))
        emit("等待 \(String(format: "%.1f", clamped)) 秒")
        await sleep(seconds: clamped)
        let appName = targetApplicationName
        let snap = await snapshot(appName: appName)
        return ComputerActionOutcome(text: "已等待 \(String(format: "%.1f", clamped)) 秒。当前界面如下：\n\n" + snap.text, images: snap.images)
    }

    // MARK: - Internals

    private func inactiveMessage() -> String? {
        isActive ? nil : "电脑接管尚未开启或已停止。请让用户在对话框下方点击“接管电脑”后再操作。"
    }

    private func accessibilityDeniedMessage() -> String? {
        ComputerAccessibility.isTrusted(prompt: false) ? nil : ComputerUseError.accessibilityDenied.localizedDescription
    }

    private func isVisionEnabledForUse() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return visionEnabled
    }

    private func adopt(snapshot: AXSnapshotResult) {
        lock.lock()
        lastElements = Dictionary(uniqueKeysWithValues: snapshot.nodes.map { ($0.ref, $0) })
        lastFingerprint = snapshot.fingerprint
        lastAppPID = snapshot.pid
        lastAppName = snapshot.appName
        lastWindowFrame = snapshot.windowFrame
        unchangedStreak = 0
        lock.unlock()
    }

    private func currentWindowFrame() -> CGRect {
        lock.lock(); defer { lock.unlock() }
        return lastWindowFrame
    }

    private func currentTargetPID() -> pid_t? {
        lock.lock(); defer { lock.unlock() }
        return lastAppPID
    }

    private func emit(_ text: String) {
        onAction?(text)
    }

    private func resolvePoint(element: Int?, x: Double?, y: Double?) -> Result<CGPoint, PointError> {
        if let element {
            lock.lock()
            let record = lastElements[element]
            lock.unlock()
            guard let record else {
                return .failure(.message("元素编号 [\(element)] 不存在或已过期。请先调用 computer_snapshot 获取最新控件编号。"))
            }
            guard record.frame.width > 0, record.frame.height > 0 else {
                return .failure(.message("元素 [\(element)] 没有可点击的尺寸（可能不可见或在屏幕外），请改用截图查看或传坐标。"))
            }
            return .success(CGPoint(x: record.frame.midX, y: record.frame.midY))
        }
        if let x, let y {
            return .success(CGPoint(x: x, y: y))
        }
        return .failure(.message("需要传入 element 编号，或同时传入 x 和 y 坐标。"))
    }

    private func performSyntheticInput(_ body: () -> Void) async {
        var pid = currentTargetPID()
        if pid == nil, let resolved = ComputerAccessibility.resolveTarget(appName: nil) {
            pid = resolved.processIdentifier
            lock.lock()
            lastAppPID = pid
            lastAppName = ComputerAccessibility.appDisplayName(resolved)
            lock.unlock()
        }
        if let pid {
            ComputerInput.activate(pid: pid)
            await sleep(seconds: 0.16)
        }
        beforeSyntheticInput?(pid)
        body()
        await sleep(seconds: 0.05)
        afterSyntheticInput?()
    }

    private func sleep(seconds: Double) async {
        let nanos = UInt64(max(0, seconds) * 1_000_000_000)
        try? await Task.sleep(nanoseconds: nanos)
    }

    private func autoScreenshot(note: String) async -> (image: ToolImage?, note: String)? {
        guard isVisionEnabledForUse(), ScreenCaptureService.isAuthorized else { return nil }
        do {
            let data = try await ScreenCaptureService.captureJPEG(maxWidth: 1280, compression: 0.68)
            let image = ToolImage(mimeType: "image/jpeg", base64: data.base64EncodedString())
            emit("自动附带屏幕截图")
            return (image, note)
        } catch {
            return nil
        }
    }

    private func checkAfterAction(prefix: String) async -> ComputerActionOutcome {
        let pid = currentTargetPID()
        let appName = targetApplicationName
        guard let current = ComputerAccessibility.snapshot(appName: appName, preferredPID: pid, maxNodes: 110, maxCharacters: 3500) else {
            let note = prefix
            if isVisionEnabledForUse(), ScreenCaptureService.isAuthorized {
                if let auto = await autoScreenshot(note: "已自动附上当前屏幕截图。") {
                    return ComputerActionOutcome(text: note + "\n操作后未能读取目标应用的控件树。" + auto.note, images: auto.image.map { [$0] })
                }
            }
            return ComputerActionOutcome(text: note + "\n操作后未能读取目标应用的控件树，可调用 computer_snapshot 或 computer_screenshot 确认结果。")
        }

        let (changed, streak, shouldScreenshot) = recordSnapshotAndDecideScreenshot(current)

        var text = prefix
        if changed {
            text += "\n界面已发生变化，可重新调用 computer_snapshot 获取最新控件编号（旧编号已失效）。"
        } else {
            text += "\n本次操作后界面没有检测到可见变化。"
        }
        if current.actionableCount == 0 {
            text += "当前控件树可交互控件很少。"
        }
        if shouldScreenshot {
            let reason = streak >= 2 ? "界面连续多次操作没有变化" : "控件树信息不足"
            if let auto = await autoScreenshot(note: "系统检测到\(reason)，已自动附上当前屏幕截图供你判断。") {
                return ComputerActionOutcome(text: text + "\n" + auto.note, images: auto.image.map { [$0] })
            }
        }
        return ComputerActionOutcome(text: text)
    }

    /// Synchronous helper so the lock is never held across an async suspension point.
    private func recordSnapshotAndDecideScreenshot(_ current: AXSnapshotResult) -> (changed: Bool, streak: Int, shouldScreenshot: Bool) {
        lock.lock()
        defer { lock.unlock() }
        var changed = false
        if current.fingerprint != lastFingerprint {
            changed = true
            unchangedStreak = 0
            lastFingerprint = current.fingerprint
            lastElements = [:]
            lastAppPID = current.pid
            lastAppName = current.appName
            if current.windowFrame.width > 0, current.windowFrame.height > 0 {
                lastWindowFrame = current.windowFrame
            }
        } else {
            unchangedStreak += 1
        }
        let streak = unchangedStreak
        let shouldScreenshot = visionEnabled && (streak >= 2 || current.actionableCount == 0)
        if shouldScreenshot { unchangedStreak = 0 }
        return (changed, streak, shouldScreenshot)
    }
}

private enum PointError: Error {
    case message(String)

    var message: String {
        switch self {
        case .message(let value): return value
        }
    }
}

private extension Result where Failure == PointError {
    var failureMessage: String {
        switch self {
        case .success: return ""
        case .failure(let error): return error.message
        }
    }
}
