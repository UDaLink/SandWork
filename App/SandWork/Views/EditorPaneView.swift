import SwiftUI
import UniformTypeIdentifiers
import SandWorkKit

struct EditorPaneView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Group {
            if let file = model.selectedFile, let workspace = model.currentWorkspace {
                VStack(spacing: 0) {
                    header(file: file)
                    Divider()
                    metadataBar(file: file, workspace: workspace)
                    Divider()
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

            if file.kind.opensInDefaultApp {
                Button {
                    model.openInDefaultApp()
                } label: {
                    Label("用默认应用打开", systemImage: "arrow.up.forward.app")
                }
                .disabled(model.isRunning)
                .help("在系统默认应用中打开工作区副本；保存后会自动生成版本")
            }
            if file.kind.isBuiltInEditable {
                Button {
                    model.saveCurrentFile()
                } label: {
                    Label("保存", systemImage: "square.and.arrow.down")
                }
                .disabled(!model.isEditorDirty || model.isRunning)
                .keyboardShortcut("s", modifiers: .command)
            } else {
                Button {
                    model.manualSnapshot()
                } label: {
                    Label("保存版本", systemImage: "camera.aperture")
                }
                .disabled(model.isRunning)
            }
            Button {
                model.openPushSheet()
            } label: {
                Label("推送…", systemImage: "arrow.up.doc")
            }
            .disabled(model.isRunning)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private func metadataBar(file: WorkspaceFile, workspace: Workspace) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "lock.fill")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text("源文件只读：\(file.originalPath ?? "无（工作区内新建）")")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            Spacer(minLength: 8)
            if let version = file.currentVersion {
                Text("\(AppFormat.byteCount(version.byteSize)) · \(AppFormat.shortDate(version.createdAt))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .background(Color.secondary.opacity(0.05))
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
                           title: "暂不支持预览和 AI 编辑",
                           message: "这个格式仍会被安全地拷贝到工作区、保留版本快照并可推送回源位置。")
        } else {
            VStack(spacing: 0) {
                BannerView(text: bannerText(for: file), systemImage: file.kind == .pdf ? "eye" : "info.circle")
                    .padding(.horizontal, 14)
                    .padding(.top, 12)
                if model.isLoadingPreview {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("正在解析文件内容…")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        Text(model.previewText.isEmpty ? "（未提取到文本内容）" : model.previewText)
                            .font(.system(size: 13, design: .monospaced))
                            .lineSpacing(4)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(16)
                    }
                    if model.isPreviewTruncated {
                        Text("预览仅显示前 20 万字符；AI 可按需分段读取完整内容。")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(.bar)
                    }
                }
            }
        }
    }

    private func bannerText(for file: WorkspaceFile) -> String {
        switch file.kind {
        case .pdf:
            return "PDF 为只读解析：AI 可以阅读，但不能直接修改。"
        case .docx, .xlsx, .pptx:
            return "当前显示的是从工作区副本提取的文本。点击“用默认应用打开”编辑副本，保存后 SandWork 会自动生成版本；AI 的修改也会应用到副本。"
        default:
            return ""
        }
    }
}