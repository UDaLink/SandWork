import XCTest
@testable import SandWorkKit

final class RuleGuardTests: XCTestCase {
    private let engine = RuleGuardEngine()

    func testPromptOrderingAndEveryRuleIncluded() {
        let global = [
            Rule(title: "全局一", content: "所有日期用 YYYY年MM月DD日"),
            Rule(title: "已关闭", content: "这条不应出现", isEnabled: false)
        ]
        let session = [
            Rule(title: "会话一", content: "只处理第二段")
        ]
        let context = RuleGuardContext(workspaceName: "投标", scopedFiles: [.init(name: "a.docx", kind: .docx)])

        let prompt = engine.buildSystemPrompt(globalRules: global, sessionRules: session, context: context)

        XCTAssertTrue(prompt.contains("安全底线"))
        for rule in SafetyBaseline.rules {
            XCTAssertTrue(prompt.contains(rule), "missing baseline rule: \(rule)")
        }
        XCTAssertTrue(prompt.contains("所有日期用 YYYY年MM月DD日"))
        XCTAssertTrue(prompt.contains("只处理第二段"))
        XCTAssertFalse(prompt.contains("这条不应出现"))
        XCTAssertTrue(prompt.contains("投标"))
        XCTAssertTrue(prompt.contains("a.docx"))

        // Baseline precedes global rules, which precede session rules.
        let baselineIndex = prompt.range(of: SafetyBaseline.rules[0])!.lowerBound
        let globalIndex = prompt.range(of: "所有日期用 YYYY年MM月DD日")!.lowerBound
        let sessionIndex = prompt.range(of: "只处理第二段")!.lowerBound
        XCTAssertLessThan(baselineIndex, globalIndex)
        XCTAssertLessThan(globalIndex, sessionIndex)

        // Rebuilding produces identical content: injection is stateless and repeats every request.
        let again = engine.buildSystemPrompt(globalRules: global, sessionRules: session, context: context)
        XCTAssertEqual(prompt, again)
    }

    func testEmptyRuleSetsStillContainBaseline() {
        let prompt = engine.buildSystemPrompt(globalRules: [], sessionRules: [], context: RuleGuardContext(workspaceName: "空", scopedFiles: []))
        for rule in SafetyBaseline.rules {
            XCTAssertTrue(prompt.contains(rule))
        }
        XCTAssertTrue(prompt.contains("未设置"))
    }

    func testLocalGuardEnforcement() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SandWorkLocalGuard-\(UUID().uuidString)", isDirectory: true)
        let filesRoot = root.appendingPathComponent("files", isDirectory: true)
        try FileManager.default.createDirectory(at: filesRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let existing = filesRoot.appendingPathComponent("a.txt")
        try Data("hello".utf8).write(to: existing)

        let guardEngine = LocalGuard(filesRoot: filesRoot)

        // Reading and writing inside is allowed.
        XCTAssertEqual(guardEngine.evaluate(.read(path: "a.txt")), .allow)
        XCTAssertEqual(guardEngine.evaluate(.write(path: "a.txt", contentLength: 3)), .allow)
        XCTAssertEqual(guardEngine.evaluate(.create(path: "new.md")), .allow)

        // Outside paths are always denied, even with confirmation.
        if case .deny = guardEngine.evaluate(.read(path: "../outside.txt")) {} else { XCTFail("expected deny") }
        if case .deny = guardEngine.evaluate(.write(path: "/tmp/evil.txt", contentLength: 5)) {} else { XCTFail("expected deny") }
        if case .deny = guardEngine.evaluate(.read(path: "../outside.txt"), confirmed: true) {} else { XCTFail("expected deny") }

        // Clearing an existing file requires confirmation.
        guard case .requireConfirmation(let clearRequest) = guardEngine.evaluate(.write(path: "a.txt", contentLength: 0)) else {
            return XCTFail("expected confirmation for clearing file")
        }
        XCTAssertEqual(clearRequest.action, "清空文件内容")
        XCTAssertEqual(guardEngine.evaluate(.write(path: "a.txt", contentLength: 0), confirmed: true), .allow)

        // Deleting requires confirmation; outside deletion stays denied even if "confirmed".
        guard case .requireConfirmation(let deleteRequest) = guardEngine.evaluate(.delete(path: "a.txt")) else {
            return XCTFail("expected confirmation for delete")
        }
        XCTAssertEqual(deleteRequest.action, "删除文件")
        XCTAssertEqual(guardEngine.evaluate(.delete(path: "a.txt"), confirmed: true), .allow)
        if case .deny = guardEngine.evaluate(.delete(path: "../evil.txt"), confirmed: true) {} else { XCTFail("expected deny") }

        // Push: new version is allowed; replace requires confirmation.
        XCTAssertEqual(guardEngine.evaluate(.push(mode: .newVersion)), .allow)
        guard case .requireConfirmation(let pushRequest) = guardEngine.evaluate(.push(mode: .replaceOriginal)) else {
            return XCTFail("expected confirmation for replace")
        }
        XCTAssertEqual(pushRequest.action, "替换原文件")
        XCTAssertEqual(guardEngine.evaluate(.push(mode: .replaceOriginal), confirmed: true), .allow)
    }
}