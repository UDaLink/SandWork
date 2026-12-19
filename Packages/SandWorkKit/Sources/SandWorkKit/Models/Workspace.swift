import Foundation

public struct Workspace: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var createdAt: Date
    public var updatedAt: Date
    public var files: [WorkspaceFile]

    public init(id: UUID = UUID(), name: String, createdAt: Date = Date(), updatedAt: Date = Date(), files: [WorkspaceFile] = []) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.files = files
    }

    public func file(id: UUID) -> WorkspaceFile? {
        files.first { $0.id == id }
    }

    public func file(named name: String) -> WorkspaceFile? {
        files.first { $0.displayName == name }
    }
}

public struct WorkspaceFile: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    /// File name inside the workspace `files/` directory. Unique within a workspace.
    public var displayName: String
    /// Absolute path of the referenced source file. `nil` for files created inside the workspace.
    public var originalPath: String?
    public var kind: DocumentKind
    public var addedAt: Date
    public var versions: [FileVersion]
    public var currentVersionID: UUID
    public var pushHistory: [PushRecord]

    public init(id: UUID = UUID(),
                displayName: String,
                originalPath: String?,
                kind: DocumentKind,
                addedAt: Date = Date(),
                versions: [FileVersion] = [],
                currentVersionID: UUID,
                pushHistory: [PushRecord] = []) {
        self.id = id
        self.displayName = displayName
        self.originalPath = originalPath
        self.kind = kind
        self.addedAt = addedAt
        self.versions = versions
        self.currentVersionID = currentVersionID
        self.pushHistory = pushHistory
    }

    public var currentVersion: FileVersion? {
        versions.first { $0.id == currentVersionID } ?? versions.last
    }

    public var isCreatedInWorkspace: Bool { originalPath == nil }
}

public struct FileVersion: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    /// Human-friendly sequential number, displayed as "v1", "v2", ...
    public var number: Int
    public var objectHash: String
    public var byteSize: Int64
    public var createdAt: Date
    public var reason: VersionReason
    public var actor: VersionActor
    public var summary: String?

    public init(id: UUID = UUID(),
                number: Int,
                objectHash: String,
                byteSize: Int64,
                createdAt: Date = Date(),
                reason: VersionReason,
                actor: VersionActor,
                summary: String? = nil) {
        self.id = id
        self.number = number
        self.objectHash = objectHash
        self.byteSize = byteSize
        self.createdAt = createdAt
        self.reason = reason
        self.actor = actor
        self.summary = summary
    }

    public var label: String { "v\(number)" }
}

public enum VersionReason: String, Codable, Sendable {
    case imported
    case manualSave
    case aiTurn
    case externalSave
    case rollback
    case prePush

    public var displayName: String {
        switch self {
        case .imported: return "引用导入"
        case .manualSave: return "手动保存"
        case .aiTurn: return "AI 修改"
        case .externalSave: return "外部应用保存"
        case .rollback: return "回滚"
        case .prePush: return "推送前快照"
        }
    }
}

public enum VersionActor: String, Codable, Sendable {
    case user
    case ai
    case system

    public var displayName: String {
        switch self {
        case .user: return "我"
        case .ai: return "AI"
        case .system: return "系统"
        }
    }
}

public struct PushRecord: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var date: Date
    public var mode: PushMode
    public var destinationPath: String
    public var backupPath: String?

    public init(id: UUID = UUID(), date: Date = Date(), mode: PushMode, destinationPath: String, backupPath: String? = nil) {
        self.id = id
        self.date = date
        self.mode = mode
        self.destinationPath = destinationPath
        self.backupPath = backupPath
    }
}

public enum PushMode: String, Codable, Sendable, CaseIterable {
    /// Default: write a new file `name_v2.ext` next to the source file.
    case newVersion
    /// Non-default: replace the original file after explicit confirmation and a backup.
    case replaceOriginal

    public var displayName: String {
        switch self {
        case .newVersion: return "新增版本"
        case .replaceOriginal: return "替换原文件"
        }
    }
}

public struct PushPreview: Sendable, Equatable {
    public var originalPath: String?
    public var originalExists: Bool
    public var sourceChanged: Bool
    public var diffSummary: String
    public var newVersionName: String
    public var backupName: String?
}

public struct PushResult: Sendable, Equatable {
    public var mode: PushMode
    public var destinationURL: URL
    public var backupURL: URL?
}

public struct VersionDiff: Sendable, Equatable {
    public var fromLabel: String
    public var toLabel: String
    public var lines: [DiffLine]
    public var summary: String
    public var isBinary: Bool
}

public struct DiffLine: Identifiable, Hashable, Sendable {
    public enum Kind: String, Sendable { case context, added, removed }
    public var id: Int
    public var kind: Kind
    public var text: String
}