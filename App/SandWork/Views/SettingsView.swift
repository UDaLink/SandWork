import SwiftUI
import SandWorkKit

struct SettingsView: View {
    var body: some View {
        TabView {
            ModelSettingsView()
                .tabItem { Label("模型", systemImage: "cpu") }
            VoiceSettingsView()
                .tabItem { Label("语音", systemImage: "mic") }
            AboutView()
                .tabItem { Label("关于", systemImage: "info.circle") }
        }
        .padding(16)
        .frame(width: 640, height: 480)
    }
}

private struct ProviderDraft: Identifiable {
    var id: UUID { config.id }
    var config: AIProviderConfig
    var apiKey: String
    var isNew: Bool
}

private struct ModelSettingsView: View {
    @EnvironmentObject var model: AppModel
    @State private var draft: ProviderDraft?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("模型提供商")
                .font(.headline)
            Text("自带 API Key（BYOK）：支持 OpenAI 兼容接口、Anthropic，以及 Ollama / LM Studio 等本地模型。密钥保存在 macOS 钥匙串，SandWork 没有账号，也没有官方后端。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            List(selection: Binding(
                get: { model.settings.activeProviderID },
                set: { id in if let id { model.setActiveProvider(id) } }
            )) {
                ForEach(model.settings.providers) { provider in
                    HStack(spacing: 9) {
                        Image(systemName: provider.id == model.settings.activeProviderID ? "largecircle.fill.circle" : "circle")
                            .foregroundStyle(provider.id == model.settings.activeProviderID ? Color.accentColor : .secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(provider.name)
                                .font(.callout.weight(.medium))
                            Text("\(provider.kind.displayName) · \(provider.model) · \(provider.baseURL)\(provider.effectiveSupportsVision ? " · 支持图片" : "")")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer(minLength: 6)
                        Button("编辑") {
                            draft = ProviderDraft(config: provider, apiKey: model.loadAPIKey(for: provider), isNew: false)
                        }
                        .controlSize(.small)
                        Button {
                            model.deleteProvider(provider)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderless)
                        .help("删除提供商")
                    }
                    .padding(.vertical, 3)
                    .tag(provider.id)
                }
            }
            .listStyle(.bordered)
            .frame(minHeight: 210)

            HStack {
                Button {
                    let config = AIProviderConfig(name: "新提供商",
                                                  kind: .openAICompatible,
                                                  baseURL: "https://api.openai.com/v1",
                                                  model: "")
                    draft = ProviderDraft(config: config, apiKey: "", isNew: true)
                } label: {
                    Label("添加提供商", systemImage: "plus")
                }
                Spacer()
                Text("选中一行即可设为当前模型提供商")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            Divider()

            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("最大工具调用轮数")
                        .font(.callout.weight(.medium))
                    Text("单次回复中允许的最大工具调用轮数，达到上限后任务停止。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                TextField("", value: Binding(
                    get: { model.settings.maxToolIterations },
                    set: { model.setMaxToolIterations($0) }
                ), format: .number)
                .frame(width: 72)
                .multilineTextAlignment(.trailing)
                .textFieldStyle(.roundedBorder)
                .help("最大工具调用轮数")
                Stepper("", value: Binding(
                    get: { model.settings.maxToolIterations },
                    set: { model.setMaxToolIterations($0) }
                ), in: AppSettings.maxToolIterationsRange, step: 10)
                .labelsHidden()
                .help("最大工具调用轮数")
            }
        }
        .padding(6)
        .sheet(item: $draft) { item in
            ProviderEditorSheet(draft: item) { config, apiKey in
                model.saveProvider(config, apiKey: apiKey)
            }
        }
    }
}

private struct ProviderEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var config: AIProviderConfig
    @State private var apiKey: String
    let isNew: Bool
    let onSave: (AIProviderConfig, String) -> Void

    init(draft: ProviderDraft, onSave: @escaping (AIProviderConfig, String) -> Void) {
        _config = State(initialValue: draft.config)
        _apiKey = State(initialValue: draft.apiKey)
        self.isNew = draft.isNew
        self.onSave = onSave
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(isNew ? "添加模型提供商" : "编辑模型提供商")
                .font(.headline)
                .padding(.bottom, 10)

            Form {
                TextField("名称", text: $config.name)
                Picker("接口类型", selection: $config.kind) {
                    ForEach(AIProviderKind.allCases, id: \.self) { kind in
                        Text(kind.displayName).tag(kind)
                    }
                }
                TextField("接口地址（Base URL）", text: $config.baseURL)
                    .textFieldStyle(.roundedBorder)
                TextField("模型名称", text: $config.model)
                    .textFieldStyle(.roundedBorder)
                SecureField(config.kind == .anthropic ? "API Key（必填）" : "API Key（本地模型可留空）", text: $apiKey)
                    .textFieldStyle(.roundedBorder)
                VStack(alignment: .leading, spacing: 3) {
                    Toggle("支持图片输入（视觉）", isOn: Binding(
                        get: { config.effectiveSupportsVision },
                        set: { config.supportsVision = $0 }
                    ))
                    Text("开启后，接管电脑时 AI 可查看屏幕截图（主模型直接看图）；纯文本模型请关闭。未手动设置时按模型名称自动判断。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 8) {
                    Text("快速预设：")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("OpenAI") {
                        applyPreset(name: "OpenAI", kind: .openAICompatible, baseURL: "https://api.openai.com/v1", model: "gpt-4.1")
                    }
                    Button("Anthropic") {
                        applyPreset(name: "Anthropic", kind: .anthropic, baseURL: "https://api.anthropic.com", model: "claude-sonnet-4-5")
                    }
                    Button("Ollama（本地）") {
                        applyPreset(name: "Ollama（本地）", kind: .openAICompatible, baseURL: "http://localhost:11434/v1", model: config.model.isEmpty ? "qwen3:8b" : config.model)
                    }
                }
                .controlSize(.small)

                Text("密钥只保存在 macOS 钥匙串中，不会写入工作区、配置文件或日志。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .formStyle(.grouped)
            .frame(width: 520, height: 410)

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("保存") {
                    onSave(config, apiKey.trimmingCharacters(in: .whitespacesAndNewlines))
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(config.name.trimmed.isEmpty || config.baseURL.trimmed.isEmpty || config.model.trimmed.isEmpty)
            }
        }
        .padding(20)
    }

    private func applyPreset(name: String, kind: AIProviderKind, baseURL: String, model: String) {
        config.name = name
        config.kind = kind
        config.baseURL = baseURL
        config.model = model
    }
}

private struct VoiceSettingsView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Form {
            Section {
                Toggle("朗读 AI 回复", isOn: Binding(
                    get: { model.settings.voice.readRepliesAloud },
                    set: { value in
                        model.settings.voice.readRepliesAloud = value
                        model.persistSettings()
                    }
                ))
                Picker("语音识别语言", selection: Binding(
                    get: { model.settings.voice.localeIdentifier },
                    set: { value in
                        model.settings.voice.localeIdentifier = value
                        model.persistSettings()
                    }
                )) {
                    Text("中文（普通话）").tag("zh-CN")
                    Text("English (US)").tag("en-US")
                }
            } header: {
                Text("语音")
            }

            Section {
                Label("语音输入完全在本机完成：使用 macOS 端侧语音识别，音频不会上传。首次使用某种语言时，系统会自动下载对应的语音资源。", systemImage: "lock.shield")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Label("按住或按一下全局快捷键 ⌥Space 可开始/停止语音输入；也可以点击 AI 侧栏的麦克风按钮。", systemImage: "keyboard")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Label("在 AI 侧栏手动打开“免提模式”后才会持续监听：AI 说话或生成时直接开口即可打断；关闭免提模式会立即释放麦克风。应用启动时不会自动开启监听。", systemImage: "ear")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Text("说明")
            }
        }
        .formStyle(.grouped)
        .padding(6)
    }
}

private struct AboutView: View {
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "square.stack.3d.up.fill")
                .font(.system(size: 52))
                .foregroundStyle(Color.accentColor)
            Text("SandWork")
                .font(.title2.weight(.semibold))
            Text("版本 0.1.0")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("本地优先的 AI 文档工作台：源文件只读，工作区隔离，规则守卫从不缺席。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 30)
            Divider().padding(.vertical, 4)
            Text("Apache License 2.0")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("Copyright © 2026 The SandWork Authors")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(20)
    }
}