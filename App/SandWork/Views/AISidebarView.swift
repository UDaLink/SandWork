import SwiftUI
import SandWorkKit

struct AISidebarView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $model.sidebarTab) {
                ForEach(AISidebarTab.allCases, id: \.self) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider()

            switch model.sidebarTab {
            case .chat:
                ChatPanel()
            case .rules:
                RulesPanelView()
            }
        }
        .background(.regularMaterial)
        .alert("需要确认", isPresented: confirmationBinding) {
            Button("允许") { model.resolveConfirmation(true) }
            Button("拒绝", role: .cancel) { model.resolveConfirmation(false) }
        } message: {
            Text(confirmationMessage)
        }
    }

    private var confirmationBinding: Binding<Bool> {
        Binding(
            get: { model.pendingConfirmation != nil },
            set: { _ in }
        )
    }

    private var confirmationMessage: String {
        guard let request = model.pendingConfirmation else { return "" }
        return "\(request.action)\n\(request.detail)\n\n该操作由本地规则守卫拦截，需要你的明确允许。"
    }
}

private struct ChatPanel: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            conversationBar
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            ScopePickerView()
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            Divider()
            messageList
            Divider()
            ComposerView(voice: model.voice)
                .padding(12)
        }
    }

    private var conversationBar: some View {
        HStack(spacing: 8) {
            Menu {
                ForEach(model.conversations) { conversation in
                    Button {
                        model.selectConversation(conversation.id)
                    } label: {
                        if conversation.id == model.selectedConversationID {
                            Label(conversation.title, systemImage: "checkmark")
                        } else {
                            Text(conversation.title)
                        }
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "bubble.left.and.bubble.right")
                    Text(model.currentConversation?.title ?? "新对话")
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Image(systemName: "chevron.down")
                        .font(.caption2)
                }
                .font(.callout.weight(.medium))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .disabled(model.isRunning)

            Spacer(minLength: 4)

            if let config = model.activeProviderConfig {
                Text("\(config.name) · \(config.model)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            } else {
                Text("未配置模型")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }

            Button {
                model.newConversation()
            } label: {
                Image(systemName: "square.and.pencil")
            }
            .buttonStyle(.plain)
            .disabled(model.isRunning)
            .help("新建对话")

            Button {
                model.deleteCurrentConversation()
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.plain)
            .disabled(model.isRunning)
            .help("删除当前对话")
        }
    }

    private var messageList: some View {
        let messages = model.currentConversation?.messages ?? []
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if messages.isEmpty && !model.isRunning {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("和 AI 一起处理这些文件")
                                .font(.callout.weight(.medium))
                            Text("直接输入或说出你的要求。AI 可以读取和编辑工作区的全部文件；上方“涉及文件”只是重点上下文提示。修改会直接应用到工作区副本，回复结束后自动生成版本，随时可以回滚。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(10)
                        .background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                    }

                    ForEach(Array(messages.enumerated()), id: \.offset) { _, message in
                        MessageBubble(message: message)
                    }

                    if model.isRunning {
                        if !model.streamingText.isEmpty {
                            AssistantTextBubble(text: model.streamingText)
                        }
                        if let note = model.activeToolNote {
                            HStack(alignment: .top, spacing: 6) {
                                ProgressView().controlSize(.mini)
                                Text(note)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(3)
                            }
                            .padding(.horizontal, 2)
                        } else if model.streamingText.isEmpty {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.mini)
                                Text("正在思考…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    Color.clear.frame(height: 1).id("chat-bottom")
                }
                .padding(12)
            }
            .onChange(of: messages.count) { _, _ in
                proxy.scrollTo("chat-bottom", anchor: .bottom)
            }
            .onChange(of: model.streamingText) { _, _ in
                proxy.scrollTo("chat-bottom", anchor: .bottom)
            }
        }
    }
}

private struct ScopePickerView: View {
    @EnvironmentObject var model: AppModel
    @State private var expanded = false

    var body: some View {
        let files = model.currentWorkspace?.files ?? []
        let scope = model.selectedFileScopeIDs
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.12)) { expanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "checklist")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("涉及文件")
                        .font(.caption.weight(.semibold))
                    Text("重点 \(scope.count) / \(files.count)")
                        .font(.caption)
                        .foregroundStyle(scope.isEmpty ? .orange : .secondary)
                    Spacer()
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                if files.isEmpty {
                    Text("工作区里还没有文件")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(files) { file in
                                Button {
                                    model.toggleScope(fileID: file.id)
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: scope.contains(file.id) ? "checkmark.square.fill" : "square")
                                            .foregroundStyle(scope.contains(file.id) ? Color.accentColor : .secondary)
                                        Text(file.displayName)
                                            .font(.caption)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Spacer(minLength: 0)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .disabled(model.isRunning)
                            }
                        }
                        .padding(8)
                    }
                    .frame(maxHeight: 130)
                    .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                }
            } else if !scope.isEmpty {
                Text(scope.isEmpty ? "未勾选重点文件：AI 仍可操作整个工作区" : "已勾选 \(scope.count) 个重点文件：AI 也可操作工作区其他文件")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
    }
}

private struct MessageBubble: View {
    let message: AIMessage

    var body: some View {
        switch message.role {
        case .user:
            HStack {
                Spacer(minLength: 44)
                Text(message.content)
                    .font(.callout)
                    .foregroundStyle(.white)
                    .textSelection(.enabled)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 8)
                    .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        case .assistant:
            VStack(alignment: .leading, spacing: 5) {
                if !message.content.isEmpty {
                    AssistantTextBubble(text: message.content)
                }
                if !message.toolCalls.isEmpty {
                    Label("调用工具：" + message.toolCalls.map(\.name).joined(separator: "、"),
                          systemImage: "wrench.and.screwdriver")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 2)
                }
            }
        case .tool:
            HStack(alignment: .top, spacing: 5) {
                Image(systemName: "wrench.and.screwdriver")
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
                    .padding(.top, 2)
                Text(message.content.replacingOccurrences(of: "\n", with: " ").prefix(180))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(2)
            }
            .padding(.horizontal, 2)
        case .system:
            EmptyView()
        }
    }
}

private struct AssistantTextBubble: View {
    let text: String

    var body: some View {
        HStack {
            Text(.init(text))
                .font(.callout)
                .textSelection(.enabled)
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .frame(maxWidth: .infinity, alignment: .leading)
            Spacer(minLength: 24)
        }
    }
}

private struct ComposerView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var voice: VoiceInputService

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if voice.isPreparing || voice.isListening || !voice.volatileText.isEmpty {
                HStack(alignment: .top, spacing: 7) {
                    Circle()
                        .fill(voice.isListening ? Color.red : Color.orange)
                        .frame(width: 7, height: 7)
                        .padding(.top, 4)
                    Text(voice.isPreparing ? "正在准备本地语音识别…" :
                            (voice.volatileText.isEmpty ? (model.handsFreeActive ? "免提模式：正在听，可直接说话打断 AI" : "正在听…") : voice.volatileText))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                    Spacer(minLength: 0)
                }
                .padding(8)
                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            if let error = voice.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(alignment: .bottom, spacing: 7) {
                TextField("输入指令，或按 ⌥Space 说话…", text: $model.composerText, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.callout)
                    .lineLimit(1...6)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .disabled(model.isRunning)
                    .onSubmit {
                        model.sendMessage()
                    }

                Button {
                    model.toggleVoiceInput()
                } label: {
                    ZStack {
                        Circle()
                            .fill(voice.isListening ? Color.red : Color.secondary.opacity(0.15))
                            .frame(width: 32, height: 32)
                        if voice.isPreparing {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: voice.isListening ? "waveform" : "mic.fill")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(voice.isListening ? Color.white : Color.primary)
                        }
                    }
                }
                .buttonStyle(.plain)
                .help("⌥Space 开始/停止语音输入")

                if model.isRunning {
                    Button {
                        model.stopGeneration()
                    } label: {
                        Image(systemName: "stop.circle.fill")
                            .font(.system(size: 24))
                            .foregroundStyle(.red)
                    }
                    .buttonStyle(.plain)
                    .help("停止生成")
                } else {
                    Button {
                        model.sendMessage()
                    } label: {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 24))
                            .foregroundStyle(canSend ? Color.accentColor : Color.secondary.opacity(0.35))
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSend)
                    .help("发送")
                }
            }

            HStack(spacing: 8) {
                Button {
                    model.toggleHandsFree()
                } label: {
                    Label(model.handsFreeActive ? "免提模式：开" : "免提模式", systemImage: model.handsFreeActive ? "ear.fill" : "ear")
                        .font(.caption.weight(model.handsFreeActive ? .semibold : .regular))
                        .foregroundStyle(model.handsFreeActive ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.plain)
                .help("手动开启后持续监听语音，说话即可随时打断 AI；关闭即释放麦克风")

                Button {
                    model.toggleComputerTakeover()
                } label: {
                    Label(takeoverButtonTitle,
                          systemImage: model.isComputerTakeoverActive ? "stop.circle.fill" : "display")
                        .font(.caption.weight(model.isComputerTakeoverActive ? .semibold : .regular))
                        .foregroundStyle(model.isComputerTakeoverActive ? Color.red : (model.pendingComputerTakeover ? Color.orange : Color.secondary))
                }
                .buttonStyle(.plain)
                .help("接管电脑：授权 AI 操作整个桌面，仅在本次接管会话内有效；点击“停止接管”、按 ⌃⌥⌘. 或退出 SandWork 后失效。切回预览或应用窗口模式不影响接管。")

                Spacer(minLength: 4)

                Text(model.isComputerTakeoverActive ? "停止：⌃⌥⌘." : "本地语音 · ⌥Space")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
    }

    private var takeoverButtonTitle: String {
        if model.isComputerTakeoverActive { return "停止接管" }
        if model.pendingComputerTakeover { return "等待授权…" }
        return "接管电脑"
    }

    private var canSend: Bool {
        !model.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}