import SwiftUI
import AppKit

@main
struct SandWorkApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup("SandWork") {
            MainView()
                .environmentObject(model)
                .onAppear {
                    NSApp.setActivationPolicy(.regular)
                    NSApp.activate(ignoringOtherApps: true)
                }
        }
        .defaultSize(width: 1320, height: 840)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("引用文件…") {
                    model.presentImportPanel()
                }
                .keyboardShortcut("o", modifiers: .command)
            }
            CommandGroup(replacing: .saveItem) {
                Button("保存") {
                    NotificationCenter.default.post(name: .sandWorkSave, object: nil)
                }
                .keyboardShortcut("s", modifiers: .command)
            }
            CommandMenu("工作区") {
                Button("新建工作区") { model.createWorkspace() }
                Button("重命名当前工作区…") { model.beginRenameWorkspace() }
                Divider()
                Button("推送当前文件…") { model.openPushSheet() }
                    .disabled(model.selectedFile == nil || model.isRunning)
            }
        }

        Settings {
            SettingsView()
                .environmentObject(model)
        }
    }
}