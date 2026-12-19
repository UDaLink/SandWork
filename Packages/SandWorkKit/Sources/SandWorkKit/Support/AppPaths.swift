import Foundation

/// Central definition of every on-disk location SandWork uses.
///
/// The default root is `~/Library/Application Support/SandWork`. All mutable
/// state lives there; source files referenced by the user are never stored here
/// except as immutable objects cloned from working copies.
public struct AppPaths: Sendable, Hashable {
    public let root: URL

    public init(root: URL? = nil) {
        if let root {
            self.root = root.standardizedFileURL
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
            self.root = base.appendingPathComponent("SandWork", isDirectory: true).standardizedFileURL
        }
    }

    public var workspacesDirectory: URL { root.appendingPathComponent("workspaces", isDirectory: true) }
    public var objectsDirectory: URL { root.appendingPathComponent("objects", isDirectory: true) }
    public var derivedDirectory: URL { root.appendingPathComponent("derived", isDirectory: true) }
    public var configDirectory: URL { root.appendingPathComponent("config", isDirectory: true) }
    public var globalRulesFile: URL { configDirectory.appendingPathComponent("global-rules.json") }
    public var settingsFile: URL { configDirectory.appendingPathComponent("settings.json") }

    public func workspaceDirectory(_ id: UUID) -> URL {
        workspacesDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    public func metadataFile(_ id: UUID) -> URL {
        workspaceDirectory(id).appendingPathComponent("workspace.json")
    }

    public func filesDirectory(_ id: UUID) -> URL {
        workspaceDirectory(id).appendingPathComponent("files", isDirectory: true)
    }

    public func conversationsDirectory(_ id: UUID) -> URL {
        workspaceDirectory(id).appendingPathComponent("conversations", isDirectory: true)
    }

    public func objectURL(hash: String) -> URL {
        // Two-level fan-out keeps directories small when many versions exist.
        let prefix = String(hash.prefix(2))
        return objectsDirectory.appendingPathComponent(prefix, isDirectory: true).appendingPathComponent(hash)
    }

    /// Creates all directories SandWork needs. Safe to call repeatedly.
    public func ensureDirectories() throws {
        let fm = FileManager.default
        for dir in [root, workspacesDirectory, objectsDirectory, derivedDirectory, configDirectory] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }
}