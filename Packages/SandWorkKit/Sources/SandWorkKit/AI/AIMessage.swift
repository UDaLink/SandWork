import Foundation

public enum AIRole: String, Codable, Sendable {
    case system
    case user
    case assistant
    case tool
}

public struct ToolCall: Codable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var argumentsJSON: String

    public init(id: String, name: String, argumentsJSON: String) {
        self.id = id
        self.name = name
        self.argumentsJSON = argumentsJSON
    }
}

/// An image attached to a model-visible message (used by computer-use screenshots).
/// Persisted conversation transcripts strip these; they are only sent during the live tool loop.
public struct ToolImage: Codable, Hashable, Sendable {
    public var mimeType: String
    public var base64: String

    public init(mimeType: String, base64: String) {
        self.mimeType = mimeType
        self.base64 = base64
    }
}

public struct AIMessage: Codable, Hashable, Sendable {
    public var role: AIRole
    public var content: String
    public var toolCalls: [ToolCall]
    public var toolCallID: String?
    public var name: String?
    /// Optional image attachments. Absent in older saved conversations.
    public var images: [ToolImage]?

    public init(role: AIRole,
                content: String,
                toolCalls: [ToolCall] = [],
                toolCallID: String? = nil,
                name: String? = nil,
                images: [ToolImage]? = nil) {
        self.role = role
        self.content = content
        self.toolCalls = toolCalls
        self.toolCallID = toolCallID
        self.name = name
        self.images = images
    }

    public static func system(_ content: String) -> AIMessage {
        AIMessage(role: .system, content: content)
    }

    public static func user(_ content: String) -> AIMessage {
        AIMessage(role: .user, content: content)
    }

    public static func assistant(_ content: String, toolCalls: [ToolCall] = []) -> AIMessage {
        AIMessage(role: .assistant, content: content, toolCalls: toolCalls)
    }

    public static func tool(_ content: String, toolCallID: String, name: String, images: [ToolImage]? = nil) -> AIMessage {
        AIMessage(role: .tool, content: content, toolCallID: toolCallID, name: name, images: images)
    }
}

public struct ToolSpec: Hashable, Sendable {
    public var name: String
    public var description: String
    public var parametersJSON: String

    public init(name: String, description: String, parametersJSON: String) {
        self.name = name
        self.description = description
        self.parametersJSON = parametersJSON
    }

    public func parametersObject() -> [String: Any] {
        guard let data = parametersJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ["type": "object", "properties": [String: Any]()]
        }
        return object
    }
}

public enum AIStreamEvent: Sendable {
    case textDelta(String)
    case completed(content: String, toolCalls: [ToolCall])
}

public protocol AIProvider: Sendable {
    func stream(messages: [AIMessage], tools: [ToolSpec]) -> AsyncThrowingStream<AIStreamEvent, Error>
}