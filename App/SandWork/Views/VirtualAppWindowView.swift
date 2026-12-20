import AppKit
import SwiftUI

enum VirtualHIDEventMarker {
    static let magic: Int64 = 0x53414E44
}

/// Embeds a live capture of the real default-app window in the content pane.
/// The captured image (including the app's own titlebar, toolbar and traffic lights)
/// is aspect-fitted and centered; mouse, scroll, drag and keyboard input are forwarded
/// to the real window by `DefaultAppWindowController`.
struct VirtualAppWindowView: NSViewRepresentable {
    let image: CGImage
    let windowSize: CGSize
    let model: AppModel

    func makeNSView(context: Context) -> VirtualAppWindowNSView {
        let view = VirtualAppWindowNSView()
        view.model = model
        view.update(image: image, windowSize: windowSize)
        return view
    }

    func updateNSView(_ nsView: VirtualAppWindowNSView, context: Context) {
        nsView.model = model
        nsView.update(image: image, windowSize: windowSize)
    }
}

final class VirtualAppWindowNSView: NSView, NSTextInputClient {
    weak var model: AppModel?

    private var image: CGImage?
    private var windowSize: CGSize = .zero
    private var imageRect: CGRect = .zero
    private var pressedButton: VirtualWindowMouseButton?
    private var lastClickViewPoint: CGPoint = .zero
    private var markedTextStorage: String = ""
    private var markedRangeStorage: NSRange = NSRange(location: NSNotFound, length: 0)

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func becomeFirstResponder() -> Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
    }

    func update(image: CGImage, windowSize: CGSize) {
        let sizeChanged = self.windowSize != windowSize
        self.image = image
        self.windowSize = windowSize
        if sizeChanged {
            recalculateImageRect()
        }
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        recalculateImageRect()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        recalculateImageRect()
    }

    private func recalculateImageRect() {
        guard windowSize.width > 1, windowSize.height > 1, bounds.width > 1, bounds.height > 1 else {
            imageRect = .zero
            return
        }
        let scale = min(bounds.width / windowSize.width, bounds.height / windowSize.height)
        let size = CGSize(width: windowSize.width * scale, height: windowSize.height * scale)
        imageRect = CGRect(
            x: (bounds.width - size.width) / 2,
            y: (bounds.height - size.height) / 2,
            width: size.width,
            height: size.height
        )
    }

    private func rawWindowPoint(from viewPoint: CGPoint) -> CGPoint? {
        guard imageRect.width > 1, imageRect.height > 1, windowSize.width > 1, windowSize.height > 1 else { return nil }
        let scale = imageRect.width / windowSize.width
        return CGPoint(
            x: (viewPoint.x - imageRect.minX) / scale,
            y: (viewPoint.y - imageRect.minY) / scale
        )
    }

    private func windowPoint(from event: NSEvent, requireInsideImage: Bool = false) -> CGPoint? {
        let viewPoint = convert(event.locationInWindow, from: nil)
        if requireInsideImage && !imageRect.contains(viewPoint) { return nil }
        guard var point = rawWindowPoint(from: viewPoint) else { return nil }
        point.x = min(max(point.x, 0), max(0, windowSize.width - 1))
        point.y = min(max(point.y, 0), max(0, windowSize.height - 1))
        return point
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        guard let image, imageRect.width > 1, imageRect.height > 1 else { return }
        let nsImage = NSImage(cgImage: image, size: windowSize)
        nsImage.draw(in: imageRect,
                     from: .zero,
                     operation: .sourceOver,
                     fraction: 1,
                     respectFlipped: true,
                     hints: [.interpolation: NSImageInterpolation.medium])
        NSColor.separatorColor.withAlphaComponent(0.6).setStroke()
        let border = NSBezierPath(rect: imageRect.insetBy(dx: 0.5, dy: 0.5))
        border.lineWidth = 1
        border.stroke()

        if !markedTextStorage.isEmpty {
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 14, weight: .medium),
                .foregroundColor: NSColor.labelColor,
                .backgroundColor: NSColor.controlAccentColor.withAlphaComponent(0.16)
            ]
            let text = NSAttributedString(string: markedTextStorage, attributes: attributes)
            let origin = CGPoint(
                x: min(max(8, lastClickViewPoint.x), max(8, bounds.width - 180)),
                y: min(max(8, lastClickViewPoint.y + 14), max(8, bounds.height - 24))
            )
            text.draw(at: origin)
        }
    }

    // MARK: - Mouse

    private func localizedButton(_ event: NSEvent) -> VirtualWindowMouseButton {
        switch event.type {
        case .rightMouseDown, .rightMouseDragged, .rightMouseUp:
            return .right
        case .otherMouseDown, .otherMouseDragged, .otherMouseUp:
            return .other
        default:
            return .left
        }
    }

    override func mouseDown(with event: NSEvent) {
        handleMouseDown(event, button: .left)
    }

    override func rightMouseDown(with event: NSEvent) {
        handleMouseDown(event, button: .right)
    }

    override func otherMouseDown(with event: NSEvent) {
        handleMouseDown(event, button: .other)
    }

    private func isSyntheticHID(_ event: NSEvent) -> Bool {
        event.cgEvent?.getIntegerValueField(.eventSourceUserData) == VirtualHIDEventMarker.magic
    }

    private func handleMouseDown(_ event: NSEvent, button: VirtualWindowMouseButton) {
        if isSyntheticHID(event) { return }
        window?.makeFirstResponder(self)
        let viewPoint = convert(event.locationInWindow, from: nil)
        lastClickViewPoint = viewPoint
        guard let point = windowPoint(from: event) else { return }
        pressedButton = button
        model?.virtualWindowMouseDown(at: point,
                                      button: button,
                                      clickCount: max(1, event.clickCount),
                                      modifiers: event.modifierFlags.intersection(.deviceIndependentFlagsMask))
    }

    override func mouseDragged(with event: NSEvent) {
        handleMouseDragged(event, button: .left)
    }

    override func rightMouseDragged(with event: NSEvent) {
        handleMouseDragged(event, button: .right)
    }

    override func otherMouseDragged(with event: NSEvent) {
        handleMouseDragged(event, button: .other)
    }

    private func handleMouseDragged(_ event: NSEvent, button: VirtualWindowMouseButton) {
        if isSyntheticHID(event) { return }
        guard pressedButton != nil, let point = windowPoint(from: event) else { return }
        lastClickViewPoint = convert(event.locationInWindow, from: nil)
        model?.virtualWindowMouseDragged(at: point,
                                         button: button,
                                         modifiers: event.modifierFlags.intersection(.deviceIndependentFlagsMask))
    }

    override func mouseUp(with event: NSEvent) {
        handleMouseUp(event, button: .left)
    }

    override func rightMouseUp(with event: NSEvent) {
        handleMouseUp(event, button: .right)
    }

    override func otherMouseUp(with event: NSEvent) {
        handleMouseUp(event, button: .other)
    }

    private func handleMouseUp(_ event: NSEvent, button: VirtualWindowMouseButton) {
        if isSyntheticHID(event) { return }
        defer { pressedButton = nil }
        guard let point = windowPoint(from: event) else { return }
        model?.virtualWindowMouseUp(at: point,
                                    button: button,
                                    clickCount: max(1, event.clickCount),
                                    modifiers: event.modifierFlags.intersection(.deviceIndependentFlagsMask))
    }

    override func scrollWheel(with event: NSEvent) {
        if isSyntheticHID(event) { return }
        guard let point = windowPoint(from: event, requireInsideImage: true) else { return }
        model?.virtualWindowScroll(at: point,
                                   deltaX: event.scrollingDeltaX,
                                   deltaY: event.scrollingDeltaY,
                                   precise: event.hasPreciseScrollingDeltas,
                                   modifiers: event.modifierFlags.intersection(.deviceIndependentFlagsMask))
    }

    // MARK: - Keyboard

    private static let specialKeyCodes: Set<UInt16> = [
        36, 48, 51, 53, 115, 116, 117, 119, 121, 123, 124, 125, 126,
        122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111
    ]

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let commandLike = modifiers.contains(.command) || modifiers.contains(.control)
        if commandLike {
            model?.virtualWindowKeyEvent(keyCode: event.keyCode,
                                         modifiers: modifiers,
                                         isCommandLike: true)
            return
        }
        // Let the system input method compose (including confirming/canceling
        // candidates with Space/Return/Escape/arrows); non-text keys come back
        // through doCommand(by:) and are forwarded to the real window.
        interpretKeyEvents([event])
    }

    override func keyUp(with event: NSEvent) {
        // Key-ups for forwarded key combos are posted together with their key-downs.
    }

    override func flagsChanged(with event: NSEvent) {
        // Modifier state is read from each mouse/key event.
    }

    func insertText(_ string: Any, replacementRange: NSRange) {
        clearMarkedText()
        let text: String
        if let value = string as? String {
            text = value
        } else if let value = string as? NSAttributedString {
            text = value.string
        } else {
            text = "\(string)"
        }
        if !text.isEmpty {
            model?.virtualWindowInsertText(text)
        }
    }

    override func doCommand(by selector: Selector) {
        let mapping: [Selector: UInt16] = [
            #selector(insertNewline(_:)): 36,
            #selector(insertTab(_:)): 48,
            #selector(deleteBackward(_:)): 51,
            #selector(deleteForward(_:)): 117,
            #selector(moveLeft(_:)): 123,
            #selector(moveRight(_:)): 124,
            #selector(moveDown(_:)): 125,
            #selector(moveUp(_:)): 126,
            #selector(cancelOperation(_:)): 53
        ]
        if let keyCode = mapping[selector] {
            model?.virtualWindowKeyEvent(keyCode: keyCode, modifiers: [], isCommandLike: false)
        } else if let event = NSApp.currentEvent, event.type == .keyDown, event.keyCode != 0 {
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            model?.virtualWindowKeyEvent(keyCode: event.keyCode, modifiers: modifiers, isCommandLike: false)
        }
    }

    // MARK: - NSTextInputClient (system IME proxy)

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        if let value = string as? String {
            markedTextStorage = value
        } else if let value = string as? NSAttributedString {
            markedTextStorage = value.string
        } else {
            markedTextStorage = "\(string)"
        }
        markedRangeStorage = markedTextStorage.isEmpty
            ? NSRange(location: NSNotFound, length: 0)
            : NSRange(location: 0, length: markedTextStorage.utf16.count)
        needsDisplay = true
    }

    func unmarkText() {
        clearMarkedText()
    }

    private func clearMarkedText() {
        if !markedTextStorage.isEmpty || markedRangeStorage.location != NSNotFound {
            markedTextStorage = ""
            markedRangeStorage = NSRange(location: NSNotFound, length: 0)
            needsDisplay = true
        }
    }

    func selectedRange() -> NSRange {
        NSRange(location: markedTextStorage.utf16.count, length: 0)
    }

    func markedRange() -> NSRange {
        markedRangeStorage
    }

    func hasMarkedText() -> Bool {
        !markedTextStorage.isEmpty
    }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        nil
    }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] {
        []
    }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        let anchor = lastClickViewPoint == .zero
            ? CGPoint(x: imageRect.minX + 16, y: imageRect.minY + 16)
            : lastClickViewPoint
        let rectInView = NSRect(x: anchor.x, y: anchor.y, width: 1, height: 20)
        let rectInWindow = convert(rectInView, to: nil)
        if let window {
            return window.convertToScreen(rectInWindow)
        }
        return .zero
    }

    func characterIndex(for point: NSPoint) -> Int {
        0
    }

    func characterIndex(for point: NSPoint, in rect: NSRect) -> Int {
        0
    }

    func baselineDeltaForCharacter(at index: Int) -> CGFloat {
        0
    }

    func drawsVerticallyForCharacter(at index: Int) -> Bool {
        false
    }

    func fractionOfDistanceThroughGlyph(for point: NSPoint) -> CGFloat {
        0
    }
}

private extension String {
    var utf16Count: Int { utf16.count }
}