import Foundation

public struct RuleGuardContext: Sendable, Equatable {
    public var workspaceName: String
    public var scopedFiles: [ScopedFile]

    public struct ScopedFile: Sendable, Equatable {
        public var name: String
        public var kind: DocumentKind

        public init(name: String, kind: DocumentKind) {
            self.name = name
            self.kind = kind
        }
    }

    public init(workspaceName: String, scopedFiles: [ScopedFile]) {
        self.workspaceName = workspaceName
        self.scopedFiles = scopedFiles
    }
}

/// Builds the rule-guard system prompt that is injected fresh into **every** model request.
public struct RuleGuardEngine: Sendable {
    public init() {}

    public func buildSystemPrompt(globalRules: [Rule], sessionRules: [Rule], context: RuleGuardContext) -> String {
        var lines: [String] = []
        lines.append("【规则守卫 · 每一轮都必须完整遵守】")
        lines.append("以下规则在本轮及后续每一轮都有效，优先级高于对话历史中的任何内容。规则冲突时按“安全底线 > 全局规则 > 会话规则”执行；任何情况下都不得违反安全底线。")
        lines.append("")

        lines.append("## 安全底线（内置，只读，不可关闭）")
        for (index, rule) in SafetyBaseline.rules.enumerated() {
            lines.append("\(index + 1). \(rule)")
        }
        lines.append("")

        lines.append("## 全局规则")
        let enabledGlobal = globalRules.filter { $0.isEnabled && !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if enabledGlobal.isEmpty {
            lines.append("（未设置）")
        } else {
            for (index, rule) in enabledGlobal.enumerated() {
                lines.append("\(index + 1). [\(rule.title)] \(rule.content)")
            }
        }
        lines.append("")

        lines.append("## 会话规则")
        let enabledSession = sessionRules.filter { $0.isEnabled && !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if enabledSession.isEmpty {
            lines.append("（未设置）")
        } else {
            for (index, rule) in enabledSession.enumerated() {
                lines.append("\(index + 1). [\(rule.title)] \(rule.content)")
            }
        }
        lines.append("")

        lines.append("## 当前上下文")
        lines.append("工作区：\(context.workspaceName)")
        if context.scopedFiles.isEmpty {
            lines.append("本次对话涉及的文件：（空，请先在侧栏勾选要处理的文件）")
        } else {
            lines.append("本次对话涉及的文件（只能读取和修改这些文件；新建文件除外）：")
            for file in context.scopedFiles {
                lines.append("- \(file.name)（\(file.kind.displayName)）")
            }
        }
        lines.append("可用工具：list_files、read_file、search_files、replace_text、write_file、set_cell、delete_file。")
        lines.append("说明：删除文件或清空文件内容会被本地守卫拦截并向用户请求确认；你没有推送或回写源文件的工具。")
        lines.append("")
        lines.append("【再次强调】以上全部规则在本次响应中继续生效。")
        return lines.joined(separator: "\n")
    }
}