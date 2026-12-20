import SwiftUI
import UniformTypeIdentifiers
import SandWorkKit

extension Notification.Name {
    static let sandWorkSave = Notification.Name("dev.sandwork.save")
}

struct MainView: View {
    @EnvironmentObject var model: AppModel

    @State private var fileSidebarWidth: CGFloat?
    @State private var aiSidebarWidth: CGFloat?
    @State private var dragStartWidth: CGFloat?
    @State private var draggingSidebar: SidebarEdge?

    private enum SidebarEdge {
        case file
        case ai
    }

    private let minCenterWidth: CGFloat = 360
    private let fileMinWidth: CGFloat = 170
    private let fileMaxWidth: CGFloat = 360
    private let aiMinWidth: CGFloat = 260
    private let aiMaxWidth: CGFloat = 460
    private let dividerWidth: CGFloat = 5

    var body: some View {
        GeometryReader { proxy in
            let totalWidth = proxy.size.width
            let showFile = model.showFileSidebar
            let showAI = model.showAISidebar
            let dividers = dividerWidth * CGFloat((showFile ? 1 : 0) + (showAI ? 1 : 0))
            let widths = effectiveSidebarWidths(totalWidth: totalWidth,
                                               showFile: showFile,
                                               showAI: showAI,
                                               dividers: dividers)

            HStack(spacing: 0) {
                if showFile {
                    SidebarView()
                        .frame(width: widths.file)
                    paneDivider(.file,
                                totalWidth: totalWidth,
                                fileWidth: widths.file,
                                aiWidth: widths.ai,
                                dividers: dividers)
                }

                EditorPaneView()
                    .frame(minWidth: minCenterWidth, maxWidth: .infinity, maxHeight: .infinity)

                if showAI {
                    paneDivider(.ai,
                                totalWidth: totalWidth,
                                fileWidth: widths.file,
                                aiWidth: widths.ai,
                                dividers: dividers)
                    AISidebarView()
                        .frame(width: widths.ai)
                }
            }
            .frame(width: totalWidth, height: proxy.size.height)
            .animation(.easeInOut(duration: 0.15), value: showFile)
            .animation(.easeInOut(duration: 0.15), value: showAI)
        }
        .frame(minWidth: 830, minHeight: 620)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if model.isImporting {
                    ProgressView().controlSize(.small)
                }
                Button {
                    model.presentImportPanel()
                } label: {
                    Label("引用文件", systemImage: "plus.rectangle.on.folder")
                }
                .help("引用文件或文件夹到当前工作区（只拷贝，不改动源文件）")

                Button {
                    model.openPushSheet()
                } label: {
                    Label("推送…", systemImage: "arrow.up.doc")
                }
                .disabled(model.selectedFile == nil || model.isRunning)
                .help("把当前文件推送回源文件所在位置")

                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        model.showFileSidebar.toggle()
                    }
                } label: {
                    Label("文件侧栏", systemImage: "sidebar.left")
                }
                .help("显示或隐藏文件侧栏")

                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        model.showAISidebar.toggle()
                    }
                } label: {
                    Label("AI 侧栏", systemImage: "sidebar.right")
                }
                .help("显示或隐藏 AI 侧栏")
            }
        }
        .task {
            await model.monitorExternalChanges()
        }
        .sheet(isPresented: $model.showPushSheet) {
            PushSheet()
                .environmentObject(model)
        }
        .sheet(isPresented: $model.showDiffSheet) {
            DiffSheet()
                .environmentObject(model)
        }
        .overlay(alignment: .topTrailing) {
            if let message = model.infoMessage {
                infoToast(message)
            }
        }
        .animation(.easeOut(duration: 0.2), value: model.infoMessage)
        .alert("提示", isPresented: errorBinding) {
            Button("好") {}
        } message: {
            Text(model.errorMessage ?? "")
        }
        .alert("重命名工作区", isPresented: $model.showRenameWorkspace) {
            TextField("工作区名称", text: $model.renameWorkspaceText)
            Button("取消", role: .cancel) {}
            Button("确定") { model.confirmRenameWorkspace() }
        }
        .alert("删除工作区？", isPresented: $model.showDeleteWorkspaceConfirm) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) { model.deleteCurrentWorkspace() }
        } message: {
            Text("将删除工作区“\(model.currentWorkspace?.name ?? "")”内的全部副本、版本和对话记录。源文件不会受影响。")
        }
    }

    private var errorBinding: Binding<Bool> {
        Binding(
            get: { model.errorMessage != nil },
            set: { showing in
                if !showing {
                    model.errorMessage = nil
                }
            }
        )
    }

    private func infoToast(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .font(.callout)
            Text(message)
                .font(.callout)
                .foregroundStyle(.primary)
                .lineLimit(3)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08))
        }
        .shadow(color: .black.opacity(0.12), radius: 10, y: 3)
        .frame(maxWidth: 440, alignment: .trailing)
        .padding(.top, 14)
        .padding(.trailing, 14)
        .allowsHitTesting(false)
        .transition(.opacity.combined(with: .move(edge: .top)))
        .task(id: message) {
            try? await Task.sleep(for: .seconds(3.5))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                if model.infoMessage == message {
                    model.infoMessage = nil
                }
            }
        }
    }

    private func effectiveSidebarWidths(totalWidth: CGFloat,
                                        showFile: Bool,
                                        showAI: Bool,
                                        dividers: CGFloat) -> (file: CGFloat, ai: CGFloat) {
        var file = showFile ? (fileSidebarWidth ?? defaultFileWidth(totalWidth: totalWidth)) : 0
        var ai = showAI ? (aiSidebarWidth ?? defaultAIWidth(totalWidth: totalWidth)) : 0

        let available = totalWidth - dividers - minCenterWidth
        if showFile && showAI {
            let overflow = file + ai - available
            if overflow > 0 {
                let shrinkAI = min(overflow, max(0, ai - aiMinWidth))
                ai -= shrinkAI
                file = max(fileMinWidth, file - (overflow - shrinkAI))
            }
        } else if showFile {
            file = min(file, max(fileMinWidth, available))
        } else if showAI {
            ai = min(ai, max(aiMinWidth, available))
        }
        return (file, ai)
    }

    private func defaultFileWidth(totalWidth: CGFloat) -> CGFloat {
        min(fileMaxWidth, max(fileMinWidth, totalWidth * 0.13))
    }

    private func defaultAIWidth(totalWidth: CGFloat) -> CGFloat {
        min(330, max(aiMinWidth, totalWidth * 0.18))
    }

    private func paneDivider(_ edge: SidebarEdge,
                             totalWidth: CGFloat,
                             fileWidth: CGFloat,
                             aiWidth: CGFloat,
                             dividers: CGFloat) -> some View {
        ZStack {
            Color.clear
            Rectangle()
                .fill(Color(nsColor: .separatorColor))
                .frame(width: 1)
        }
        .frame(width: dividerWidth)
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    if draggingSidebar != edge {
                        draggingSidebar = edge
                        dragStartWidth = edge == .file ? fileWidth : aiWidth
                    }
                    guard let start = dragStartWidth else { return }
                    if edge == .file {
                        let otherWidth = model.showAISidebar ? aiWidth : 0
                        let maxWidth = max(fileMinWidth,
                                           min(fileMaxWidth, totalWidth - dividers - otherWidth - minCenterWidth))
                        fileSidebarWidth = min(max(start + value.translation.width, fileMinWidth), maxWidth)
                    } else {
                        let otherWidth = model.showFileSidebar ? fileWidth : 0
                        let maxWidth = max(aiMinWidth,
                                           min(aiMaxWidth, totalWidth - dividers - otherWidth - minCenterWidth))
                        aiSidebarWidth = min(max(start - value.translation.width, aiMinWidth), maxWidth)
                    }
                }
                .onEnded { _ in
                    draggingSidebar = nil
                    dragStartWidth = nil
                }
        )
    }
}