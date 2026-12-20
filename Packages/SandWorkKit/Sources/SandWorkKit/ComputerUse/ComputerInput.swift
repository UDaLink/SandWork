import Foundation
import AppKit
import CoreGraphics

enum ComputerInput {
    private static let keyCodes: [String: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
        "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26,
        "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35,
        "return": 36, "enter": 36, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42,
        ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "tab": 48, "space": 49, "`": 50,
        "delete": 51, "backspace": 51, "escape": 53, "esc": 53,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97,
        "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111,
        "home": 115, "pageup": 116, "forwarddelete": 117, "end": 119, "pagedown": 121,
        "left": 123, "right": 124, "down": 125, "up": 126
    ]

    static func activate(pid: pid_t) {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return }
        app.unhide()
        app.activate(options: [.activateAllWindows])
    }

    static func click(at point: CGPoint, button: String = "left", clicks: Int = 1) {
        let source = CGEventSource(stateID: .hidSystemState)
        let resolvedButton: CGMouseButton
        let downType: CGEventType
        let upType: CGEventType
        let dragType: CGEventType
        switch button.lowercased() {
        case "right", "右键":
            resolvedButton = .right; downType = .rightMouseDown; upType = .rightMouseUp; dragType = .rightMouseDragged
        case "middle", "中键":
            resolvedButton = .center; downType = .otherMouseDown; upType = .otherMouseUp; dragType = .otherMouseDragged
        default:
            resolvedButton = .left; downType = .leftMouseDown; upType = .leftMouseUp; dragType = .leftMouseDragged
        }
        moveCursor(to: point, source: source)
        Thread.sleep(forTimeInterval: 0.03)
        let count = max(1, min(clicks, 3))
        for index in 1...count {
            if let down = CGEvent(mouseEventSource: source, mouseType: downType, mouseCursorPosition: point, mouseButton: resolvedButton) {
                down.setIntegerValueField(.mouseEventClickState, value: Int64(index))
                down.post(tap: .cghidEventTap)
            }
            Thread.sleep(forTimeInterval: 0.025)
            if let up = CGEvent(mouseEventSource: source, mouseType: upType, mouseCursorPosition: point, mouseButton: resolvedButton) {
                up.setIntegerValueField(.mouseEventClickState, value: Int64(index))
                up.post(tap: .cghidEventTap)
            }
            if index < count { Thread.sleep(forTimeInterval: 0.06) }
        }
        _ = dragType
    }

    static func drag(from start: CGPoint, to end: CGPoint, duration: Double = 0.35, button: String = "left") {
        let source = CGEventSource(stateID: .hidSystemState)
        let resolvedButton: CGMouseButton = button.lowercased() == "right" ? .right : .left
        let downType: CGEventType = button.lowercased() == "right" ? .rightMouseDown : .leftMouseDown
        let dragType: CGEventType = button.lowercased() == "right" ? .rightMouseDragged : .leftMouseDragged
        let upType: CGEventType = button.lowercased() == "right" ? .rightMouseUp : .leftMouseUp
        moveCursor(to: start, source: source)
        Thread.sleep(forTimeInterval: 0.03)
        CGEvent(mouseEventSource: source, mouseType: downType, mouseCursorPosition: start, mouseButton: resolvedButton)?.post(tap: .cghidEventTap)
        let steps = max(8, Int(duration / 0.02))
        for step in 1...steps {
            let t = Double(step) / Double(steps)
            let point = CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
            moveCursor(to: point, source: source)
            CGEvent(mouseEventSource: source, mouseType: dragType, mouseCursorPosition: point, mouseButton: resolvedButton)?.post(tap: .cghidEventTap)
            Thread.sleep(forTimeInterval: duration / Double(steps))
        }
        CGEvent(mouseEventSource: source, mouseType: upType, mouseCursorPosition: end, mouseButton: resolvedButton)?.post(tap: .cghidEventTap)
    }

    static func scroll(direction: String, amount: Int) {
        let source = CGEventSource(stateID: .hidSystemState)
        let magnitude = max(10, min(abs(amount), 5000))
        var dy = 0
        var dx = 0
        switch direction.lowercased() {
        case "up", "上": dy = magnitude
        case "down", "下": dy = -magnitude
        case "left", "左": dx = -magnitude
        case "right", "右": dx = magnitude
        default: dy = -magnitude
        }
        for _ in 0..<max(1, magnitude / 120) {
            if let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 1, wheel1: Int32(dy / max(1, magnitude / 120)), wheel2: Int32(dx / max(1, magnitude / 120)), wheel3: 0) {
                event.post(tap: .cghidEventTap)
            }
            Thread.sleep(forTimeInterval: 0.015)
        }
    }

    static func typeText(_ text: String) {
        guard !text.isEmpty else { return }
        let source = CGEventSource(stateID: .combinedSessionState)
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
            if let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true) {
                down.flags = []
                down.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
                down.post(tap: .cgSessionEventTap)
            }
            Thread.sleep(forTimeInterval: 0.02)
            if let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) {
                up.flags = []
                up.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
                up.post(tap: .cgSessionEventTap)
            }
            Thread.sleep(forTimeInterval: 0.006)
        }
    }

    /// Accepts combinations like "cmd+shift+s", "command+space", "ctrl+alt+delete", or a single key such as "return".
    @discardableResult
    static func pressKey(_ combo: String) -> String? {
        let tokens = combo.lowercased()
            .replacingOccurrences(of: "⌘", with: "cmd+")
            .replacingOccurrences(of: "⌥", with: "alt+")
            .replacingOccurrences(of: "⌃", with: "ctrl+")
            .replacingOccurrences(of: "⇧", with: "shift+")
            .split(whereSeparator: { $0 == "+" || $0 == " " || $0 == "-" })
            .map(String.init)
            .filter { !$0.isEmpty && $0 != "plus" }
        guard !tokens.isEmpty else { return nil }
        var flags: CGEventFlags = []
        var keyToken: String?
        for token in tokens {
            switch token {
            case "cmd", "command", "super", "⌘": flags.insert(.maskCommand)
            case "shift", "⇧": flags.insert(.maskShift)
            case "alt", "option", "opt", "⌥": flags.insert(.maskAlternate)
            case "ctrl", "control", "⌃": flags.insert(.maskControl)
            case "fn": flags.insert(.maskSecondaryFn)
            default: keyToken = token
            }
        }
        guard let keyToken, let code = keyCodes[keyToken] else { return nil }
        let source = CGEventSource(stateID: .hidSystemState)
        if let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true) {
            down.flags = flags
            down.post(tap: .cghidEventTap)
        }
        Thread.sleep(forTimeInterval: 0.025)
        if let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) {
            up.flags = flags
            up.post(tap: .cghidEventTap)
        }
        return combo
    }

    static func movePointer(to point: CGPoint) {
        moveCursor(to: point, source: CGEventSource(stateID: .hidSystemState))
    }

    private static func moveCursor(to point: CGPoint, source: CGEventSource?) {
        CGWarpMouseCursorPosition(point)
        CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
        CGAssociateMouseAndMouseCursorPosition(1)
    }
}

enum ComputerAppLauncher {
    static func listRunningApps() -> String {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let rows = ComputerAccessibility.runningApps()
            .filter { $0.app.processIdentifier != ownPID }
            .sorted { ($0.app.isActive ? 0 : 1, $0.name) < ($1.app.isActive ? 0 : 1, $1.name) }
            .map { item -> String in
                var details: [String] = [item.name]
                if !item.bundleID.isEmpty { details.append("bundle=\(item.bundleID)") }
                if item.app.isActive { details.append("当前活动") }
                return "- " + details.joined(separator: " / ")
            }
        if rows.isEmpty { return "当前没有其他可见的常规应用在运行。" }
        return "正在运行的应用：\n" + rows.joined(separator: "\n")
    }

    static func openOrActivate(name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "缺少应用名称或 bundle id。" }
        let needle = trimmed.lowercased()
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let apps = ComputerAccessibility.runningApps().filter { $0.app.processIdentifier != ownPID }
        if let existing = apps.first(where: { $0.name.lowercased() == needle || $0.bundleID.lowercased() == needle }) ??
            apps.first(where: { $0.name.lowercased().contains(needle) || $0.bundleID.lowercased().contains(needle) }) {
            existing.app.activate(options: [.activateAllWindows])
            Thread.sleep(forTimeInterval: 0.25)
            return "已激活正在运行的应用“\(existing.name)”。"
        }
        guard let url = findApplicationURL(named: trimmed) else {
            return "没有找到应用“\(trimmed)”。请确认已安装，或使用 computer_key 的 cmd+space 打开聚焦搜索。"
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        final class LaunchBox: @unchecked Sendable {
            var name: String
            init(_ name: String) { self.name = name }
        }
        let box = LaunchBox(url.deletingPathExtension().lastPathComponent)
        let semaphore = DispatchSemaphore(value: 0)
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { app, _ in
            if let app { box.name = app.localizedName ?? box.name }
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + 2.0)
        return "已打开应用“\(box.name)”。"
    }

    private static func findApplicationURL(named name: String) -> URL? {
        let fm = FileManager.default
        var candidates: [String] = [name]
        if !name.lowercased().hasSuffix(".app") { candidates.append(name + ".app") }
        let roots = ["/Applications", "/System/Applications", "/System/Applications/Utilities", "\(NSHomeDirectory())/Applications"]
        for root in roots {
            for candidate in candidates {
                let path = (root as NSString).appendingPathComponent(candidate)
                if fm.fileExists(atPath: path) { return URL(fileURLWithPath: path) }
            }
        }
        // One-level nested search (e.g. /Applications/Utilities/Terminal.app or vendor folders).
        for root in roots {
            guard let entries = try? fm.contentsOfDirectory(atPath: root) else { continue }
            let lowered = name.lowercased().replacingOccurrences(of: ".app", with: "")
            for entry in entries {
                let entryPath = (root as NSString).appendingPathComponent(entry)
                if entry.lowercased().replacingOccurrences(of: ".app", with: "") == lowered {
                    return URL(fileURLWithPath: entryPath)
                }
                if entry.hasSuffix(".app") { continue }
                if let nested = try? fm.contentsOfDirectory(atPath: entryPath) {
                    for child in nested where child.lowercased().replacingOccurrences(of: ".app", with: "") == lowered {
                        return URL(fileURLWithPath: (entryPath as NSString).appendingPathComponent(child))
                    }
                }
            }
        }
        return nil
    }
}
