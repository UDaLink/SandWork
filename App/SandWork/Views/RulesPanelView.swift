import SwiftUI
import SandWorkKit

struct RulesPanelView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                baselineSection
                RuleListSection(title: "全局规则",
                                subtitle: "跨工作区持久生效，可在下方增删改；每次模型请求都会完整注入。",
                                rules: model.globalRules,
                                disabled: false,
                                onAdd: { model.addGlobalRule(title: $0, content: $1) },
                                onUpdate: { model.updateGlobalRule($0) },
                                onDelete: { model.deleteGlobalRule(id: $0) },
                                onToggle: { model.toggleGlobalRule(id: $0) })

                Divider()

                if let conversation = model.currentConversation {
                    RuleListSection(title: "会话规则",
                                    subtitle: "只对当前对话“\(conversation.title)”生效，随对话保存。",
                                    rules: conversation.sessionRules,
                                    disabled: model.isRunning,
                                    onAdd: { model.addSessionRule(title: $0, content: $1) },
                                    onUpdate: { model.updateSessionRule($0) },
                                    onDelete: { model.deleteSessionRule(id: $0) },
                                    onToggle: { model.toggleSessionRule(id: $0) })
                } else {
                    Text("当前没有对话")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(12)
        }
    }

    private var baselineSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "lock.shield.fill")
                    .foregroundStyle(Color.accentColor)
                Text("安全底线")
                    .font(.callout.weight(.semibold))
                Text("内置 · 只读")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            Text("以下规则不可编辑、不可关闭，优先级最高，并与本地守卫引擎的硬校验同时生效。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 5) {
                ForEach(Array(SafetyBaseline.rules.enumerated()), id: \.offset) { index, rule in
                    HStack(alignment: .top, spacing: 6) {
                        Text("\(index + 1).")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.tertiary)
                        Text(rule)
                            .font(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.accentColor.opacity(0.07), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
    }
}

private struct RuleListSection: View {
    let title: String
    let subtitle: String
    let rules: [Rule]
    let disabled: Bool
    let onAdd: (String, String) -> Void
    let onUpdate: (Rule) -> Void
    let onDelete: (UUID) -> Void
    let onToggle: (UUID) -> Void

    @State private var showAdd = false
    @State private var newTitle = ""
    @State private var newContent = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                    .font(.callout.weight(.semibold))
                Text("\(rules.filter(\.isEnabled).count) 条启用")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Spacer()
                Button {
                    withAnimation(.easeInOut(duration: 0.12)) { showAdd.toggle() }
                } label: {
                    Label("添加规则", systemImage: "plus")
                        .font(.caption)
                }
                .controlSize(.small)
                .disabled(disabled)
            }
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if showAdd {
                VStack(alignment: .leading, spacing: 6) {
                    TextField("规则名称", text: $newTitle)
                        .textFieldStyle(.roundedBorder)
                    TextField("规则内容，例如：所有日期统一改为 YYYY年MM月DD日", text: $newContent, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(2...4)
                    HStack {
                        Spacer()
                        Button("取消") {
                            showAdd = false
                            newTitle = ""
                            newContent = ""
                        }
                        .controlSize(.small)
                        Button("添加") {
                            onAdd(newTitle, newContent)
                            newTitle = ""
                            newContent = ""
                            showAdd = false
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                        .disabled(newContent.trimmed.isEmpty)
                    }
                }
                .padding(9)
                .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
            }

            if rules.isEmpty {
                Text("还没有规则")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .padding(.vertical, 4)
            } else {
                ForEach(rules) { rule in
                    RuleEditorRow(rule: rule,
                                  disabled: disabled,
                                  onUpdate: onUpdate,
                                  onDelete: { onDelete(rule.id) },
                                  onToggle: { onToggle(rule.id) })
                }
            }
        }
    }
}

private struct RuleEditorRow: View {
    let rule: Rule
    let disabled: Bool
    let onUpdate: (Rule) -> Void
    let onDelete: () -> Void
    let onToggle: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Toggle("", isOn: Binding(get: { rule.isEnabled }, set: { _ in onToggle() }))
                .labelsHidden()
                .toggleStyle(.checkbox)
                .disabled(disabled)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    TextField("规则名称", text: Binding(
                        get: { rule.title },
                        set: { value in
                            var updated = rule
                            updated.title = value
                            onUpdate(updated)
                        }
                    ))
                    .textFieldStyle(.plain)
                    .font(.caption.weight(.semibold))
                    .disabled(disabled)

                    Button(action: onDelete) {
                        Image(systemName: "trash")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .disabled(disabled)
                    .help("删除规则")
                }

                TextField("规则内容", text: Binding(
                    get: { rule.content },
                    set: { value in
                        var updated = rule
                        updated.content = value
                        onUpdate(updated)
                    }
                ), axis: .vertical)
                .textFieldStyle(.plain)
                .font(.caption)
                .foregroundStyle(rule.isEnabled ? Color.primary : Color.secondary)
                .lineLimit(1...5)
                .disabled(disabled)
            }
            .padding(8)
            .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }
}