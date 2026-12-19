import XCTest
@testable import SandWorkKit

final class WorkspacePathGuardTests: XCTestCase {
    func testResolvesRelativePathsInsideRoot() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SandWorkGuard-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let url = try WorkspacePathGuard.resolve("sub/report.md", inside: root)
        XCTAssertTrue(url.path.hasPrefix(root.resolvingSymlinksInPath().path + "/"))
        XCTAssertTrue(url.lastPathComponent == "report.md")
        XCTAssertThrowsError(try WorkspacePathGuard.resolve("", inside: root))
    }

    func testRejectsTraversalAndOutsideAbsolutePaths() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SandWorkGuard-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        XCTAssertThrowsError(try WorkspacePathGuard.resolve("../outside.txt", inside: root)) { error in
            XCTAssertEqual(error as? SandWorkError, .pathOutsideWorkspace("../outside.txt"))
        }
        XCTAssertThrowsError(try WorkspacePathGuard.resolve("files/../../etc/passwd", inside: root))
        XCTAssertThrowsError(try WorkspacePathGuard.resolve("/etc/passwd", inside: root))
        XCTAssertThrowsError(try WorkspacePathGuard.resolve(root.path, inside: root))
    }

    func testRejectsSymlinkEscape() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("SandWorkGuard-\(UUID().uuidString)", isDirectory: true)
        let root = base.appendingPathComponent("root", isDirectory: true)
        let outside = base.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let secret = outside.appendingPathComponent("secret.txt")
        try Data("top secret".utf8).write(to: secret)

        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)

        // Reading through a symlinked directory that points outside must be blocked.
        XCTAssertThrowsError(try WorkspacePathGuard.resolve("link/secret.txt", inside: root))
        // Writing through it must also be blocked.
        XCTAssertThrowsError(try WorkspacePathGuard.resolveForWrite("link/new.txt", inside: root))
        // A direct symlink file inside the root pointing outside stays outside after resolution.
        let fileLink = root.appendingPathComponent("file-link.txt")
        try FileManager.default.createSymbolicLink(at: fileLink, withDestinationURL: secret)
        XCTAssertThrowsError(try WorkspacePathGuard.resolveForWrite("file-link.txt", inside: root))
        // A symlink pointing to another file INSIDE the root is still refused as a write target.
        let insideTarget = root.appendingPathComponent("note.md")
        try Data("inside".utf8).write(to: insideTarget)
        let insideLink = root.appendingPathComponent("inside-link.md")
        try FileManager.default.createSymbolicLink(at: insideLink, withDestinationURL: insideTarget)
        XCTAssertThrowsError(try WorkspacePathGuard.resolveForWrite("inside-link.md", inside: root)) { error in
            XCTAssertEqual(error as? SandWorkError, .symlinkWriteDenied("inside-link.md"))
        }
        // Normal relative target is allowed.
        XCTAssertNoThrow(try WorkspacePathGuard.resolveForWrite("fresh.md", inside: root))
    }
}