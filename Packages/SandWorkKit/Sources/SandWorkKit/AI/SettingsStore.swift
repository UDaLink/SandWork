import Foundation

public final class SettingsStore: @unchecked Sendable {
    private let fileURL: URL
    private let lock = NSLock()

    public init(paths: AppPaths = AppPaths()) throws {
        try paths.ensureDirectories()
        self.fileURL = paths.settingsFile
    }

    public func load() throws -> AppSettings {
        lock.lock(); defer { lock.unlock() }
        if let settings = try JSONCoding.load(AppSettings.self, from: fileURL) {
            return settings
        }
        let defaults = AppSettings()
        try JSONCoding.save(defaults, to: fileURL)
        return defaults
    }

    public func save(_ settings: AppSettings) throws {
        lock.lock(); defer { lock.unlock() }
        try JSONCoding.save(settings, to: fileURL)
    }
}

public final class ConversationStore: @unchecked Sendable {
    private let paths: AppPaths
    private let lock = NSLock()

    public init(paths: AppPaths = AppPaths()) {
        self.paths = paths
    }

    private func directory(_ workspaceID: UUID) -> URL {
        paths.conversationsDirectory(workspaceID)
    }

    private func fileURL(_ conversationID: UUID, workspaceID: UUID) -> URL {
        directory(workspaceID).appendingPathComponent("\(conversationID.uuidString).json")
    }

    public func list(workspaceID: UUID) throws -> [Conversation] {
        lock.lock(); defer { lock.unlock() }
        let dir = directory(workspaceID)
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        var result: [Conversation] = []
        for file in files where file.pathExtension == "json" {
            if let conversation = try? JSONCoding.load(Conversation.self, from: file) {
                result.append(conversation)
            }
        }
        return result.sorted { $0.updatedAt > $1.updatedAt }
    }

    public func create(workspaceID: UUID, title: String = "新对话", fileIDs: [UUID] = []) throws -> Conversation {
        lock.lock(); defer { lock.unlock() }
        try FileManager.default.createDirectory(at: directory(workspaceID), withIntermediateDirectories: true)
        let conversation = Conversation(workspaceID: workspaceID, title: title, fileIDs: fileIDs)
        try JSONCoding.save(conversation, to: fileURL(conversation.id, workspaceID: workspaceID))
        return conversation
    }

    public func save(_ conversation: Conversation) throws {
        lock.lock(); defer { lock.unlock() }
        try FileManager.default.createDirectory(at: directory(conversation.workspaceID), withIntermediateDirectories: true)
        try JSONCoding.save(conversation, to: fileURL(conversation.id, workspaceID: conversation.workspaceID))
    }

    public func delete(_ conversation: Conversation) throws {
        lock.lock(); defer { lock.unlock() }
        let url = fileURL(conversation.id, workspaceID: conversation.workspaceID)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }
}