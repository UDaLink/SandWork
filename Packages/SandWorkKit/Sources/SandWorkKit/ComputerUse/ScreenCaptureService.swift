import Foundation
import AppKit
import CoreGraphics
import ScreenCaptureKit

public enum ComputerUseError: LocalizedError, Sendable {
    case screenRecordingDenied
    case screenCaptureFailed(String)
    case accessibilityDenied
    case noTargetApp

    public var errorDescription: String? {
        switch self {
        case .screenRecordingDenied:
            return "需要“屏幕录制”权限才能捕获电脑画面。请在“系统设置 → 隐私与安全性 → 屏幕录制”中允许 SandWork。"
        case .screenCaptureFailed(let reason):
            return "屏幕捕获失败：\(reason)"
        case .accessibilityDenied:
            return "需要“辅助功能”权限才能读取界面控件并接管电脑。请在“系统设置 → 隐私与安全性 → 辅助功能”中允许 SandWork。"
        case .noTargetApp:
            return "没有找到可操作的可见应用窗口。"
        }
    }
}

/// ScreenCaptureKit wrapper. Captures the display containing SandWork while excluding
/// SandWork's own windows, so the virtual interface mirrors the desktop behind the app
/// instead of recursively capturing itself.
public enum ScreenCaptureService {
    public static var isAuthorized: Bool {
        CGPreflightScreenCaptureAccess()
    }

    @discardableResult
    public static func requestAuthorization() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    public static func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    public static func captureCGImage(maxWidth: CGFloat = 1440) async throws -> CGImage {
        guard isAuthorized else { throw ComputerUseError.screenRecordingDenied }
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            throw ComputerUseError.screenRecordingDenied
        }
        guard !content.displays.isEmpty else {
            throw ComputerUseError.screenCaptureFailed("没有检测到显示器")
        }
        let mainDisplayID = currentScreenDisplayID()
        let display = content.displays.first(where: { $0.displayID == mainDisplayID }) ?? content.displays[0]
        let ownBundle = Bundle.main.bundleIdentifier
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ownWindows: [SCWindow] = content.windows.filter { window in
            if let app = window.owningApplication {
                if app.processID == ownPID { return true }
                if let ownBundle, app.bundleIdentifier == ownBundle { return true }
            }
            return false
        }
        let filter = SCContentFilter(display: display, excludingWindows: ownWindows)
        let config = SCStreamConfiguration()
        let sourceWidth = max(1, display.width)
        let sourceHeight = max(1, display.height)
        let targetWidth = min(CGFloat(sourceWidth), max(64, maxWidth))
        let targetHeight = max(1, (targetWidth * CGFloat(sourceHeight) / CGFloat(sourceWidth)).rounded())
        config.width = Int(targetWidth)
        config.height = Int(targetHeight)
        config.showsCursor = true
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.ignoreShadowsSingleWindow = true
        config.scalesToFit = true

        let image: CGImage = try await withCheckedThrowingContinuation { continuation in
            SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) { image, error in
                if let image {
                    continuation.resume(returning: image)
                } else {
                    continuation.resume(throwing: ComputerUseError.screenCaptureFailed(error?.localizedDescription ?? "未知错误"))
                }
            }
        }
        return image
    }

    public static func captureJPEG(maxWidth: CGFloat = 1440, compression: CGFloat = 0.72) async throws -> Data {
        let image = try await captureCGImage(maxWidth: maxWidth)
        let rep = NSBitmapImageRep(cgImage: image)
        guard let data = rep.representation(using: .jpeg, properties: [.compressionFactor: compression]) else {
            throw ComputerUseError.screenCaptureFailed("无法编码截图")
        }
        return data
    }

    private static func currentScreenDisplayID() -> CGDirectDisplayID {
        if let screen = NSScreen.main,
           let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
            return CGDirectDisplayID(number.uint32Value)
        }
        return CGMainDisplayID()
    }
}
