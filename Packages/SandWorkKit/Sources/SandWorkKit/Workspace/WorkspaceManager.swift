import Foundation

/// Owns workspaces, working copies, content-addressed objects, versions and pushes.
///
/// Invariants enforced here:
/// - Source files are only ever read (import, push preview) or written by `push` with
///   explicit user intent. Nothing else in the codebase writes to `originalPath`.
/// - Every working-copy write targets a name inside `<workspace>/files/`.
/// - Versions are immutable objects keyed by SHA-256; identical content is stored once.
public final class WorkspaceManager: @unchecked Sendable {
    public let paths: AppPaths
    public let documents: DocumentService
    private let fm = FileManager.default
    private let lock = NSRecursiveLock()

    public init(paths: AppPaths = AppPaths(), documents: DocumentService? = nil) throws {
        self.paths = paths
        try paths.ensureDirectories()
        self.documents = documents ?? DocumentService(cacheDirectory: paths.derivedDirectory)
    }

    // MARK: - Workspace metadata

    public func listWorkspaces() throws -> [Workspace] {
        lock.lock(); defer { lock.unlock() }
        let dirs = (try? fm.contentsOfDirectory(at: paths.workspacesDirectory, includingPropertiesForKeys: nil)) ?? []
        var result: [Workspace] = []
        for dir in dirs where dir.hasDirectoryPath {
            let meta = dir.appendingPathComponent("workspace.json")
            if let workspace = try? JSONCoding.load(Workspace.self, from: meta) {
                result.append(workspace)
            }
        }
        return result.sorted { $0.updatedAt > $1.updatedAt }
    }

    public func workspace(id: UUID) throws -> Workspace {
        lock.lock(); defer { lock.unlock() }
        return try loadWorkspace(id)
    }

    @discardableResult
    public func createWorkspace(name: String) throws -> Workspace {
        lock.lock(); defer { lock.unlock() }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let workspace = Workspace(name: trimmed.isEmpty ? "工作区" : trimmed)
        let dir = paths.workspaceDirectory(workspace.id)
        try fm.createDirectory(at: paths.filesDirectory(workspace.id), withIntermediateDirectories: true)
        try fm.createDirectory(at: paths.conversationsDirectory(workspace.id), withIntermediateDirectories: true)
        try JSONCoding.save(workspace, to: paths.metadataFile(workspace.id))
        _ = dir
        return workspace
    }

    public func renameWorkspace(id: UUID, name: String) throws {
        lock.lock(); defer { lock.unlock() }
        var workspace = try loadWorkspace(id)
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        workspace.name = trimmed
        workspace.updatedAt = Date()
        try saveWorkspace(workspace)
    }

    public func deleteWorkspace(id: UUID) throws {
        lock.lock(); defer { lock.unlock() }
        let dir = paths.workspaceDirectory(id)
        if fm.fileExists(atPath: dir.path) {
            try fm.removeItem(at: dir)
        }
    }

    public func filesRoot(for workspaceID: UUID) -> URL {
        paths.filesDirectory(workspaceID)
    }

    // MARK: - Import (reference files)

    /// Copies referenced files into the workspace. The source files are only read.
    public func importFiles(_ urls: [URL], into workspaceID: UUID) throws -> [WorkspaceFile] {
        lock.lock(); defer { lock.unlock() }
        var workspace = try loadWorkspace(workspaceID)
        let filesDir = paths.filesDirectory(workspaceID)
        try fm.createDirectory(at: filesDir, withIntermediateDirectories: true)

        var imported: [WorkspaceFile] = []
        var failure: Error?

        for rawURL in urls {
            let source = rawURL.standardizedFileURL.resolvingSymlinksInPath()
            do {
                let values = try source.resourceValues(forKeys: [.isRegularFileKey])
                guard values.isRegularFile == true else { continue }
                var existing = Set(workspace.files.map(\.displayName))
                existing.formUnion(FileOperations.existingNames(in: filesDir))
                let displayName = FileOperations.uniqueName(source.lastPathComponent, avoiding: existing)
                let destination = filesDir.appendingPathComponent(displayName)

                try FileOperations.cloneOrCopy(from: source, to: destination)
                do {
                    let kind = DocumentKind.from(fileName: displayName)
                    let hash = try Hashing.sha256Hex(ofFileAt: destination)
                    let size = try fileSize(of: destination)
                    try storeObjectIfNeeded(from: destination, hash: hash)
                    let version = FileVersion(number: 1,
                                              objectHash: hash,
                                              byteSize: size,
                                              reason: .imported,
                                              actor: .system,
                                              summary: "引用自 \(source.path)")
                    let file = WorkspaceFile(displayName: displayName,
                                             originalPath: source.path,
                                             kind: kind,
                                             versions: [version],
                                             currentVersionID: version.id)
                    workspace.files.append(file)
                    workspace.updatedAt = Date()
                    imported.append(file)
                } catch {
                    try? fm.removeItem(at: destination)
                    throw error
                }
            } catch {
                failure = failure ?? error
            }
        }
        try saveWorkspace(workspace)
        if let failure, imported.isEmpty { throw failure }
        return imported
    }

    /// Creates a text file inside the workspace on behalf of the AI. No source file is associated.
    @discardableResult
    public func createWorkspaceFile(workspaceID: UUID, name: String, text: String) throws -> WorkspaceFile {
        let kind = DocumentKind.from(fileName: name)
        guard kind == .markdown || kind == .plainText || kind == .csv else {
            throw SandWorkError.unsupportedOperation("文本写入只能新建 Markdown、纯文本或 CSV 文件")
        }
        return try createWorkspaceFile(workspaceID: workspaceID, name: name, data: Data(text.utf8))
    }

    /// Creates an editable document inside the workspace on behalf of the AI or a conversion.
    @discardableResult
    public func createWorkspaceFile(workspaceID: UUID, name: String, data: Data) throws -> WorkspaceFile {
        lock.lock(); defer { lock.unlock() }
        var workspace = try loadWorkspace(workspaceID)
        let filesDir = paths.filesDirectory(workspaceID)
        try fm.createDirectory(at: filesDir, withIntermediateDirectories: true)
        let kind = DocumentKind.from(fileName: name)
        let creatable: Set<DocumentKind> = [.markdown, .plainText, .csv, .docx, .xlsx, .pptx]
        guard creatable.contains(kind) else {
            throw SandWorkError.unsupportedOperation("不支持在工作区内新建该类型文件：\(name)")
        }
        guard !name.contains("/"), !name.contains("\\"), name != ".", name != "..", !name.isEmpty else {
            throw SandWorkError.pathOutsideWorkspace(name)
        }
        var existing = Set(workspace.files.map(\.displayName))
        existing.formUnion(FileOperations.existingNames(in: filesDir))
        guard !existing.contains(name) else {
            throw SandWorkError.fileAlreadyExists(name)
        }
        let target = try WorkspacePathGuard.resolveForWrite(name, inside: filesDir)
        try FileOperations.atomicWrite(data, to: target)
        let hash = try Hashing.sha256Hex(ofFileAt: target)
        let size = try fileSize(of: target)
        try storeObjectIfNeeded(from: target, hash: hash)
        let version = FileVersion(number: 1,
                                  objectHash: hash,
                                  byteSize: size,
                                  reason: .manualSave,
                                  actor: .ai,
                                  summary: "AI 新建文件")
        let file = WorkspaceFile(displayName: name,
                                 originalPath: nil,
                                 kind: kind,
                                 versions: [version],
                                 currentVersionID: version.id)
        workspace.files.append(file)
        workspace.updatedAt = Date()
        try saveWorkspace(workspace)
        return file
    }

    /// Renames a workspace file and its working copy without touching the referenced source file.
    @discardableResult
    public func renameFile(workspaceID: UUID, fileID: UUID, newName: String) throws -> WorkspaceFile {
        lock.lock(); defer { lock.unlock() }
        var workspace = try loadWorkspace(workspaceID)
        guard let index = workspace.files.firstIndex(where: { $0.id == fileID }) else {
            throw SandWorkError.fileNotFound(fileID.uuidString)
        }
        var file = workspace.files[index]
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("/"), !trimmed.contains("\\"), trimmed != ".", trimmed != ".." else {
            throw SandWorkError.pathOutsideWorkspace(newName)
        }
        if trimmed == file.displayName { return file }
        guard !workspace.files.contains(where: { $0.id != fileID && $0.displayName == trimmed }) else {
            throw SandWorkError.fileAlreadyExists(trimmed)
        }
        let filesDir = paths.filesDirectory(workspaceID)
        let oldURL = filesDir.appendingPathComponent(file.displayName)
        let newURL = filesDir.appendingPathComponent(trimmed)
        if fm.fileExists(atPath: newURL.path) {
            throw SandWorkError.fileAlreadyExists(trimmed)
        }
        if fm.fileExists(atPath: oldURL.path) {
            try fm.moveItem(at: oldURL, to: newURL)
        }
        file.displayName = trimmed
        file.kind = DocumentKind.from(fileName: trimmed)
        workspace.files[index] = file
        workspace.updatedAt = Date()
        try saveWorkspace(workspace)
        return file
    }

    /// Writes bytes into an existing working copy (used by format conversion overwrite).
    public func writeWorkingData(workspaceID: UUID, fileID: UUID, data: Data) throws -> WorkspaceFile {
        lock.lock(); defer { lock.unlock() }
        let workspace = try loadWorkspace(workspaceID)
        guard let file = workspace.file(id: fileID) else {
            throw SandWorkError.fileNotFound(fileID.uuidString)
        }
        let target = try WorkspacePathGuard.resolveForWrite(file.displayName, inside: paths.filesDirectory(workspaceID))
        try FileOperations.atomicWrite(data, to: target)
        return file
    }

    @discardableResult
    public func removeFile(workspaceID: UUID, fileID: UUID) throws -> WorkspaceFile {
        lock.lock(); defer { lock.unlock() }
        var workspace = try loadWorkspace(workspaceID)
        guard let index = workspace.files.firstIndex(where: { $0.id == fileID }) else {
            throw SandWorkError.fileNotFound(fileID.uuidString)
        }
        let file = workspace.files.remove(at: index)
        let working = paths.filesDirectory(workspaceID).appendingPathComponent(file.displayName)
        if fm.fileExists(atPath: working.path) {
            try fm.removeItem(at: working)
        }
        workspace.updatedAt = Date()
        try saveWorkspace(workspace)
        return file
    }

    // MARK: - Working copies

    public func workingCopyURL(workspaceID: UUID, file: WorkspaceFile) -> URL {
        paths.filesDirectory(workspaceID).appendingPathComponent(file.displayName)
    }

    public func workingCopyURL(workspaceID: UUID, fileID: UUID) throws -> URL {
        lock.lock(); defer { lock.unlock() }
        let workspace = try loadWorkspace(workspaceID)
        guard let file = workspace.file(id: fileID) else {
            throw SandWorkError.fileNotFound(fileID.uuidString)
        }
        return workingCopyURL(workspaceID: workspaceID, file: file)
    }

    public func readWorkingText(workspaceID: UUID, fileID: UUID) throws -> String {
        lock.lock(); defer { lock.unlock() }
        let workspace = try loadWorkspace(workspaceID)
        guard let file = workspace.file(id: fileID) else {
            throw SandWorkError.fileNotFound(fileID.uuidString)
        }
        let url = workingCopyURL(workspaceID: workspaceID, file: file)
        guard fm.fileExists(atPath: url.path) else {
            throw SandWorkError.fileNotFound(file.displayName)
        }
        return try documents.extractTextCached(from: url, kind: file.kind)
    }

    // MARK: - Snapshots & versions

    @discardableResult
    public func snapshot(workspaceID: UUID,
                         fileID: UUID,
                         reason: VersionReason,
                         actor: VersionActor = .user,
                         summary: String? = nil,
                         force: Bool = false) throws -> FileVersion? {
        lock.lock(); defer { lock.unlock() }
        var workspace = try loadWorkspace(workspaceID)
        guard let index = workspace.files.firstIndex(where: { $0.id == fileID }) else {
            throw SandWorkError.fileNotFound(fileID.uuidString)
        }
        var file = workspace.files[index]
        let working = workingCopyURL(workspaceID: workspaceID, file: file)
        guard fm.fileExists(atPath: working.path) else {
            throw SandWorkError.fileNotFound(file.displayName)
        }
        let hash = try Hashing.sha256Hex(ofFileAt: working)
        if !force, let current = file.currentVersion, current.objectHash == hash {
            return nil
        }
        let size = try fileSize(of: working)
        try storeObjectIfNeeded(from: working, hash: hash)
        let version = FileVersion(number: file.versions.count + 1,
                                  objectHash: hash,
                                  byteSize: size,
                                  reason: reason,
                                  actor: actor,
                                  summary: summary)
        file.versions.append(version)
        file.currentVersionID = version.id
        workspace.files[index] = file
        workspace.updatedAt = Date()
        try saveWorkspace(workspace)
        return version
    }

    /// Writes manually edited text into the working copy and snapshots it.
    @discardableResult
    public func saveWorkingText(_ text: String,
                                workspaceID: UUID,
                                fileID: UUID,
                                reason: VersionReason = .manualSave,
                                actor: VersionActor = .user,
                                summary: String? = nil) throws -> FileVersion? {
        lock.lock(); defer { lock.unlock() }
        let workspace = try loadWorkspace(workspaceID)
        guard let file = workspace.file(id: fileID) else {
            throw SandWorkError.fileNotFound(fileID.uuidString)
        }
        guard file.kind.isBuiltInEditable else {
            throw SandWorkError.unsupportedOperation("\(file.kind.displayName) 需要在系统默认应用中编辑")
        }
        let working = try WorkspacePathGuard.resolveForWrite(file.displayName, inside: paths.filesDirectory(workspaceID))
        try documents.writePlainText(text, to: working, kind: file.kind)
        return try snapshot(workspaceID: workspaceID,
                            fileID: fileID,
                            reason: reason,
                            actor: actor,
                            summary: summary ?? "手动保存")
    }

    /// Restores a historical version into the working copy, recorded as a new version.
    @discardableResult
    public func rollback(workspaceID: UUID, fileID: UUID, to versionID: UUID) throws -> FileVersion {
        lock.lock(); defer { lock.unlock() }
        let workspace = try loadWorkspace(workspaceID)
        guard let file = workspace.file(id: fileID) else {
            throw SandWorkError.fileNotFound(fileID.uuidString)
        }
        guard let version = file.versions.first(where: { $0.id == versionID }) else {
            throw SandWorkError.fileNotFound("version \(versionID.uuidString)")
        }
        let object = paths.objectURL(hash: version.objectHash)
        guard fm.fileExists(atPath: object.path) else {
            throw SandWorkError.io("版本对象缺失：\(version.objectHash)")
        }
        let working = try WorkspacePathGuard.resolveForWrite(file.displayName, inside: paths.filesDirectory(workspaceID))
        try FileOperations.replaceAtomically(from: object, to: working)
        guard let newVersion = try snapshot(workspaceID: workspaceID,
                                            fileID: fileID,
                                            reason: .rollback,
                                            actor: .user,
                                            summary: "回滚到 \(version.label)",
                                            force: true) else {
            throw SandWorkError.io("回滚后无法创建版本")
        }
        return newVersion
    }

    public func text(for version: FileVersion, kind: DocumentKind) throws -> String? {
        let object = paths.objectURL(hash: version.objectHash)
        guard fm.fileExists(atPath: object.path) else { return nil }
        if kind.isBuiltInEditable {
            let data = try Data(contentsOf: object)
            return String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        }
        guard let handler = documents.handler(for: kind), handler.capabilities.canReadText else { return nil }
        return try documents.extractTextCached(from: object, kind: kind)
    }

    public func diff(workspaceID: UUID, fileID: UUID, fromVersionID: UUID, toVersionID: UUID) throws -> VersionDiff {
        lock.lock(); defer { lock.unlock() }
        let workspace = try loadWorkspace(workspaceID)
        guard let file = workspace.file(id: fileID) else {
            throw SandWorkError.fileNotFound(fileID.uuidString)
        }
        guard let from = file.versions.first(where: { $0.id == fromVersionID }),
              let to = file.versions.first(where: { $0.id == toVersionID }) else {
            throw SandWorkError.fileNotFound("version")
        }
        if from.objectHash == to.objectHash {
            return VersionDiff(fromLabel: from.label, toLabel: to.label, lines: [], summary: "内容相同", isBinary: false)
        }
        let oldText = try? text(for: from, kind: file.kind)
        let newText = try? text(for: to, kind: file.kind)
        if let oldText, let newText {
            let lines = DiffEngine.diffLines(old: oldText, new: newText)
            return VersionDiff(fromLabel: from.label,
                               toLabel: to.label,
                               lines: lines,
                               summary: DiffEngine.summary(of: lines),
                               isBinary: false)
        }
        let summary = "二进制文件已变更（\(from.byteSize) → \(to.byteSize) 字节）"
        return VersionDiff(fromLabel: from.label, toLabel: to.label, lines: [], summary: summary, isBinary: true)
    }

    // MARK: - Push

    public func previewPush(workspaceID: UUID, fileID: UUID) throws -> PushPreview {
        lock.lock(); defer { lock.unlock() }
        let workspace = try loadWorkspace(workspaceID)
        guard let file = workspace.file(id: fileID) else {
            throw SandWorkError.fileNotFound(fileID.uuidString)
        }
        guard let originalPath = file.originalPath else {
            throw SandWorkError.unsupportedOperation("该文件是在工作区内新建的，没有关联源文件，无法推送")
        }
        let originalURL = URL(fileURLWithPath: originalPath)
        let originalExists = fm.fileExists(atPath: originalURL.path)
        let working = workingCopyURL(workspaceID: workspaceID, file: file)
        let dir = originalURL.deletingLastPathComponent()
        let existing = FileOperations.existingNames(in: dir)
        let newName = FileOperations.uniqueVersionName(for: originalURL.lastPathComponent, existing: existing)
        var backupName = FileOperations.backupName(for: originalURL.lastPathComponent)
        if existing.contains(backupName) {
            backupName = backupName.replacingOccurrences(of: ".\(originalURL.pathExtension)", with: "-2.\(originalURL.pathExtension)")
            if originalURL.pathExtension.isEmpty { backupName += "-2" }
        }

        guard originalExists else {
            return PushPreview(originalPath: originalPath,
                               originalExists: false,
                               sourceChanged: true,
                               diffSummary: "源文件已不存在，推送将重新创建它。",
                               newVersionName: newName,
                               backupName: nil)
        }

        let workingHash = try Hashing.sha256Hex(ofFileAt: working)
        let originalHash = try Hashing.sha256Hex(ofFileAt: originalURL)
        if workingHash == originalHash {
            return PushPreview(originalPath: originalPath,
                               originalExists: true,
                               sourceChanged: false,
                               diffSummary: "与源文件内容一致，无需推送。",
                               newVersionName: newName,
                               backupName: backupName)
        }

        var summary: String
        if let workingText = try? documents.extractTextCached(from: working, kind: file.kind),
           let originalText = try? documents.extractTextCached(from: originalURL, kind: DocumentKind.from(fileName: originalURL.lastPathComponent)) {
            let lines = DiffEngine.diffLines(old: originalText, new: workingText)
            summary = DiffEngine.summary(of: lines)
        } else {
            let originalSize = (try? fileSize(of: originalURL)) ?? 0
            let workingSize = (try? fileSize(of: working)) ?? 0
            summary = "二进制内容已变更（\(originalSize) → \(workingSize) 字节）"
        }
        return PushPreview(originalPath: originalPath,
                           originalExists: true,
                           sourceChanged: true,
                           diffSummary: summary,
                           newVersionName: newName,
                           backupName: backupName)
    }

    public func push(workspaceID: UUID,
                     fileID: UUID,
                     mode: PushMode,
                     replaceConfirmed: Bool = false) throws -> PushResult {
        lock.lock(); defer { lock.unlock() }
        if mode == .replaceOriginal && !replaceConfirmed {
            throw SandWorkError.confirmationRequired("替换原文件")
        }
        // Always leave a pre-push snapshot so the pushed state is reproducible.
        _ = try snapshot(workspaceID: workspaceID, fileID: fileID, reason: .prePush, actor: .user, summary: "推送前快照")

        var workspace = try loadWorkspace(workspaceID)
        guard let index = workspace.files.firstIndex(where: { $0.id == fileID }) else {
            throw SandWorkError.fileNotFound(fileID.uuidString)
        }
        var file = workspace.files[index]
        guard let originalPath = file.originalPath else {
            throw SandWorkError.unsupportedOperation("该文件是在工作区内新建的，没有关联源文件，无法推送")
        }
        let originalURL = URL(fileURLWithPath: originalPath)
        let sourceDir = originalURL.deletingLastPathComponent()
        let working = workingCopyURL(workspaceID: workspaceID, file: file)
        guard fm.fileExists(atPath: working.path) else {
            throw SandWorkError.fileNotFound(file.displayName)
        }
        let existing = FileOperations.existingNames(in: sourceDir)

        let destination: URL
        var backupURL: URL?
        switch mode {
        case .newVersion:
            let name = FileOperations.uniqueVersionName(for: originalURL.lastPathComponent, existing: existing)
            destination = sourceDir.appendingPathComponent(name)
            try FileOperations.cloneOrCopy(from: working, to: destination)
        case .replaceOriginal:
            guard fm.fileExists(atPath: sourceDir.path) else {
                throw SandWorkError.sourceNotFound(originalPath)
            }
            if fm.fileExists(atPath: originalURL.path) {
                var backupName = FileOperations.backupName(for: originalURL.lastPathComponent)
                if existing.contains(backupName) {
                    var counter = 2
                    let base = backupName
                    while existing.contains("\(base)-\(counter)") || fm.fileExists(atPath: sourceDir.appendingPathComponent("\(base)-\(counter)").path) {
                        counter += 1
                    }
                    backupName = "\(base)-\(counter)"
                }
                let backup = sourceDir.appendingPathComponent(backupName)
                try FileOperations.cloneOrCopy(from: originalURL, to: backup)
                backupURL = backup
            }
            try FileOperations.replaceAtomically(from: working, to: originalURL)
            destination = originalURL
        }

        file.pushHistory.append(PushRecord(mode: mode,
                                           destinationPath: destination.path,
                                           backupPath: backupURL?.path))
        workspace.files[index] = file
        workspace.updatedAt = Date()
        try saveWorkspace(workspace)
        return PushResult(mode: mode, destinationURL: destination, backupURL: backupURL)
    }

    // MARK: - Internal helpers

    private func loadWorkspace(_ id: UUID) throws -> Workspace {
        let meta = paths.metadataFile(id)
        guard let workspace = try JSONCoding.load(Workspace.self, from: meta) else {
            throw SandWorkError.workspaceNotFound(id)
        }
        return workspace
    }

    private func saveWorkspace(_ workspace: Workspace) throws {
        try JSONCoding.save(workspace, to: paths.metadataFile(workspace.id))
    }

    private func storeObjectIfNeeded(from fileURL: URL, hash: String) throws {
        let object = paths.objectURL(hash: hash)
        if fm.fileExists(atPath: object.path) { return }
        try fm.createDirectory(at: object.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temp = object.deletingLastPathComponent().appendingPathComponent(".tmp-\(UUID().uuidString)")
        do {
            try FileOperations.cloneOrCopy(from: fileURL, to: temp)
            if rename(temp.path, object.path) != 0 {
                if fm.fileExists(atPath: object.path) {
                    try? fm.removeItem(at: temp)
                } else {
                    let code = errno
                    try? fm.removeItem(at: temp)
                    throw SandWorkError.io("保存版本对象失败（errno \(code)）")
                }
            }
        } catch {
            try? fm.removeItem(at: temp)
            throw error
        }
    }

    private func fileSize(of url: URL) throws -> Int64 {
        let values = try url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values.fileSize ?? 0)
    }
}