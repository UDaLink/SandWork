import Foundation
import Carbon

/// Registers system-wide hotkeys:
/// - ⌥Space (id 1): toggle voice input
/// - ⌃⌥⌘. / Ctrl+Option+Command+Period (id 2): immediately stop computer takeover
final class HotKeyManager {
    static let shared = HotKeyManager()

    private var hotKeyRefs: [EventHotKeyRef] = []
    private var eventHandler: EventHandlerRef?
    private var voiceCallback: (() -> Void)?
    private var stopTakeoverCallback: (() -> Void)?

    private init() {}

    func register(callback: @escaping () -> Void, stopTakeover: (() -> Void)? = nil) {
        unregister()
        self.voiceCallback = callback
        self.stopTakeoverCallback = stopTakeover

        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let selfPointer = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, event, userData -> OSStatus in
            guard let userData, let event else { return noErr }
            var hotKeyID = EventHotKeyID()
            GetEventParameter(event,
                              EventParamName(kEventParamDirectObject),
                              EventParamType(typeEventHotKeyID),
                              nil,
                              MemoryLayout<EventHotKeyID>.size,
                              nil,
                              &hotKeyID)
            let manager = Unmanaged<HotKeyManager>.fromOpaque(userData).takeUnretainedValue()
            switch hotKeyID.id {
            case 1:
                DispatchQueue.main.async {
                    manager.voiceCallback?()
                }
            case 2:
                DispatchQueue.main.async {
                    manager.stopTakeoverCallback?()
                }
            default:
                break
            }
            return noErr
        }, 1, &eventType, selfPointer, &eventHandler)

        registerHotKey(id: 1, keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey))
        registerHotKey(id: 2, keyCode: UInt32(kVK_ANSI_Period), modifiers: UInt32(controlKey | optionKey | cmdKey))
    }

    private func registerHotKey(id: UInt32, keyCode: UInt32, modifiers: UInt32) {
        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: OSType(0x5344574B), id: id) // "SDWK"
        let status = RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &ref)
        if status == noErr, let ref {
            hotKeyRefs.append(ref)
        }
    }

    func unregister() {
        for ref in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
        if let eventHandler {
            RemoveEventHandler(eventHandler)
            self.eventHandler = nil
        }
    }
}
