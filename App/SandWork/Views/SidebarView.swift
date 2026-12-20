import SwiftUI
import SandWorkKit

struct SidebarView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            workspaceHeader
            Divider()
            List {
                Section {
                    if let workspace = model.currentWorkspace, !workspace.files.isEmpty {
                        ForEach(workspace.files) { file in
                            fileRow(file)
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("还没有引用任何文件")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                            Button("引用文件…") { model.presentImportPanel() }
                                .controlSize(.small)
                        }
                        .padding(.vertical, 8)
                    }
                } header: {
                    HStack {
                        Text("文件")
                        Spacer()
                        if let count = model.currentWorkspace?.files.count, count > 0 {
                            Text("\(count)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                    }
                }

                if let file = model.selectedFile {
                    Section {
                        ForEach(Array(file.versions.reversed())) { version in
                            versionRow(version, file: file)
                        }
                    } header: {
                        Text("版本历史 · \(file.displayName)")
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }
            .listStyle(.sidebar)
            Divider()
            sourceFooter
        }
        .background(.regularMaterial)
    }

    private var workspaceHeader: some View {
        HStack(spacing: 10) {
            Image(systemName: "square.stack.3d.up.fill")
                .font(.title3)
                .foregroundStyle(Color.accentColor)
            Menu {
                ForEach(model.workspaces) { workspace in
                    Button {
                        model.selectWorkspace(workspace.id)
                    } label: {
                        if workspace.id == model.selectedWorkspaceID {
                            Label(workspace.name, systemImage: "checkmark")
                        } else {
                            Text(workspace.name)
                        }
                    }
                }
                Divider()
                Button {
                    model.revealWorkspaceInFinder()
                } label: {
                    Label("在访达中显示工作区文件夹", systemImage: "folder")
                }
                Divider()
                Button("新建工作区") { model.createWorkspace() }
                Button("重命名工作区…") { model.beginRenameWorkspace() }
                Button("删除当前工作区…") { model.showDeleteWorkspaceConfirm = true }
            } label: {
                HStack(spacing: 6) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(model.currentWorkspace?.name ?? "工作区")
                            .font(.headline)
                            .lineLimit(1)
                        Text("\(model.currentWorkspace?.files.count ?? 0) 个文件 · 源文件只读")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button {
                model.revealWorkspaceInFinder()
            } label: {
                Image(systemName: "folder")
            }
            .buttonStyle(.borderless)
            .help("在访达中显示工作区文件夹")
            .accessibilityLabel("在访达中显示工作区文件夹")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private func fileRow(_ file: WorkspaceFile) -> some View {
        let selected = model.selectedFileID == file.id
        return Button {
            model.selectFile(file.id)
        } label: {
            HStack(spacing: 9) {
                Image(systemName: file.kind.iconName)
                    .frame(width: 18)
                    .foregroundStyle(selected ? Color.accentColor : .secondary)
                Text(file.displayName)
                    .font(.callout.weight(selected ? .semibold : .regular))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .padding(.vertical, 4)
            .padding(.horizontal, 6)
            .background(selected ? Color.accentColor.opacity(0.13) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("用默认应用打开") {
                let alreadySelected = model.selectedFileID == file.id
                model.selectFile(file.id)
                if alreadySelected || model.settings.editorMode == .preview || model.settings.editorMode == .virtual || !file.kind.supportsContentModes {
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(150))
                        model.openInDefaultApp()
                    }
                }
            }
            if file.kind.opensInDefaultApp || file.kind == .pdf {
                EmptyView()
            }
        }
    }

    private func versionRow(_ version: FileVersion, file: WorkspaceFile) -> some View {
        let isCurrent = file.currentVersionID == version.id
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                VersionBadge(text: version.label)
                Text(version.reason.displayName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if isCurrent {
                    Text("当前")
                        .font(.caption2)
                        .foregroundStyle(Color.accentColor)
                }
            }
            if let summary = version.summary, !summary.isEmpty {
                Text(summary)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            HStack {
                Text("\(AppFormat.shortDate(version.createdAt)) · \(version.actor.displayName) · \(AppFormat.byteCount(version.byteSize))")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Spacer(minLength: 0)
            }
            HStack(spacing: 6) {
                Button("对比当前") {
                    model.compare(versionID: version.id)
                }
                .controlSize(.mini)
                .disabled(isCurrent)

                Button("回滚") {
                    model.rollback(to: version.id)
                }
                .controlSize(.mini)
                .disabled(model.isRunning)
            }
            .padding(.top, 1)
        }
        .padding(.vertical, 3)
    }

    @ViewBuilder
    private var sourceFooter: some View {
        if let file = model.selectedFile {
            VStack(alignment: .leading, spacing: 4) {
                Label("源文件只读", systemImage: "lock.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Text(file.originalPath ?? "此文件在工作区内新建，没有源文件")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(file.originalPath ?? "")
                if let version = file.currentVersion {
                    Text("\(AppFormat.byteCount(version.byteSize)) · \(AppFormat.shortDate(version.createdAt))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        }
    }
}