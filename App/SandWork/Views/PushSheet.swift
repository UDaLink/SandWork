import SwiftUI
import SandWorkKit

struct PushSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var mode: PushMode = .newVersion
    @State private var replaceConfirmed = false
    @State private var isPushing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.up.doc.fill")
                    .foregroundStyle(Color.accentColor)
                Text("推送到源文件位置")
                    .font(.title3.weight(.semibold))
                Spacer()
            }

            if let preview = model.pushPreview {
                VStack(alignment: .leading, spacing: 8) {
                    infoRow(label: "源文件", value: preview.originalPath ?? "—", monospaced: true)
                    infoRow(label: "内容变化", value: preview.diffSummary, monospaced: false)
                    if !preview.originalExists {
                        Label("源文件已不存在，推送时会重新创建它。", systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                Picker("推送方式", selection: $mode) {
                    ForEach(PushMode.allCases, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                .disabled(isPushing)

                if mode == .newVersion {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("默认方式：在源文件所在目录创建新文件，原文件保持不变。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(preview.newVersionName)
                            .font(.callout.monospaced().weight(.medium))
                            .textSelection(.enabled)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.accentColor.opacity(0.07), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                } else {
                    VStack(alignment: .leading, spacing: 7) {
                        Text("将替换原文件。替换前会自动在源目录创建备份：")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if let backup = preview.backupName {
                            Text(backup)
                                .font(.callout.monospaced())
                                .textSelection(.enabled)
                        }
                        Toggle("我确认替换原文件（已了解会自动创建备份）", isOn: $replaceConfirmed)
                            .font(.callout)
                            .disabled(isPushing)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }

                if !preview.sourceChanged {
                    Label("当前工作区内容与源文件一致，无需推送。", systemImage: "checkmark.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                ProgressView("正在检查源文件…")
                    .frame(maxWidth: .infinity, minHeight: 140)
            }

            Divider()

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(isPushing)
                Button {
                    push()
                } label: {
                    if isPushing {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("推送")
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canPush)
            }
        }
        .padding(22)
        .frame(width: 540)
    }

    private func infoRow(label: String, value: String, monospaced: Bool) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 56, alignment: .leading)
            Text(value)
                .font(monospaced ? .caption.monospaced() : .caption)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    private var canPush: Bool {
        guard let preview = model.pushPreview, preview.sourceChanged, !isPushing else { return false }
        if mode == .replaceOriginal {
            return replaceConfirmed
        }
        return true
    }

    private func push() {
        isPushing = true
        Task {
            let ok = await model.performPush(mode: mode, replaceConfirmed: replaceConfirmed)
            isPushing = false
            if ok { dismiss() }
        }
    }
}