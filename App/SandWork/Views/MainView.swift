import SwiftUI
import UniformTypeIdentifiers
import SandWorkKit

extension Notification.Name {
    static let sandWorkSave = Notification.Name("dev.sandwork.save")
}

struct MainView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        HSplitView {
            SidebarView()
                .frame(minWidth: 250, idealWidth: 280, maxWidth: 340)
            EditorPaneView()
                .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
            if model.showAISidebar {
                AISidebarView()
                    .frame(minWidth: 340, idealWidth: 380, maxWidth: 480)
            }
        }
        .frame(minWidth: 1100, minHeight: 700)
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
        .alert("提示", isPresented: messageBinding) {
            Button("好") {}
        } message: {
            Text(model.errorMessage ?? model.infoMessage ?? "")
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

    private var messageBinding: Binding<Bool> {
        Binding(
            get: { model.errorMessage != nil || model.infoMessage != nil },
            set: { showing in
                if !showing {
                    model.errorMessage = nil
                    model.infoMessage = nil
                }
            }
        )
    }
}