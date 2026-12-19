import Foundation
import Darwin

public enum FileOperations {
    /// Copies a file using APFS copy-on-write when possible (near-instant for large files),
    /// falling back to a regular copy across volumes or filesystems.
    public static func cloneOrCopy(from source: URL, to destination: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: destination.path) {
            throw SandWorkError.fileAlreadyExists(destination.lastPathComponent)
        }
        if clonefile(source.path, destination.path, 0) == 0 {
            return
        }
        do {
            try fm.copyItem(at: source, to: destination)
        } catch {
            throw SandWorkError.io("拷贝失败：\(source.path) → \(destination.path)（\(error.localizedDescription)）")
        }
    }

    /// Atomically replaces `destination` with a clone/copy of `source`.
    /// The temporary file lives in the destination directory so `rename` stays atomic.
    public static func replaceAtomically(from source: URL, to destination: URL) throws {
        let fm = FileManager.default
        let dir = destination.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let temp = dir.appendingPathComponent(".sandwork-tmp-\(UUID().uuidString)")
        do {
            try cloneOrCopy(from: source, to: temp)
            if rename(temp.path, destination.path) != 0 {
                let code = errno
                try? fm.removeItem(at: temp)
                throw SandWorkError.io("替换文件失败（errno \(code)）：\(destination.path)")
            }
        } catch {
            try? fm.removeItem(at: temp)
            throw error
        }
    }

    public static func atomicWrite(_ data: Data, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            throw SandWorkError.io("写入失败：\(url.path)（\(error.localizedDescription)）")
        }
    }

    public static func uniqueName(_ name: String, avoiding existing: Set<String>) -> String {
        if !existing.contains(name) { return name }
        let url = URL(fileURLWithPath: name)
        let ext = url.pathExtension
        let base = url.deletingPathExtension().lastPathComponent
        var index = 2
        while true {
            let candidate = ext.isEmpty ? "\(base) \(index)" : "\(base) \(index).\(ext)"
            if !existing.contains(candidate) { return candidate }
            index += 1
        }
    }

    public static func uniqueVersionName(for originalName: String, existing: Set<String>) -> String {
        let url = URL(fileURLWithPath: originalName)
        let ext = url.pathExtension
        let base = url.deletingPathExtension().lastPathComponent
        var index = 2
        while true {
            let candidate = ext.isEmpty ? "\(base)_v\(index)" : "\(base)_v\(index).\(ext)"
            if !existing.contains(candidate) { return candidate }
            index += 1
        }
    }

    public static func backupName(for originalName: String, date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: date)
        let url = URL(fileURLWithPath: originalName)
        let ext = url.pathExtension
        let base = url.deletingPathExtension().lastPathComponent
        return ext.isEmpty ? "\(base).backup-\(stamp)" : "\(base).backup-\(stamp).\(ext)"
    }

    public static func modificationStamp(of url: URL) -> String {
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let date = values?.contentModificationDate?.timeIntervalSince1970 ?? 0
        let size = values?.fileSize ?? 0
        return "\(Int(date * 1000))-\(size)"
    }

    public static func existingNames(in directory: URL) -> Set<String> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return Set(names)
    }
}