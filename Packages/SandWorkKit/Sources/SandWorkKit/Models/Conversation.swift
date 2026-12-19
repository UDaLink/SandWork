import Foundation

public struct Conversation: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var workspaceID: UUID
    public var title: String
    public var createdAt: Date
    public var updatedAt: Date
    /// Files selected for this conversation ("file scope").
    public var fileIDs: [UUID]
    /// Per-conversation rules.
    public var sessionRules: [Rule]
    /// Full model-visible history, excluding the rule-guard system message
    /// (which is rebuilt fresh on every request).
    public var messages: [AIMessage]

    public init(id: UUID = UUID(),
                workspaceID: UUID,
                title: String = "新对话",
                createdAt: Date = Date(),
                updatedAt: Date = Date(),
                fileIDs: [UUID] = [],
                sessionRules: [Rule] = [],
                messages: [AIMessage] = []) {
        self.id = id
        self.workspaceID = workspaceID
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.fileIDs = fileIDs
        self.sessionRules = sessionRules
        self.messages = messages
    }
}