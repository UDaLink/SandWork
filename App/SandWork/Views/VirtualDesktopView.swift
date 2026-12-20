import SwiftUI
import AppKit
import SandWorkKit

/// Fourth content-pane mode: a live mirror of the desktop (excluding SandWork's own
/// windows). When the user starts "接管电脑", the SandWork window floats above normal
/// apps and turns click-through only during synthesized input, so the AI operates the
/// real desktop behind this live mirror.
struct VirtualDesktopView: View {
    @EnvironmentObject var model: AppModel
    @State private var desktopImage: NSImage?
    @State private var screenAuthorized = ScreenCaptureService.isAuthorized
    @State private var accessibilityAuthorized = DefaultAppWindowController.isAccessibilityTrusted(prompt: false)
    @State private var captureError: String?

    var body: some View {
        ZStack {
            Color(nsColor: .windowBackgroundColor)
            if let desktopImage {
                GeometryReader { proxy in
                    Image(nsImage: desktopImage)
                        .resizable()
                        .interpolation(.medium)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: proxy.size.width, height: proxy.size.height)
                }
            } else if screenAuthorized {
                VStack(spacing: 10) {
                    ProgressView()
                    Text(captureError ?? "正在连接虚拟桌面…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(24)
            } else {
                permissionPlaceholder
            }

            VStack(spacing: 0) {
                topOverlay
                Spacer(minLength: 0)
                HStack(alignment: .bottom, spacing: 12) {
                    actionLogPanel
                    Spacer(minLength: 0)
                }
            }
            .padding(12)
        }
        .clipped()
        .task {
            await captureLoop()
        }
    }

    // MARK: - Overlays

    private var topOverlay: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)
                Text(statusTitle)
                    .font(.caption.weight(.semibold))
                if let target = model.computerController.targetApplicationName,
                   model.isComputerTakeoverActive {
                    Text("· 当前目标：\(target)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.regularMaterial, in: Capsule())
            .overlay {
                Capsule().strokeBorder(Color.primary.opacity(0.08))
            }

            if let note = model.activeToolNote, model.isRunning {
                Text(note)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(.regularMaterial, in: Capsule())
            }

            Spacer(minLength: 4)

            if model.isComputerTakeoverActive {
                Button {
                    model.stopComputerTakeover()
                } label: {
                    Label("停止接管", systemImage: "stop.circle.fill")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .controlSize(.small)
                .help("立即停止 AI 操作电脑；也可以按全局快捷键 ⌃⌥⌘.")
            } else {
                Button {
                    model.requestComputerTakeover()
                } label: {
                    Label(model.pendingComputerTakeover ? "重新检查授权" : "接管电脑",
                          systemImage: model.pendingComputerTakeover ? "arrow.clockwise.circle" : "display")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .help("授权 AI 操作整个桌面。授权仅本次接管会话有效，直到你点击“停止接管”、按 ⌃⌥⌘. 或退出 SandWork。")
            }
        }
    }

    private var statusTitle: String {
        if model.isComputerTakeoverActive { return "AI 已接管电脑" }
        if model.pendingComputerTakeover { return "等待系统授权" }
        return "虚拟界面 · 仅预览"
    }

    private var statusColor: Color {
        if model.isComputerTakeoverActive { return .green }
        if model.pendingComputerTakeover { return .orange }
        return .secondary
    }

    private var actionLogPanel: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "list.bullet.rectangle")
                    .font(.caption2)
                Text("AI 操作记录")
                    .font(.caption2.weight(.semibold))
                Spacer(minLength: 8)
            }
            .foregroundStyle(.secondary)

            if model.computerActionLog.isEmpty {
                Text(model.isComputerTakeoverActive ? "等待你在对话框发送指令…" : "尚未接管电脑")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(Array(model.computerActionLog.enumerated()), id: \.offset) { index, line in
                                Text(line)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(.primary.opacity(0.86))
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .id(index)
                            }
                        }
                    }
                    .frame(maxHeight: 108)
                    .onChange(of: model.computerActionLog.count) { _, newCount in
                        if newCount > 0 {
                            withAnimation(.easeOut(duration: 0.12)) {
                                proxy.scrollTo(newCount - 1, anchor: .bottom)
                            }
                        }
                    }
                }
            }
        }
        .padding(9)
        .frame(width: 310, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08))
        }
        .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
        .opacity(model.computerActionLog.isEmpty && !model.isComputerTakeoverActive && !model.pendingComputerTakeover ? 0.75 : 1)
    }

    private var permissionPlaceholder: some View {
        VStack(spacing: 14) {
            Image(systemName: "display")
                .font(.system(size: 42, weight: .light))
                .foregroundStyle(.secondary)
            Text("虚拟界面需要系统权限")
                .font(.headline)
            Text("开启“屏幕录制”后，虚拟界面才能在这里实时显示桌面（已排除 SandWork 自身窗口）；开启“辅助功能”并点击“接管电脑”后，AI 才能读取控件树与点击、输入。授权仅本次接管会话有效。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 470)

            HStack(spacing: 10) {
                permissionStatusBadge(title: "屏幕录制", granted: screenAuthorized)
                permissionStatusBadge(title: "辅助功能", granted: accessibilityAuthorized)
            }

            HStack(spacing: 10) {
                if !screenAuthorized {
                    Button("打开屏幕录制设置") {
                        ScreenCaptureService.requestAuthorization()
                        ScreenCaptureService.openScreenRecordingSettings()
                    }
                }
                if !accessibilityAuthorized {
                    Button("打开辅助功能设置") {
                        _ = DefaultAppWindowController.isAccessibilityTrusted(prompt: true)
                        DefaultAppWindowController.openAccessibilitySettings()
                    }
                }
                Button("重新检查") {
                    refreshPermissions()
                }
                .buttonStyle(.borderedProminent)
            }
            .controlSize(.regular)

            Text("提示：macOS 的“屏幕录制”权限首次开启后，可能需要退出并重新打开 SandWork 才会生效。")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 470)
        }
        .padding(28)
    }

    private func permissionStatusBadge(title: String, granted: Bool) -> some View {
        HStack(spacing: 5) {
            Image(systemName: granted ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundStyle(granted ? Color.green : Color.orange)
            Text("\(title)：\(granted ? "已授权" : "未授权")")
                .font(.caption)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.05), in: Capsule())
    }

    // MARK: - Capture loop

    @MainActor
    private func refreshPermissions() {
        let screen = ScreenCaptureService.isAuthorized
        let ax = DefaultAppWindowController.isAccessibilityTrusted(prompt: false)
        screenAuthorized = screen
        accessibilityAuthorized = ax
        if screen && model.pendingComputerTakeover && ax {
            model.requestComputerTakeover()
        }
        model.computerPermissionRevision += 1
    }

    private func captureLoop() async {
        while !Task.isCancelled {
            let screen = ScreenCaptureService.isAuthorized
            let ax = DefaultAppWindowController.isAccessibilityTrusted(prompt: false)
            if screen != screenAuthorized || ax != accessibilityAuthorized {
                screenAuthorized = screen
                accessibilityAuthorized = ax
            }
            if screen {
                do {
                    let image = try await ScreenCaptureService.captureCGImage(maxWidth: 1600)
                    let nsImage = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
                    desktopImage = nsImage
                    captureError = nil
                } catch {
                    captureError = error.localizedDescription
                    if !ScreenCaptureService.isAuthorized {
                        screenAuthorized = false
                        desktopImage = nil
                    }
                }
            } else {
                desktopImage = nil
                captureError = nil
            }
            try? await Task.sleep(nanoseconds: 520_000_000)
        }
    }
}
