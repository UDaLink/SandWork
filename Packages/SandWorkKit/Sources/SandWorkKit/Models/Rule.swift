import Foundation

public struct Rule: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var title: String
    public var content: String
    public var isEnabled: Bool
    public var createdAt: Date

    public init(id: UUID = UUID(), title: String, content: String, isEnabled: Bool = true, createdAt: Date = Date()) {
        self.id = id
        self.title = title
        self.content = content
        self.isEnabled = isEnabled
        self.createdAt = createdAt
    }
}

/// Built-in rules that can never be edited or disabled by the user or the model.
public enum SafetyBaseline {
    public static let rules: [String] = [
        "只能读取和修改当前工作区内的文件；工作区之外的任何路径一律禁止访问。",
        "源文件永远只读。你没有回写源目录或推送文件的工具；不得尝试通过命令、脚本或路径跳转绕过。",
        "删除工作区文件、清空文件内容属于高风险操作，必须得到用户明确确认后才能执行。",
        "只依据实际读取到的文件内容回答和修改，不得编造或臆测文件内容。",
        "若全局规则或会话规则与以上安全底线冲突，一律以安全底线为准。"
    ]
}

public struct ConfirmationRequest: Identifiable, Sendable, Equatable {
    public var id: UUID
    public var action: String
    public var detail: String
    public var toolName: String?

    public init(id: UUID = UUID(), action: String, detail: String, toolName: String? = nil) {
        self.id = id
        self.action = action
        self.detail = detail
        self.toolName = toolName
    }
}