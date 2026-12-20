import Foundation
import AppKit
import ApplicationServices

struct AXElementRecord {
    let ref: Int
    let element: AXUIElement
    let role: String
    let title: String
    let frame: CGRect
    let actions: [String]
}

struct AXSnapshotResult {
    let text: String
    let fingerprint: String
    let nodes: [AXElementRecord]
    let actionableCount: Int
    let appName: String
    let bundleIdentifier: String
    let pid: pid_t
    let windowTitle: String
    let windowFrame: CGRect
}

enum ComputerAccessibility {
    private static let actionableRoles: Set<String> = [
        "AXButton", "AXTextField", "AXTextArea", "AXCheckBox", "AXRadioButton",
        "AXPopUpButton", "AXMenuButton", "AXComboBox", "AXMenuItem", "AXMenuBarItem",
        "AXLink", "AXTab", "AXSlider", "AXIncrementor", "AXSearchField", "AXSecureTextField",
        "AXCell", "AXRow", "AXOutline", "AXTable", "AXSwitch", "AXToggle"
    ]

    static func isTrusted(prompt: Bool) -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    static func runningApps() -> [(app: NSRunningApplication, name: String, bundleID: String)] {
        NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && !$0.isTerminated }
            .map { app in
                let name = app.localizedName ?? app.bundleIdentifier ?? "pid \(app.processIdentifier)"
                return (app, name, app.bundleIdentifier ?? "")
            }
    }

    static func resolveTarget(appName: String?, preferredPID: pid_t? = nil) -> NSRunningApplication? {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let candidates = runningApps()
        if let preferredPID, preferredPID != ownPID,
           let running = candidates.first(where: { $0.app.processIdentifier == preferredPID }) {
            return running.app
        }
        if let appName = appName?.trimmingCharacters(in: .whitespacesAndNewlines), !appName.isEmpty {
            let needle = appName.lowercased()
            if let exact = candidates.first(where: { $0.name.lowercased() == needle || $0.bundleID.lowercased() == needle }) {
                return exact.app
            }
            if let partial = candidates.first(where: { $0.name.lowercased().contains(needle) || $0.bundleID.lowercased().contains(needle) }) {
                return partial.app
            }
            return nil
        }
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != ownPID {
            return front
        }
        // SandWork itself is frontmost (user is typing in chat). Pick the frontmost
        // on-screen window owned by another application instead of inspecting ourselves.
        if let externalPID = frontmostExternalWindowPID() {
            return candidates.first { $0.app.processIdentifier == externalPID }?.app
        }
        return candidates.first { $0.app.processIdentifier != ownPID }?.app
    }

    private static func frontmostExternalWindowPID() -> pid_t? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        for window in list {
            guard let owner = window[kCGWindowOwnerPID as String] as? NSNumber else { continue }
            let pid = owner.int32Value
            if pid == ownPID { continue }
            guard let layer = window[kCGWindowLayer as String] as? NSNumber, layer.intValue == 0 else { continue }
            guard let boundsDict = window[kCGWindowBounds as String] as? [String: Any],
                  let width = boundsDict["Width"] as? NSNumber,
                  let height = boundsDict["Height"] as? NSNumber,
                  width.doubleValue > 80, height.doubleValue > 80 else { continue }
            return pid
        }
        return nil
    }

    static func appDisplayName(_ app: NSRunningApplication) -> String {
        app.localizedName ?? app.bundleIdentifier ?? "pid \(app.processIdentifier)"
    }

    static func snapshot(appName: String?, preferredPID: pid_t? = nil, maxNodes: Int = 220, maxCharacters: Int = 7000) -> AXSnapshotResult? {
        guard let app = resolveTarget(appName: appName, preferredPID: preferredPID) else { return nil }
        let pid = app.processIdentifier
        let appElement = AXUIElementCreateApplication(pid)
        let appTitle = appDisplayName(app)
        let bundleID = app.bundleIdentifier ?? ""

        var windowElement: AXUIElement?
        if let focused = copyElement(appElement, kAXFocusedWindowAttribute) {
            windowElement = focused
        } else if let windows = copyElements(appElement, kAXWindowsAttribute), let first = windows.first {
            windowElement = first
        }

        var records: [AXElementRecord] = []
        var lines: [String] = []
        var nextRef = 1
        var visitedNodes = 0
        var truncated = false
        let windowTitle = windowElement.flatMap { stringAttribute($0, kAXTitleAttribute) } ?? appTitle
        var windowFrame = CGRect.zero
        if let windowElement {
            windowFrame = frameAttribute(windowElement)
        } else if let windows = copyElements(appElement, kAXWindowsAttribute), let first = windows.first {
            windowFrame = frameAttribute(first)
        }

        if let root = windowElement ?? Optional(appElement) {
            let rootRole = stringAttribute(root, kAXRoleAttribute) ?? (windowElement == nil ? "AXApplication" : "AXWindow")
            let rootTitle = stringAttribute(root, kAXTitleAttribute) ?? ""
            lines.append("目标应用：\(appTitle)（\(bundleID)）")
            lines.append("窗口：\(windowTitle)")
            lines.append("控件树（方括号编号可用于 computer_click 的 element 参数；坐标为该控件中心点）：")

            func appendNode(_ element: AXUIElement, role: String, depth: Int) {
                guard visitedNodes < 900 else { truncated = true; return }
                visitedNodes += 1
                let title = stringAttribute(element, kAXTitleAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let description = stringAttribute(element, kAXDescriptionAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let value = abbreviatedValue(element)
                let identifier = stringAttribute(element, kAXIdentifierAttribute) ?? ""
                let frame = frameAttribute(element)
                let enabled = boolAttribute(element, kAXEnabledAttribute) ?? true
                let focused = boolAttribute(element, kAXFocusedAttribute) ?? false
                let isActionable = actionableRoles.contains(role)
                let hasText = !title.isEmpty || !description.isEmpty || !value.isEmpty
                let isStructural = ["AXWindow", "AXSheet", "AXDialog", "AXGroup", "AXScrollArea", "AXSplitGroup", "AXTabGroup", "AXToolbar"].contains(role)
                let interesting = isActionable || hasText || (isStructural && depth <= 2) || role == "AXWindow"
                let withinBudget = lines.reduce(0) { $0 + $1.count } < maxCharacters

                var assignedRef: Int?
                if interesting && withinBudget {
                    let ref = nextRef
                    nextRef += 1
                    assignedRef = ref
                    let actions = actionNames(element)
                    let record = AXElementRecord(ref: ref, element: element, role: role, title: title.isEmpty ? description : title, frame: frame, actions: actions)
                    records.append(record)
                    var parts: [String] = ["[\(ref)] \(role)"]
                    if !title.isEmpty { parts.append("\"\(clip(title, 60))\"") }
                    if !description.isEmpty, description != title { parts.append("描述=\"\(clip(description, 50))\"") }
                    if !value.isEmpty { parts.append("值=\"\(clip(value, 70))\"") }
                    if !identifier.isEmpty { parts.append("id=\(clip(identifier, 40))") }
                    if frame.width > 0, frame.height > 0 {
                        parts.append("@(\(Int(frame.midX)),\(Int(frame.midY)) \(Int(frame.width))×\(Int(frame.height)))")
                    }
                    if !enabled { parts.append("(不可用)") }
                    if focused { parts.append("(已聚焦)") }
                    if actions.contains(kAXPressAction as String) && isActionable { parts.append("(可按)") }
                    lines.append(String(repeating: "  ", count: min(depth, 8)) + parts.joined(separator: " "))
                }

                guard depth < 7, visitedNodes < maxNodes else { if depth >= 7 { truncated = true }; return }
                guard let children = copyElements(element, kAXChildrenAttribute) else { return }
                for child in children.prefix(120) {
                    if visitedNodes >= maxNodes || lines.reduce(0, { $0 + $1.count }) >= maxCharacters {
                        truncated = true
                        break
                    }
                    let childRole = stringAttribute(child, kAXRoleAttribute) ?? "AXUnknown"
                    appendNode(child, role: childRole, depth: depth + 1)
                }
            }
            let rootRoleForSingle = stringAttribute(root, kAXRoleAttribute) ?? "AXWindow"
            // Root itself is not given a clickable reference; start from its children.
            if let children = copyElements(root, kAXChildrenAttribute) {
                for child in children.prefix(120) {
                    if visitedNodes >= maxNodes || lines.reduce(0, { $0 + $1.count }) >= maxCharacters {
                        truncated = true
                        break
                    }
                    let childRole = stringAttribute(child, kAXRoleAttribute) ?? "AXUnknown"
                    appendNode(child, role: childRole, depth: 0)
                }
            } else if windowElement == nil {
                appendNode(root, role: rootRoleForSingle, depth: 0)
            } else {
                // Window itself without children: describe it so the model at least knows it exists.
                lines.append("[1] \(rootRoleForSingle) \"\(clip(rootTitle, 60))\" @(\(Int(frameAttribute(root).midX)),\(Int(frameAttribute(root).midY)) \(Int(frameAttribute(root).width))×\(Int(frameAttribute(root).height)))")
                records.append(AXElementRecord(ref: 1, element: root, role: rootRoleForSingle, title: rootTitle, frame: frameAttribute(root), actions: actionNames(root)))
            }
        }

        if truncated {
            lines.append("（控件树较长，已截断；请优先使用可见元素或改用截图查看当前界面。）")
        }
        if records.isEmpty {
            lines.append("（没有读到可用的控件树信息；请调用 computer_screenshot 查看当前界面。）")
        }
        let text = lines.joined(separator: "\n")
        let fingerprint = "\(pid)|\(text.hashValue)"
        return AXSnapshotResult(text: text,
                                fingerprint: fingerprint,
                                nodes: records,
                                actionableCount: records.filter { actionableRoles.contains($0.role) }.count,
                                appName: appTitle,
                                bundleIdentifier: bundleID,
                                pid: pid,
                                windowTitle: windowTitle,
                                windowFrame: windowFrame)
    }

    // MARK: - Attribute helpers

    static func stringAttribute(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard result == .success, let value else { return nil }
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    private static func abbreviatedValue(_ element: AXUIElement) -> String {
        guard let raw = stringAttribute(element, kAXValueAttribute) else { return "" }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed
    }

    private static func boolAttribute(_ element: AXUIElement, _ attribute: String) -> Bool? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard result == .success else { return nil }
        return value as? Bool
    }

    private static func frameAttribute(_ element: AXUIElement) -> CGRect {
        var positionValue: CFTypeRef?
        var sizeValue: CFTypeRef?
        var point = CGPoint.zero
        var size = CGSize.zero
        if AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionValue) == .success,
           let positionValue,
           CFGetTypeID(positionValue) == AXValueGetTypeID() {
            AXValueGetValue(positionValue as! AXValue, .cgPoint, &point)
        }
        if AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeValue) == .success,
           let sizeValue,
           CFGetTypeID(sizeValue) == AXValueGetTypeID() {
            AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
        }
        return CGRect(origin: point, size: size)
    }

    private static func actionNames(_ element: AXUIElement) -> [String] {
        var names: CFArray?
        let result = AXUIElementCopyActionNames(element, &names)
        guard result == .success, let array = names as? [String] else { return [] }
        return array
    }

    private static func copyElement(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func copyElements(_ element: AXUIElement, _ attribute: String) -> [AXUIElement]? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value else { return nil }
        guard let array = value as? [AXUIElement] else { return nil }
        return array
    }

    private static func clip(_ text: String, _ limit: Int) -> String {
        if text.count <= limit { return text }
        return String(text.prefix(limit)) + "…"
    }
}
