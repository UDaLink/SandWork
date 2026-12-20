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

/// How the middle content pane presents files that are edited in the system default app.
/// User-facing name: 内容区模式 (预览 / 应用窗口 / 并排 / 虚拟界面).
public enum EditorMode: String, Codable, CaseIterable, Hashable, Sendable {
    /// Built-in Quick Look preview with a one-click “用默认应用打开”.
    case preview
    /// Show the default app window as an interactive virtual window in 应用窗口区.
    /// The raw value stays "dock" for settings files written before the rename.
    case appWindow = "dock"
    /// Tile SandWork and the default app window left and right.
    case sideBySide
    /// Live desktop mirror inside the content pane while AI takes over the computer.
    case virtual

    public var displayName: String {
        switch self {
        case .preview: return "预览"
        case .appWindow: return "应用窗口"
        case .sideBySide: return "并排"
        case .virtual: return "虚拟界面"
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
    /// Optional override for whether this provider/model accepts image input.
    /// `nil` means infer from the model name; old settings files decode as `nil`.
    public var supportsVision: Bool?
    public var createdAt: Date

    public init(id: UUID = UUID(),
                name: String,
                kind: AIProviderKind,
                baseURL: String,
                model: String,
                secretID: String? = nil,
                supportsVision: Bool? = nil,
                createdAt: Date = Date()) {
        self.id = id
        self.name = name
        self.kind = kind
        self.baseURL = baseURL
        self.model = model
        self.secretID = secretID ?? "provider-\(id.uuidString)"
        self.supportsVision = supportsVision
        self.createdAt = createdAt
    }

    /// Whether screenshots can be sent to this provider/model.
    public var effectiveSupportsVision: Bool {
        if let supportsVision { return supportsVision }
        return AIProviderConfig.inferVisionSupport(fromModel: model)
    }

    public static func inferVisionSupport(fromModel model: String) -> Bool {
        let m = model.lowercased()
        let markers = [
            "gpt-4o", "gpt-4.1", "gpt-4.5", "gpt-5", "o1", "o3", "o4",
            "claude", "gemini", "vision", "grok-4", "grok-2-vision",
            "qwen-vl", "qwen2-vl", "qwen2.5-vl", "qwen3-vl", "-vl", "vl-",
            "llava", "pixtral", "internvl", "glm-4v", "glm-4.1v", "step-1v"
        ]
        return markers.contains { m.contains($0) }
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
    public static let defaultMaxToolIterations = 999
    public static let maxToolIterationsRange = 1...9999

    public var providers: [AIProviderConfig]
    public var activeProviderID: UUID?
    public var voice: VoiceSettings
    public var lastWorkspaceID: UUID?
    public var editorMode: EditorMode
    /// 最大工具调用轮数：single reply's max tool-call rounds before the turn stops.
    public var maxToolIterations: Int

    public init(providers: [AIProviderConfig] = AIProviderConfig.defaultSuggestions,
                activeProviderID: UUID? = nil,
                voice: VoiceSettings = VoiceSettings(),
                lastWorkspaceID: UUID? = nil,
                editorMode: EditorMode = .preview,
                maxToolIterations: Int = AppSettings.defaultMaxToolIterations) {
        self.providers = providers
        self.activeProviderID = activeProviderID ?? providers.first?.id
        self.voice = voice
        self.lastWorkspaceID = lastWorkspaceID
        self.editorMode = editorMode
        self.maxToolIterations = AppSettings.clampedMaxToolIterations(maxToolIterations)
    }

    private enum CodingKeys: String, CodingKey {
        case providers
        case activeProviderID
        case voice
        case lastWorkspaceID
        case editorMode
        case maxToolIterations
    }

    public static func clampedMaxToolIterations(_ value: Int) -> Int {
        min(max(value, maxToolIterationsRange.lowerBound), maxToolIterationsRange.upperBound)
    }

    /// Backward-compatible decoding: missing fields fall back to their defaults.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = AppSettings()
        self.providers = try container.decodeIfPresent([AIProviderConfig].self, forKey: .providers) ?? defaults.providers
        self.activeProviderID = try container.decodeIfPresent(UUID.self, forKey: .activeProviderID)
        self.voice = try container.decodeIfPresent(VoiceSettings.self, forKey: .voice) ?? defaults.voice
        self.lastWorkspaceID = try container.decodeIfPresent(UUID.self, forKey: .lastWorkspaceID)
        self.editorMode = try container.decodeIfPresent(EditorMode.self, forKey: .editorMode) ?? .preview
        let rawIterations = try container.decodeIfPresent(Int.self, forKey: .maxToolIterations) ?? defaults.maxToolIterations
        self.maxToolIterations = AppSettings.clampedMaxToolIterations(rawIterations)
    }

    public var activeProvider: AIProviderConfig? {
        providers.first { $0.id == activeProviderID } ?? providers.first
    }
}
