import Foundation
import Darwin

/// Enforces that every path SandWork or the AI touches resolves inside the allowed root.
///
/// Resolution follows symlinks (including symlinked ancestors of not-yet-existing files)
/// so a link placed inside a workspace can never be used to escape it.
public enum WorkspacePathGuard {
    public static func canonical(_ root: URL) -> URL {
        root.standardizedFileURL.resolvingSymlinksInPath()
    }

    public static func isInside(_ url: URL, root: URL) -> Bool {
        let rootPath = canonical(root).path
        let path = url.standardizedFileURL.path
        guard path != rootPath else { return false }
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        return path.hasPrefix(prefix)
    }

    /// Resolves `rawPath` (relative to root, or absolute) and verifies containment.
    public static func resolve(_ rawPath: String, inside root: URL) throws -> URL {
        guard !rawPath.isEmpty, !rawPath.contains("\0") else {
            throw SandWorkError.pathOutsideWorkspace(rawPath)
        }
        let rootCanonical = canonical(root)
        let candidate: URL
        if rawPath.hasPrefix("/") {
            candidate = URL(fileURLWithPath: rawPath).standardizedFileURL
        } else {
            candidate = rootCanonical.appendingPathComponent(rawPath).standardizedFileURL
        }
        let resolved = resolvingSymlinksForPossiblyMissing(candidate)
        guard isInside(resolved, root: rootCanonical) else {
            throw SandWorkError.pathOutsideWorkspace(rawPath)
        }
        return resolved
    }

    /// Like `resolve`, but also refuses to write through any symbolic link component.
    public static func resolveForWrite(_ rawPath: String, inside root: URL) throws -> URL {
        let resolved = try resolve(rawPath, inside: root)
        let rootCanonical = canonical(root)
        let candidate = rawPath.hasPrefix("/")
            ? URL(fileURLWithPath: rawPath).standardizedFileURL
            : rootCanonical.appendingPathComponent(rawPath).standardizedFileURL
        let rootPath = rootCanonical.path
        let candidatePath = candidate.path
        guard candidatePath.hasPrefix(rootPath + "/") else {
            throw SandWorkError.pathOutsideWorkspace(rawPath)
        }
        let relative = String(candidatePath.dropFirst(rootPath.count + 1))
        var current = rootCanonical
        for component in relative.split(separator: "/") {
            current.appendPathComponent(String(component))
            var st = stat()
            if lstat(current.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
                throw SandWorkError.symlinkWriteDenied(rawPath)
            }
        }
        return resolved
    }

    public static func relativePath(of url: URL, inside root: URL) -> String? {
        let rootPath = canonical(root).path
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        guard path.hasPrefix(prefix) else { return nil }
        return String(path.dropFirst(prefix.count))
    }

    static func resolvingSymlinksForPossiblyMissing(_ url: URL) -> URL {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            return url.resolvingSymlinksInPath().standardizedFileURL
        }
        var missingComponents: [String] = []
        var current = url
        while !fm.fileExists(atPath: current.path) {
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            missingComponents.insert(current.lastPathComponent, at: 0)
            current = parent
        }
        var resolved = current.resolvingSymlinksInPath()
        for component in missingComponents {
            resolved.appendPathComponent(component)
        }
        return resolved.standardizedFileURL
    }
}