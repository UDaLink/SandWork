import Foundation

public enum AIProviderKind: String, Codable, CaseIterable, Sendable {
    case openAICompatible
    case anthropic

    public var displayName: String {
        switch self {
        case .openAICompatible: return "OpenAI 兼容接口"
        case .anthropic: return "Anthropic"
        }
    }
}

public struct AIProviderConfig: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var kind: AIProviderKind
    public var baseURL: String
    public var model: String
    /// Reference name used to look up the API key in the secret store. Never the key itself.
    public var secretID: String
    public var createdAt: Date

    public init(id: UUID = UUID(),
                name: String,
                kind: AIProviderKind,
                baseURL: String,
                model: String,
                secretID: String? = nil,
                createdAt: Date = Date()) {
        self.id = id
        self.name = name
        self.kind = kind
        self.baseURL = baseURL
        self.model = model
        self.secretID = secretID ?? "provider-\(id.uuidString)"
        self.createdAt = createdAt
    }

    public static var defaultSuggestions: [AIProviderConfig] {
        [
            AIProviderConfig(name: "OpenAI", kind: .openAICompatible, baseURL: "https://api.openai.com/v1", model: "gpt-4.1"),
            AIProviderConfig(name: "Anthropic", kind: .anthropic, baseURL: "https://api.anthropic.com", model: "claude-sonnet-4-5"),
            AIProviderConfig(name: "Ollama（本地）", kind: .openAICompatible, baseURL: "http://localhost:11434/v1", model: "qwen3:8b")
        ]
    }
}

public struct VoiceSettings: Codable, Hashable, Sendable {
    public var readRepliesAloud: Bool
    public var localeIdentifier: String
    public var handsFreeEnabled: Bool

    public init(readRepliesAloud: Bool = false, localeIdentifier: String = "zh-CN", handsFreeEnabled: Bool = false) {
        self.readRepliesAloud = readRepliesAloud
        self.localeIdentifier = localeIdentifier
        self.handsFreeEnabled = handsFreeEnabled
    }
}

public struct AppSettings: Codable, Hashable, Sendable {
    public var providers: [AIProviderConfig]
    public var activeProviderID: UUID?
    public var voice: VoiceSettings
    public var lastWorkspaceID: UUID?

    public init(providers: [AIProviderConfig] = AIProviderConfig.defaultSuggestions,
                activeProviderID: UUID? = nil,
                voice: VoiceSettings = VoiceSettings(),
                lastWorkspaceID: UUID? = nil) {
        self.providers = providers
        self.activeProviderID = activeProviderID ?? providers.first?.id
        self.voice = voice
        self.lastWorkspaceID = lastWorkspaceID
    }

    public var activeProvider: AIProviderConfig? {
        providers.first { $0.id == activeProviderID } ?? providers.first
    }
}