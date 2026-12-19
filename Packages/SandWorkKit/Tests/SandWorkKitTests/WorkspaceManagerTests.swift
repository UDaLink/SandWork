import XCTest
@testable import SandWorkKit

final class WorkspaceManagerTests: XCTestCase {
    func testImportCopiesAndLeavesSourceUntouched() throws {
        let env = try TempEnvironment()
        let source = try env.makeSourceFile(name: "report.md", content: "# 原始内容\n不可修改\n")
        let sourceData = try Data(contentsOf: source)

        let workspace = try env.manager.createWorkspace(name: "测试工作区")
        let imported = try env.manager.importFiles([source], into: workspace.id)
        XCTAssertEqual(imported.count, 1)
        let file = imported[0]
        XCTAssertEqual(file.displayName, "report.md")
        XCTAssertEqual(file.kind, .markdown)
        XCTAssertEqual(file.originalPath, source.resolvingSymlinksInPath().path)
        XCTAssertEqual(file.versions.count, 1)
        XCTAssertEqual(file.versions[0].reason, .imported)

        let working = env.manager.workingCopyURL(workspaceID: workspace.id, file: file)
        XCTAssertEqual(try Data(contentsOf: working), sourceData)
        XCTAssertEqual(try Data(contentsOf: source), sourceData)
        XCTAssertTrue(FileManager.default.fileExists(atPath: env.paths.objectURL(hash: file.versions[0].objectHash).path))

        // Second reference of the same name must not overwrite the first working copy.
        let second = try env.manager.importFiles([source], into: workspace.id)
        XCTAssertEqual(second.count, 1)
        XCTAssertEqual(second[0].displayName, "report 2.md")
    }

    func testSnapshotDedupeAndRollback() throws {
        let env = try TempEnvironment()
        let source = try env.makeSourceFile(name: "notes.txt", content: "第一版")
        let workspace = try env.manager.createWorkspace(name: "版本测试")
        let file = try env.manager.importFiles([source], into: workspace.id)[0]

        // Nothing changed -> no new version.
        XCTAssertNil(try env.manager.snapshot(workspaceID: workspace.id, fileID: file.id, reason: .manualSave))

        try writeWorking("第二版", manager: env.manager, workspaceID: workspace.id, fileID: file.id)
        let v2 = try XCTUnwrap(try env.manager.snapshot(workspaceID: workspace.id, fileID: file.id, reason: .manualSave, summary: "手动保存"))
        XCTAssertEqual(v2.number, 2)
        XCTAssertNotEqual(v2.objectHash, file.versions[0].objectHash)
        XCTAssertNil(try env.manager.snapshot(workspaceID: workspace.id, fileID: file.id, reason: .manualSave))

        let v3 = try env.manager.rollback(workspaceID: workspace.id, fileID: file.id, to: file.versions[0].id)
        XCTAssertEqual(v3.reason, .rollback)
        XCTAssertEqual(v3.number, 3)
        XCTAssertEqual(v3.objectHash, file.versions[0].objectHash)
        XCTAssertEqual(try readWorking(env.manager, workspaceID: workspace.id, fileID: file.id), "第一版")

        let updated = try env.manager.workspace(id: workspace.id).file(id: file.id)!
        XCTAssertEqual(updated.versions.count, 3)
        XCTAssertEqual(updated.currentVersionID, v3.id)

        let diff = try env.manager.diff(workspaceID: workspace.id, fileID: file.id, fromVersionID: file.versions[0].id, toVersionID: v2.id)
        XCTAssertFalse(diff.isBinary)
        XCTAssertTrue(diff.lines.contains { $0.kind == .removed && $0.text == "第一版" })
        XCTAssertTrue(diff.lines.contains { $0.kind == .added && $0.text == "第二版" })
    }

    func testPushDefaultCreatesNewVersionAndLeavesOriginalUntouched() throws {
        let env = try TempEnvironment()
        let source = try env.makeSourceFile(name: "plan.md", content: "原始计划")
        let workspace = try env.manager.createWorkspace(name: "推送测试")
        let file = try env.manager.importFiles([source], into: workspace.id)[0]
        try writeWorking("修订后的计划", manager: env.manager, workspaceID: workspace.id, fileID: file.id)

        let preview = try env.manager.previewPush(workspaceID: workspace.id, fileID: file.id)
        XCTAssertTrue(preview.sourceChanged)
        XCTAssertTrue(preview.originalExists)
        XCTAssertEqual(preview.newVersionName, "plan_v2.md")

        let result = try env.manager.push(workspaceID: workspace.id, fileID: file.id, mode: .newVersion)
        XCTAssertEqual(result.mode, .newVersion)
        XCTAssertNil(result.backupURL)
        let destination = env.sourceDir.appendingPathComponent("plan_v2.md")
        XCTAssertEqual(result.destinationURL.resolvingSymlinksInPath().path, destination.resolvingSymlinksInPath().path)
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "修订后的计划")
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "原始计划")

        // Second push increments to v3.
        try writeWorking("第三版计划", manager: env.manager, workspaceID: workspace.id, fileID: file.id)
        let second = try env.manager.push(workspaceID: workspace.id, fileID: file.id, mode: .newVersion)
        XCTAssertEqual(second.destinationURL.lastPathComponent, "plan_v3.md")
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "原始计划")

        let updated = try env.manager.workspace(id: workspace.id).file(id: file.id)!
        XCTAssertEqual(updated.pushHistory.count, 2)
        XCTAssertTrue(updated.versions.contains { $0.reason == .prePush })
    }

    func testPushReplaceRequiresConfirmationAndCreatesBackup() throws {
        let env = try TempEnvironment()
        let source = try env.makeSourceFile(name: "bid.txt", content: "原始投标文件内容")
        let workspace = try env.manager.createWorkspace(name: "替换测试")
        let file = try env.manager.importFiles([source], into: workspace.id)[0]
        try writeWorking("修改后的投标文件", manager: env.manager, workspaceID: workspace.id, fileID: file.id)

        XCTAssertThrowsError(try env.manager.push(workspaceID: workspace.id, fileID: file.id, mode: .replaceOriginal, replaceConfirmed: false)) { error in
            XCTAssertEqual(error as? SandWorkError, .confirmationRequired("替换原文件"))
        }
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "原始投标文件内容")

        let result = try env.manager.push(workspaceID: workspace.id, fileID: file.id, mode: .replaceOriginal, replaceConfirmed: true)
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "修改后的投标文件")
        let backup = try XCTUnwrap(result.backupURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.path))
        XCTAssertEqual(try String(contentsOf: backup, encoding: .utf8), "原始投标文件内容")
        XCTAssertTrue(backup.lastPathComponent.hasPrefix("bid.backup-"))
    }

    func testPushReplaceWhenOriginalDeletedRecreatesWithoutBackup() throws {
        let env = try TempEnvironment()
        let source = try env.makeSourceFile(name: "gone.md", content: "原有内容")
        let workspace = try env.manager.createWorkspace(name: "源文件丢失")
        let file = try env.manager.importFiles([source], into: workspace.id)[0]
        try FileManager.default.removeItem(at: source)
        try writeWorking("新内容", manager: env.manager, workspaceID: workspace.id, fileID: file.id)

        let preview = try env.manager.previewPush(workspaceID: workspace.id, fileID: file.id)
        XCTAssertFalse(preview.originalExists)
        let result = try env.manager.push(workspaceID: workspace.id, fileID: file.id, mode: .replaceOriginal, replaceConfirmed: true)
        XCTAssertNil(result.backupURL)
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "新内容")
    }

    func testGeneratedFileCannotBePushedButIsVersioned() throws {
        let env = try TempEnvironment()
        let workspace = try env.manager.createWorkspace(name: "生成文件")
        let file = try env.manager.createWorkspaceFile(workspaceID: workspace.id, name: "summary.md", text: "摘要")
        XCTAssertTrue(file.isCreatedInWorkspace)
        XCTAssertNil(file.originalPath)
        XCTAssertEqual(file.versions.count, 1)
        XCTAssertThrowsError(try env.manager.previewPush(workspaceID: workspace.id, fileID: file.id))
        XCTAssertThrowsError(try env.manager.push(workspaceID: workspace.id, fileID: file.id, mode: .newVersion))
    }

    func testRemoveFileDeletesWorkingCopyOnly() throws {
        let env = try TempEnvironment()
        let source = try env.makeSourceFile(name: "remove.txt", content: "保留源文件")
        let workspace = try env.manager.createWorkspace(name: "移除")
        let file = try env.manager.importFiles([source], into: workspace.id)[0]
        let working = env.manager.workingCopyURL(workspaceID: workspace.id, file: file)
        _ = try env.manager.removeFile(workspaceID: workspace.id, fileID: file.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: working.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        XCTAssertTrue(try env.manager.workspace(id: workspace.id).files.isEmpty)
    }

    func testWorkspaceCRUDAndPersistence() throws {
        let env = try TempEnvironment()
        let workspace = try env.manager.createWorkspace(name: "持久化")
        try env.manager.renameWorkspace(id: workspace.id, name: "重命名后")
        XCTAssertEqual(try env.manager.workspace(id: workspace.id).name, "重命名后")
        XCTAssertTrue(try env.manager.listWorkspaces().contains { $0.id == workspace.id })

        let reopened = try WorkspaceManager(paths: env.paths)
        XCTAssertEqual(try reopened.workspace(id: workspace.id).name, "重命名后")

        try env.manager.deleteWorkspace(id: workspace.id)
        XCTAssertThrowsError(try env.manager.workspace(id: workspace.id))
    }
}