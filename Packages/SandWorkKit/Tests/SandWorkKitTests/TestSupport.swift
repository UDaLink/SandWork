import Foundation
import XCTest
@testable import SandWorkKit

final class TempEnvironment {
    let root: URL
    let sourceDir: URL
    let paths: AppPaths
    let manager: WorkspaceManager

    init() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("SandWorkTests-\(UUID().uuidString)", isDirectory: true)
        root = base
        sourceDir = base.appendingPathComponent("sources", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        paths = AppPaths(root: base.appendingPathComponent("appdata", isDirectory: true))
        manager = try WorkspaceManager(paths: paths)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    @discardableResult
    func makeSourceFile(name: String, content: String) throws -> URL {
        let url = sourceDir.appendingPathComponent(name)
        try Data(content.utf8).write(to: url)
        return url
    }

    @discardableResult
    func makeSourceData(name: String, data: Data) throws -> URL {
        let url = sourceDir.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }
}

func writeWorking(_ text: String, manager: WorkspaceManager, workspaceID: UUID, fileID: UUID) throws {
    let workspace = try manager.workspace(id: workspaceID)
    guard let file = workspace.file(id: fileID) else {
        throw SandWorkError.fileNotFound(fileID.uuidString)
    }
    let url = manager.workingCopyURL(workspaceID: workspaceID, file: file)
    try Data(text.utf8).write(to: url)
}

func readWorking(_ manager: WorkspaceManager, workspaceID: UUID, fileID: UUID) throws -> String {
    let workspace = try manager.workspace(id: workspaceID)
    guard let file = workspace.file(id: fileID) else {
        throw SandWorkError.fileNotFound(fileID.uuidString)
    }
    let url = manager.workingCopyURL(workspaceID: workspaceID, file: file)
    return String(decoding: try Data(contentsOf: url), as: UTF8.self)
}