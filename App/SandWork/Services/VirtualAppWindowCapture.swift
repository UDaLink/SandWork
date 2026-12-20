import AppKit
import CoreGraphics
import ScreenCaptureKit

/// Repeatedly captures one real application window (by PID + title/frame) with
/// ScreenCaptureKit's desktop-independent single-window filter. Works while the
/// real window is minimized to the Dock or temporarily moved off-screen.
final class VirtualAppWindowCapture: @unchecked Sendable {
    private let pid: pid_t
    private let frame: CGRect
    private let titleHint: String
    private let pixelSize: CGSize

    var onFrame: ((CGImage) -> Void)?

    private var loopTask: Task<Void, Never>?
    private let stateLock = NSLock()
    private var stopped = false

    init(pid: pid_t, frame: CGRect, titleHint: String, pixelSize: CGSize) {
        self.pid = pid
        self.frame = frame
        self.titleHint = titleHint
        self.pixelSize = pixelSize
    }

    func start() {
        stop()
        stateLock.lock()
        stopped = false
        stateLock.unlock()
        loopTask = Task.detached(priority: .userInitiated) { [weak self] in
            await self?.runLoop()
        }
    }

    func stop() {
        stateLock.lock()
        stopped = true
        stateLock.unlock()
        loopTask?.cancel()
        loopTask = nil
    }

    private func isStopped() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return stopped
    }

    private func runLoop() async {
        var filter: SCContentFilter?
        while !Task.isCancelled && !isStopped() {
            do {
                if filter == nil {
                    filter = try await resolveFilter()
                    if filter == nil {
                        try? await Task.sleep(for: .milliseconds(220))
                        continue
                    }
                }
                guard let activeFilter = filter else { continue }
                let config = makeConfiguration()
                let image: CGImage = try await captureImage(filter: activeFilter, configuration: config)
                if Task.isCancelled || isStopped() { break }
                let callback = onFrame
                await MainActor.run {
                    callback?(image)
                }
                try? await Task.sleep(for: .milliseconds(70))
            } catch {
                filter = nil
                if Task.isCancelled || isStopped() { break }
                try? await Task.sleep(for: .milliseconds(260))
            }
        }
    }

    private func makeConfiguration() -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = max(64, Int(pixelSize.width))
        config.height = max(64, Int(pixelSize.height))
        config.showsCursor = false
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.ignoreShadowsSingleWindow = true
        config.colorSpaceName = CGColorSpace.sRGB
        return config
    }

    private func captureImage(filter: SCContentFilter, configuration: SCStreamConfiguration) async throws -> CGImage {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CGImage, Error>) in
            SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) { image, error in
                if let image {
                    continuation.resume(returning: image)
                } else {
                    continuation.resume(throwing: error ?? NSError(domain: "VirtualAppWindowCapture", code: 1))
                }
            }
        }
    }

    private func resolveFilter() async throws -> SCContentFilter? {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let candidates = content.windows.filter { window in
            guard let app = window.owningApplication else { return false }
            guard app.processID == pid else { return false }
            guard window.windowLayer == 0 else { return false }
            return window.frame.width > 20 && window.frame.height > 20
        }
        guard !candidates.isEmpty else { return nil }
        let hint = titleHint.lowercased()
        let baseHint = (titleHint as NSString).deletingPathExtension.lowercased()
        func score(_ window: SCWindow) -> CGFloat {
            var score: CGFloat = 0
            let title = (window.title ?? "").lowercased()
            if !title.isEmpty {
                if title.contains(hint) || title.contains(baseHint) { score += 2000 }
                else if title.contains(baseHint.prefix(6)) { score += 400 }
            }
            let dw = abs(window.frame.width - frame.width)
            let dh = abs(window.frame.height - frame.height)
            let dx = abs(window.frame.minX - frame.minX)
            let dy = abs(window.frame.minY - frame.minY)
            if dw < 6 && dh < 6 { score += 900 }
            if dx < 30 && dy < 30 && dw < 6 && dh < 6 { score += 700 }
            score -= dw + dh
            score -= min(dx + dy, 600) * 0.05
            // Prefer larger windows over tiny transient panels.
            score += min(window.frame.width * window.frame.height / 5000, 120)
            return score
        }
        guard let best = candidates.max(by: { score($0) < score($1) }) else { return nil }
        return SCContentFilter(desktopIndependentWindow: best)
    }
}