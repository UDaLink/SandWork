import SwiftUI
import UniformTypeIdentifiers
import SandWorkKit

struct EditorPaneView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Group {
            if model.settings.editorMode == .virtual {
                VStack(spacing: 0) {
                    if let file = model.selectedFile, model.currentWorkspace != nil {
                        header(file: file)
                    } else {
                        virtualTitleBar
                    }
                    Divider()
                    modeBar(file: model.selectedFile)
                    Divider()
                    VirtualDesktopView()
                }
            } else if let file = model.selectedFile, model.currentWorkspace != nil {
                VStack(spacing: 0) {
                    header(file: file)
                    Divider()
                    if file.kind.supportsContentModes {
                        modeBar(file: file)
                        Divider()
                    }
                    content(file: file)
                }
            } else {
                EmptyStateView(systemImage: "doc.on.doc",
                               title: "还没有选中文件",
                               message: "点击右上角的“引用文件”，或把文件、文件夹直接拖到这里。\nSandWork 只会拷贝到工作区，原始文件始终保持只读。")
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .onReceive(NotificationCenter.default.publisher(for: .sandWorkSave)) { _ in
            model.saveCurrentFile()
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard !urls.isEmpty else { return false }
            Task { await model.importURLs(urls) }
            return true
        }
    }

    private func header(file: WorkspaceFile) -> some View {
        HStack(spacing: 10) {
            Image(systemName: file.kind.iconName)
                .font(.title3)
                .foregroundStyle(Color.accentColor)
            Text(file.displayName)
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.middle)
            TagBadge(text: file.kind.displayName)
            if let version = file.currentVersion {
                VersionBadge(text: version.label)
            }
            if model.isEditorDirty {
                Text("未保存")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.orange)
            }
            Spacer(minLength: 8)

            if file.kind.isBuiltInEditable {
                Button {
                    model.saveCurrentFile()
                } label: {
                    Label("保存", systemImage: "square.and.arrow.down")
                }
                .labelStyle(.iconOnly)
                .help("保存")
                .disabled(!model.isEditorDirty || model.isRunning)
                .keyboardShortcut("s", modifiers: .command)
            } else {
                Button {
                    model.manualSnapshot()
                } label: {
                    Label("保存版本", systemImage: "camera.aperture")
                }
                .labelStyle(.iconOnly)
                .help("保存版本")
                .disabled(model.isRunning)
            }
            Button {
                model.openPushSheet()
            } label: {
                Label("推送…", systemImage: "arrow.up.doc")
            }
            .labelStyle(.iconOnly)
            .help("推送…")
            .disabled(model.isRunning)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var virtualTitleBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "display")
                .font(.title3)
                .foregroundStyle(Color.accentColor)
            Text("虚拟界面")
                .font(.headline)
            Text(model.isComputerTakeoverActive ? "AI 已接管电脑" : "实时桌面预览")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private static let toolbarIconSize: CGFloat = 15

    private func modeBar(file: WorkspaceFile?) -> some View {
        HStack(spacing: 8) {
            Text("内容区模式")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Picker("内容区模式",
                   selection: Binding(get: { model.settings.editorMode },
                                      set: { model.setEditorMode($0) })) {
                ForEach(EditorMode.allCases, id: \.self) { mode in
                    Image(systemName: modeIconName(mode))
                        .font(.system(size: Self.toolbarIconSize, weight: .regular))
                        .frame(width: 18, height: 18)
                        .accessibilityLabel(Text(mode.displayName))
                        .tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .frame(height: 24)
            .help("内容区模式：预览为内置预览；应用窗口为把默认应用窗口最小化到 Dock，并在应用窗口区以虚拟窗口显示、可直接操作；并排为默认应用窗口与 SandWork 左右并排；虚拟界面在内容区实时显示桌面，可配合“接管电脑”让 AI 操作整个桌面")
            Spacer(minLength: 4)
            if model.settings.editorMode != .virtual,
               let file, file.kind.supportsContentModes {
                Button {
                    model.openInDefaultApp()
                } label: {
                    Label("用默认应用打开", systemImage: "arrow.up.forward.app")
                        .font(.system(size: Self.toolbarIconSize, weight: .regular))
                        .frame(width: 24, height: 24)
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .disabled(model.isRunning)
                .help("用默认应用打开：在系统默认应用中打开工作区副本；保存后会自动生成版本")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
    }

    @ViewBuilder
    private func content(file: WorkspaceFile) -> some View {
        if file.kind.isBuiltInEditable {
            VStack(spacing: 0) {
                TextEditor(text: Binding(get: { model.editorText }, set: { model.updateEditorText($0) }))
                    .font(.system(size: 13.5, design: .monospaced))
                    .lineSpacing(4)
                    .scrollContentBackground(.hidden)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .disabled(model.isRunning)
                if model.isRunning {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("AI 正在处理文件，编辑区暂时只读")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.bar)
                }
            }
        } else if file.kind == .other {
            EmptyStateView(systemImage: "doc",
                           title: "暂不支持内置预览",
                           message: "这个格式仍会被安全地拷贝到工作区、保留版本快照并可推送回源位置；也可以让 AI 读取、重命名、删除或尝试转换为可编辑格式。")
        } else if file.kind.supportsContentModes {
            VStack(spacing: 0) {
                statusBanner(for: file)
                switch model.settings.editorMode {
                case .preview, .sideBySide:
                    previewContent(file: file)
                case .appWindow:
                    appWindowContent(file: file)
                case .virtual:
                    VirtualDesktopView()
                }
            }
        }
    }

    @ViewBuilder
    private func statusBanner(for file: WorkspaceFile) -> some View {
        let mode = model.settings.editorMode
        switch mode {
        case .preview:
            EmptyView()
        case .sideBySide:
            switch model.defaultAppStatus {
            case .idle:
                EmptyView()
            case .opening:
                BannerView(text: "正在打开默认应用…", systemImage: "hourglass")
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
            case .needsAccessibility:
                accessibilityBanner
            case .needsScreenRecording:
                screenRecordingBanner
            case .arranged(let appName):
                BannerView(text: "已在右侧并排打开“\(appName)”；保存后会自动生成版本。", systemImage: "rectangle.split.2x1")
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
            case .failed(let message):
                failureBanner(message: message)
            }
        case .appWindow:
            switch model.defaultAppStatus {
            case .idle, .arranged:
                EmptyView()
            case .opening:
                BannerView(text: "正在打开默认应用并准备应用窗口区…", systemImage: "hourglass")
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
            case .needsAccessibility:
                accessibilityBanner
            case .needsScreenRecording:
                screenRecordingBanner
            case .failed(let message):
                failureBanner(message: message)
            }
        case .virtual:
            EmptyView()
        }
    }

    private var accessibilityBanner: some View {
        actionBanner(text: "需要“辅助功能”权限才能使用应用窗口区或并排默认应用窗口。请在“系统设置 → 隐私与安全性 → 辅助功能”中打开 SandWork 开关；若列表中没有 SandWork，请点击“+”从“应用程序”添加 SandWork.app。授权后回到 SandWork 会自动重试。",
                     systemImage: "hand.raised",
                     actionTitle: "打开系统设置") {
            model.openAccessibilitySettings()
        }
    }

    private var screenRecordingBanner: some View {
        actionBanner(text: "需要“屏幕录制”权限才能在应用窗口区显示默认应用窗口画面。请在“系统设置 → 隐私与安全性 → 录屏与系统录音”中打开 SandWork 开关；如已开启仍提示未授权，请关闭后重新打开开关并重启 SandWork。",
                     systemImage: "record.circle",
                     actionTitle: "打开系统设置") {
            model.openScreenRecordingSettings()
        }
    }

    private func failureBanner(message: String) -> some View {
        actionBanner(text: message,
                     systemImage: "exclamationmark.triangle",
                     actionTitle: "重试") {
            model.retryDefaultAppLayout()
        }
    }

    private func actionBanner(text: String,
                              systemImage: String,
                              actionTitle: String,
                              action: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
                .foregroundStyle(.orange)
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button(actionTitle, action: action)
                .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .padding(.horizontal, 12)
        .padding(.top, 8)
    }

    @ViewBuilder
    private func previewContent(file: WorkspaceFile) -> some View {
        if let url = workingCopyURL(for: file) {
            let token = "\(file.currentVersionID.uuidString)-\(model.previewRefreshToken.uuidString)"
            if file.kind == .pdf {
                PDFPreviewView(url: url, refreshToken: token)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                QuickLookPreviewView(url: url, refreshToken: token)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            EmptyStateView(systemImage: "doc",
                           title: "预览不可用",
                           message: "找不到工作区副本。")
        }
    }

    @ViewBuilder
    private func appWindowContent(file: WorkspaceFile) -> some View {
        ZStack {
            Color(nsColor: .windowBackgroundColor)
            switch model.defaultAppStatus {
            case .opening:
                VStack(spacing: 10) {
                    ProgressView()
                    Text("正在打开默认应用并准备应用窗口区…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            case .needsAccessibility:
                placeholder(systemImage: "hand.raised",
                            title: "需要“辅助功能”权限",
                            message: "请在系统设置中允许 SandWork 使用辅助功能后返回，应用窗口区会自动重试。")
            case .needsScreenRecording:
                placeholder(systemImage: "record.circle",
                            title: "需要“屏幕录制”权限",
                            message: "请在系统设置的“录屏与系统录音”中允许 SandWork，应用窗口区才能显示默认应用窗口画面。")
            case .failed(let message):
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 32, weight: .light))
                        .foregroundStyle(.tertiary)
                    Text("无法显示应用窗口：\(message)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("重试") {
                        model.retryDefaultAppLayout()
                    }
                    .controlSize(.small)
                }
                .padding(24)
            case .idle:
                placeholder(systemImage: "macwindow.on.rectangle",
                            title: "应用窗口区",
                            message: "默认应用窗口会最小化到 Dock，并在这里以虚拟窗口显示，可直接点击、滚动、拖拽和输入。")
            case .arranged(let appName):
                switch model.virtualAppWindowPhase {
                case .live:
                    if let image = model.virtualAppWindowImage,
                       model.virtualAppWindowSize.width > 1,
                       model.virtualAppWindowSize.height > 1 {
                        VirtualAppWindowView(image: image,
                                             windowSize: model.virtualAppWindowSize,
                                             model: model)
                    } else {
                        VStack(spacing: 10) {
                            ProgressView()
                            Text("正在准备“\(appName)”的虚拟窗口…")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                case .closed:
                    VStack(spacing: 12) {
                        Image(systemName: "macwindow.badge.minus")
                            .font(.system(size: 32, weight: .light))
                            .foregroundStyle(.tertiary)
                        Text("“\(appName)”窗口已关闭")
                            .font(.callout.weight(.medium))
                        Text("可以重新在应用窗口区打开这个文件。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("重新打开") {
                            model.reopenVirtualAppWindow()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    .padding(24)
                case .fullScreen:
                    placeholder(systemImage: "arrow.up.left.and.arrow.down.right",
                                title: "“\(appName)”正在全屏显示",
                                message: "请在桌面上操作全屏窗口；退出全屏后会自动回到应用窗口区。")
                case .dialog:
                    placeholder(systemImage: "macwindow.on.rectangle",
                                title: "“\(appName)”正在桌面显示对话框",
                                message: "请在桌面上的真实窗口中完成操作；关闭对话框后会自动最小化回 Dock，并回到应用窗口区。")
                case .none:
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("正在准备“\(appName)”的虚拟窗口…")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }

    private func placeholder(systemImage: String, title: String, message: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(.tertiary)
            Text(title)
                .font(.callout.weight(.medium))
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)
        }
        .padding(24)
    }

    private func workingCopyURL(for file: WorkspaceFile) -> URL? {
        guard let workspace = model.currentWorkspace else { return nil }
        return model.workspaceManager.workingCopyURL(workspaceID: workspace.id, file: file)
    }

    private func modeIconName(_ mode: EditorMode) -> String {
        switch mode {
        case .preview: return "eye"
        case .appWindow: return "macwindow.on.rectangle"
        case .sideBySide: return "rectangle.split.2x1"
        case .virtual: return "display"
        }
    }
}