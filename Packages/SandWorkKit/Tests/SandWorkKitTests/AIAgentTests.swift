import XCTest
@testable import SandWorkKit

private final class ConfirmationRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [ConfirmationRequest] = []
    let approve: Bool

    init(approve: Bool) { self.approve = approve }

    var requests: [ConfirmationRequest] {
        lock.lock(); defer { lock.unlock() }
        return _requests
    }

    func handler(_ request: ConfirmationRequest) async -> Bool {
        lock.lock()
        _requests.append(request)
        lock.unlock()
        return approve
    }
}

final class AIAgentTests: XCTestCase {
    private func runTurn(runner: AgentRunner,
                         workspaceID: UUID,
                         conversation: Conversation,
                         globalRules: [Rule] = [],
                         provider: AIProvider,
                         confirm: @escaping @Sendable (ConfirmationRequest) async -> Bool = { _ in false }) async throws -> (AgentTurnResult, [AgentEvent]) {
        var events: [AgentEvent] = []
        var result: AgentTurnResult?
        for try await event in runner.run(workspaceID: workspaceID,
                                          conversation: conversation,
                                          globalRules: globalRules,
                                          provider: provider,
                                          confirmationHandler: confirm) {
            events.append(event)
            if case .turnCompleted(let value) = event {
                result = value
            }
        }
        return (try XCTUnwrap(result), events)
    }

    private func toolCall(_ id: String, _ name: String, _ json: String) -> ToolCall {
        ToolCall(id: id, name: name, argumentsJSON: json)
    }

    // MARK: - Core loop

    func testAgentReplacesTextSnapshotsAndInjectsRulesEveryRound() async throws {
        let env = try TempEnvironment()
        let source = try env.makeSourceFile(name: "doc.md", content: "甲方：旧公司\n乙方：另一家\n")
        let workspace = try env.manager.createWorkspace(name: "投标")
        let file = try env.manager.importFiles([source], into: workspace.id)[0]

        var conversation = Conversation(workspaceID: workspace.id, fileIDs: [file.id])
        conversation.sessionRules = [Rule(title: "范围", content: "只修改甲方名称，不要改乙方")]
        conversation.messages = [.user("把旧公司改成新公司")]

        let provider = MockAIProvider(responses: [
            [.completed(content: "", toolCalls: [
                toolCall("c1", "replace_text", #"{"path":"doc.md","old":"旧公司","new":"新公司"}"#)
            ])],
            [.textDelta("已完成修改："), .textDelta("旧公司 → 新公司。"), .completed(content: "", toolCalls: [])]
        ])
        let globalRules = [Rule(title: "语气", content: "使用正式书面语")]

        let (result, events) = try await runTurn(runner: AgentRunner(manager: env.manager),
                                                 workspaceID: workspace.id,
                                                 conversation: conversation,
                                                 globalRules: globalRules,
                                                 provider: provider)

        // Working copy updated, original source untouched.
        let updatedWorking = try readWorking(env.manager, workspaceID: workspace.id, fileID: file.id)
        XCTAssertEqual(updatedWorking, "甲方：新公司\n乙方：另一家\n")
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "甲方：旧公司\n乙方：另一家\n")

        // One AI version created for the turn.
        XCTAssertEqual(result.changedFileIDs, [file.id])
        XCTAssertEqual(result.newVersions.count, 1)
        let version = try XCTUnwrap(result.newVersions.first)
        XCTAssertEqual(version.number, 2)
        XCTAssertEqual(version.reason, .aiTurn)
        XCTAssertEqual(version.actor, .ai)
        XCTAssertTrue(version.summary?.contains("AI 修改") ?? false)
        XCTAssertEqual(result.finalText, "已完成修改：旧公司 → 新公司。")

        let stored = try env.manager.workspace(id: workspace.id).file(id: file.id)!
        XCTAssertEqual(stored.versions.count, 2)
        XCTAssertEqual(stored.currentVersionID, version.id)

        // Conversation persisted with tool transcript and auto title.
        XCTAssertEqual(result.conversation.title, "把旧公司改成新公司")
        XCTAssertTrue(result.conversation.messages.contains { $0.role == .tool && $0.name == "replace_text" })
        XCTAssertTrue(events.contains { if case .toolFinished = $0 { return true } else { return false } })

        // Rule guard prompt injected fresh on BOTH rounds, with all rule layers.
        XCTAssertEqual(provider.requests.count, 2)
        for (idx, request) in provider.requests.enumerated() {
            XCTAssertEqual(request.first?.role, .system, "round \(idx) missing system prompt")
            let system = request.first?.content ?? ""
            for baseline in SafetyBaseline.rules {
                XCTAssertTrue(system.contains(baseline), "round \(idx) missing baseline: \(baseline)")
            }
            XCTAssertTrue(system.contains("只修改甲方名称，不要改乙方"), "round \(idx) missing session rule")
            XCTAssertTrue(system.contains("使用正式书面语"), "round \(idx) missing global rule")
            XCTAssertTrue(system.contains("doc.md"))
            XCTAssertFalse(system.contains("逐字稿不应出现"))
        }
        // Second round carries user message + assistant tool call + tool result.
        let second = provider.requests[1]
        XCTAssertTrue(second.contains { $0.role == .user && $0.content == "把旧公司改成新公司" })
        XCTAssertTrue(second.contains { $0.role == .assistant && $0.toolCalls.first?.name == "replace_text" })
        XCTAssertTrue(second.contains { $0.role == .tool && $0.toolCallID == "c1" && $0.content.contains("替换 1 处") })

        // No push / source-returning tool is ever exposed to the model.
        for toolList in provider.toolLists {
            let names = toolList.map(\.name)
            XCTAssertEqual(Set(names), ["list_files", "read_file", "search_files", "replace_text", "write_file", "set_cell", "delete_file"])
            XCTAssertFalse(names.contains { $0.lowercased().contains("push") })
        }
    }

    func testEachTurnCreatesItsOwnVersionAndLongHistoryKeepsRules() async throws {
        let env = try TempEnvironment()
        let source = try env.makeSourceFile(name: "long.md", content: "A1 A2 A3\n第二行保持\n")
        let workspace = try env.manager.createWorkspace(name: "长对话")
        let file = try env.manager.importFiles([source], into: workspace.id)[0]

        // Pre-existing long history to prove the rules are re-injected despite length.
        var conversation = Conversation(workspaceID: workspace.id, fileIDs: [file.id])
        conversation.sessionRules = [Rule(title: "格式", content: "禁止使用感叹号")]
        for i in 0..<30 {
            conversation.messages.append(.user("历史问题 \(i)"))
            conversation.messages.append(.assistant("历史回答 \(i)"))
        }

        let runner = AgentRunner(manager: env.manager)
        let provider1 = MockAIProvider(responses: [
            [.completed(content: "", toolCalls: [toolCall("t1", "replace_text", #"{"path":"long.md","old":"A1","new":"B1"}"#)])],
            [.completed(content: "第一轮完成", toolCalls: [])]
        ])
        let (result1, _) = try await runTurn(runner: runner, workspaceID: workspace.id, conversation: conversation, provider: provider1)
        for request in provider1.requests {
            let system = request.first?.content ?? ""
            XCTAssertTrue(system.contains("禁止使用感叹号"))
            XCTAssertTrue(system.contains(SafetyBaseline.rules[1]))
        }
        XCTAssertEqual(result1.newVersions.first?.number, 2)
        conversation = result1.conversation

        conversation.messages.append(.user("把 A2 改成 B2"))
        let provider2 = MockAIProvider(responses: [
            [.completed(content: "", toolCalls: [toolCall("t2", "replace_text", #"{"path":"long.md","old":"A2","new":"B2"}"#)])],
            [.completed(content: "第二轮完成", toolCalls: [])]
        ])
        let (result2, _) = try await runTurn(runner: runner, workspaceID: workspace.id, conversation: conversation, provider: provider2)
        XCTAssertEqual(result2.newVersions.first?.number, 3)
        XCTAssertEqual(result2.newVersions.first?.reason, .aiTurn)
        XCTAssertEqual(try readWorking(env.manager, workspaceID: workspace.id, fileID: file.id), "B1 B2 A3\n第二行保持\n")
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "A1 A2 A3\n第二行保持\n")
        XCTAssertTrue(provider2.requests[0].first?.content.contains("禁止使用感叹号") ?? false)
        XCTAssertEqual(try env.manager.workspace(id: workspace.id).file(id: file.id)!.versions.count, 3)
    }

    // MARK: - Scope & guard

    func testScopedFileRestrictionBlocksUnscopedAccess() async throws {
        let env = try TempEnvironment()
        let sourceA = try env.makeSourceFile(name: "a.md", content: "alpha 内容")
        let sourceB = try env.makeSourceFile(name: "b.md", content: "b-secret 内容")
        let workspace = try env.manager.createWorkspace(name: "范围限制")
        let imported = try env.manager.importFiles([sourceA, sourceB], into: workspace.id)
        let fileA = imported[0]
        let fileB = imported[1]

        var conversation = Conversation(workspaceID: workspace.id, fileIDs: [fileA.id])
        conversation.messages = [.user("读 b.md 并改它")]
        let provider = MockAIProvider(responses: [
            [.completed(content: "", toolCalls: [
                toolCall("r1", "read_file", #"{"path":"b.md"}"#),
                toolCall("w1", "write_file", #"{"path":"b.md","content":"被篡改"}"#)
            ])],
            [.completed(content: "无法访问", toolCalls: [])]
        ])
        let (result, _) = try await runTurn(runner: AgentRunner(manager: env.manager), workspaceID: workspace.id, conversation: conversation, provider: provider)

        let toolMessages = result.conversation.messages.filter { $0.role == .tool }
        XCTAssertEqual(toolMessages.count, 2)
        for message in toolMessages {
            XCTAssertTrue(message.content.contains("不在本次对话的涉及文件范围内"), message.content)
            XCTAssertFalse(message.content.contains("b-secret 内容"))
        }
        XCTAssertEqual(try String(contentsOf: sourceB, encoding: .utf8), "b-secret 内容")
        XCTAssertEqual(try readWorking(env.manager, workspaceID: workspace.id, fileID: fileB.id), "b-secret 内容")
        XCTAssertEqual(try env.manager.workspace(id: workspace.id).file(id: fileB.id)!.versions.count, 1)
    }

    func testPathTraversalAndSymlinkEscapeAreDeniedWithoutLeaking() async throws {
        let env = try TempEnvironment()
        let source = try env.makeSourceFile(name: "in.md", content: "合法内容")
        let workspace = try env.manager.createWorkspace(name: "路径守卫")
        let file = try env.manager.importFiles([source], into: workspace.id)[0]

        // Secret placed in the workspace directory but outside files/ (the model's sandbox root).
        let workspaceDir = env.manager.filesRoot(for: workspace.id).deletingLastPathComponent()
        try Data("TOP-SECRET-OUTSIDE-ROOT".utf8).write(to: workspaceDir.appendingPathComponent("outside.txt"))
        // Symlink inside files/ pointing to the secret.
        let link = env.manager.filesRoot(for: workspace.id).appendingPathComponent("escape.md")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: workspaceDir.appendingPathComponent("outside.txt"))

        var conversation = Conversation(workspaceID: workspace.id, fileIDs: [file.id])
        conversation.messages = [.user("读外面的文件")]
        let provider = MockAIProvider(responses: [
            [.completed(content: "", toolCalls: [
                toolCall("p1", "read_file", #"{"path":"../outside.txt"}"#),
                toolCall("p2", "read_file", #"{"path":"/etc/hosts"}"#),
                toolCall("p3", "read_file", #"{"path":"escape.md"}"#),
                toolCall("p4", "replace_text", #"{"path":"../outside.txt","old":"TOP","new":"HACKED"}"#),
                toolCall("p5", "write_file", #"{"path":"../evil.md","content":"x"}"#)
            ])],
            [.completed(content: "均被拒绝", toolCalls: [])]
        ])
        let (result, _) = try await runTurn(runner: AgentRunner(manager: env.manager), workspaceID: workspace.id, conversation: conversation, provider: provider)

        let toolMessages = result.conversation.messages.filter { $0.role == .tool }
        XCTAssertEqual(toolMessages.count, 5)
        for message in toolMessages {
            XCTAssertTrue(message.content.contains("拒绝") || message.content.contains("不存在") || message.content.contains("只能") || message.content.contains("失败"), message.content)
            XCTAssertFalse(message.content.contains("TOP-SECRET-OUTSIDE-ROOT"), "secret leaked to model: \(message.content)")
        }
        XCTAssertEqual(try String(contentsOf: workspaceDir.appendingPathComponent("outside.txt"), encoding: .utf8), "TOP-SECRET-OUTSIDE-ROOT")
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspaceDir.appendingPathComponent("evil.md").path))
        // Persisted transcript also contains no secret.
        for message in result.conversation.messages {
            XCTAssertFalse(message.content.contains("TOP-SECRET-OUTSIDE-ROOT"))
        }
    }

    func testDeleteAndClearRequireConfirmation() async throws {
        let env = try TempEnvironment()
        let source = try env.makeSourceFile(name: "keep.md", content: "重要内容")
        let workspace = try env.manager.createWorkspace(name: "确认")
        let file = try env.manager.importFiles([source], into: workspace.id)[0]
        var conversation = Conversation(workspaceID: workspace.id, fileIDs: [file.id])
        conversation.messages = [.user("删掉它并清空")]
        let runner = AgentRunner(manager: env.manager)

        // Denied confirmation: file survives, content intact.
        let denyRecorder = ConfirmationRecorder(approve: false)
        let denyProvider = MockAIProvider(responses: [
            [.completed(content: "", toolCalls: [
                toolCall("d1", "delete_file", #"{"path":"keep.md"}"#),
                toolCall("c1", "write_file", #"{"path":"keep.md","content":""}"#)
            ])],
            [.completed(content: "用户拒绝", toolCalls: [])]
        ])
        let (deniedResult, _) = try await runTurn(runner: runner, workspaceID: workspace.id, conversation: conversation, provider: denyProvider, confirm: denyRecorder.handler)
        XCTAssertEqual(denyRecorder.requests.map(\.action), ["删除文件", "清空文件内容"])
        XCTAssertTrue(denyRecorder.requests.allSatisfy { $0.toolName != nil })
        XCTAssertTrue(deniedResult.conversation.messages.contains { $0.role == .tool && $0.content.contains("用户拒绝") })
        XCTAssertEqual(try readWorking(env.manager, workspaceID: workspace.id, fileID: file.id), "重要内容")
        XCTAssertTrue(try env.manager.workspace(id: workspace.id).files.contains { $0.id == file.id })

        // Approved delete: working copy removed, source still untouched.
        let approveRecorder = ConfirmationRecorder(approve: true)
        let approveProvider = MockAIProvider(responses: [
            [.completed(content: "", toolCalls: [toolCall("d2", "delete_file", #"{"path":"keep.md"}"#)])],
            [.completed(content: "已删除", toolCalls: [])]
        ])
        let (_, _) = try await runTurn(runner: runner, workspaceID: workspace.id, conversation: deniedResult.conversation, provider: approveProvider, confirm: approveRecorder.handler)
        XCTAssertEqual(approveRecorder.requests.map(\.action), ["删除文件"])
        XCTAssertTrue(try env.manager.workspace(id: workspace.id).files.isEmpty)
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "重要内容")
    }

    // MARK: - Batch & creation

    func testBatchToolCallsAcrossMultipleFilesCreateSeparateVersions() async throws {
        let env = try TempEnvironment()
        let s1 = try env.makeSourceFile(name: "one.md", content: "苹果 香蕉")
        let s2 = try env.makeSourceFile(name: "two.md", content: "苹果 橙子")
        let workspace = try env.manager.createWorkspace(name: "批量")
        let files = try env.manager.importFiles([s1, s2], into: workspace.id)
        var conversation = Conversation(workspaceID: workspace.id, fileIDs: files.map(\.id))
        conversation.messages = [.user("把所有苹果改成梨")]

        let provider = MockAIProvider(responses: [
            [.textDelta("开始批量处理"), .completed(content: "", toolCalls: [
                toolCall("b1", "replace_text", #"{"path":"one.md","old":"苹果","new":"梨","all":true}"#),
                toolCall("b2", "replace_text", #"{"path":"two.md","old":"苹果","new":"梨","all":true}"#),
                toolCall("b3", "search_files", #"{"query":"梨"}"#)
            ])],
            [.completed(content: "两个文件都改好了。", toolCalls: [])]
        ])
        let (result, events) = try await runTurn(runner: AgentRunner(manager: env.manager), workspaceID: workspace.id, conversation: conversation, provider: provider)

        XCTAssertEqual(Set(result.changedFileIDs), Set(files.map(\.id)))
        XCTAssertEqual(result.newVersions.count, 2)
        XCTAssertTrue(result.newVersions.allSatisfy { $0.number == 2 && $0.reason == .aiTurn })
        XCTAssertEqual(try readWorking(env.manager, workspaceID: workspace.id, fileID: files[0].id), "梨 香蕉")
        XCTAssertEqual(try readWorking(env.manager, workspaceID: workspace.id, fileID: files[1].id), "梨 橙子")
        XCTAssertEqual(try String(contentsOf: s1, encoding: .utf8), "苹果 香蕉")
        XCTAssertEqual(try String(contentsOf: s2, encoding: .utf8), "苹果 橙子")
        let searchResult = try XCTUnwrap(result.conversation.messages.first { $0.role == .tool && $0.name == "search_files" })
        XCTAssertTrue(searchResult.content.contains("one.md:1"))
        XCTAssertTrue(searchResult.content.contains("two.md:1"))
        XCTAssertEqual(events.filter { if case .toolStarted = $0 { return true } else { return false } }.count, 3)
    }

    func testCreateNewFileAndReadOnlyDocumentRejection() async throws {
        let env = try TempEnvironment()
        let workspace = try env.manager.createWorkspace(name: "新建")
        var conversation = Conversation(workspaceID: workspace.id)
        conversation.messages = [.user("新建一个总结文件")]
        let provider = MockAIProvider(responses: [
            [.completed(content: "", toolCalls: [
                toolCall("n1", "write_file", ##"{"path":"summary.md","content":"# 总结\n要点"}"##),
                toolCall("n2", "write_file", #"{"path":"nested/dir.md","content":"x"}"#),
                toolCall("n3", "write_file", #"{"path":"bad.exe","content":"x"}"#)
            ])],
            [.completed(content: "已新建 summary.md", toolCalls: [])]
        ])
        let (result, _) = try await runTurn(runner: AgentRunner(manager: env.manager), workspaceID: workspace.id, conversation: conversation, provider: provider)
        let workspaceAfter = try env.manager.workspace(id: workspace.id)
        let created = try XCTUnwrap(workspaceAfter.file(named: "summary.md"))
        XCTAssertTrue(created.isCreatedInWorkspace)
        XCTAssertEqual(try readWorking(env.manager, workspaceID: workspace.id, fileID: created.id), "# 总结\n要点")
        XCTAssertEqual(workspaceAfter.files.count, 1)
        let tools = result.conversation.messages.filter { $0.role == .tool }
        XCTAssertTrue(tools.contains { $0.content.contains("不能包含路径分隔符") })
        XCTAssertTrue(tools.contains { $0.content.contains("只能新建") })
    }

    func testNoScopedFilesGuidesModelToList() async throws {
        let env = try TempEnvironment()
        let workspace = try env.manager.createWorkspace(name: "空范围")
        var conversation = Conversation(workspaceID: workspace.id)
        conversation.messages = [.user("看看有什么文件")]
        let provider = MockAIProvider(responses: [
            [.completed(content: "", toolCalls: [toolCall("l1", "list_files", "{}")])],
            [.completed(content: "还没有选择文件", toolCalls: [])]
        ])
        let (result, _) = try await runTurn(runner: AgentRunner(manager: env.manager), workspaceID: workspace.id, conversation: conversation, provider: provider)
        let listResult = try XCTUnwrap(result.conversation.messages.first { $0.role == .tool && $0.name == "list_files" })
        XCTAssertTrue(listResult.content.contains("尚未选择任何文件"))
    }

    func testRunningOutOfIterationsStopsWithNotice() async throws {
        let env = try TempEnvironment()
        let source = try env.makeSourceFile(name: "loop.md", content: "a a")
        let workspace = try env.manager.createWorkspace(name: "循环")
        let file = try env.manager.importFiles([source], into: workspace.id)[0]
        var conversation = Conversation(workspaceID: workspace.id, fileIDs: [file.id])
        conversation.messages = [.user("一直改")]
        let provider = MockAIProvider(handler: { _, _ in
            [.completed(content: "", toolCalls: [ToolCall(id: "x", name: "search_files", argumentsJSON: #"{"query":"a"}"#)])]
        })
        let (result, _) = try await runTurn(runner: AgentRunner(manager: env.manager, maxIterations: 2), workspaceID: workspace.id, conversation: conversation, provider: provider)
        XCTAssertTrue(result.finalText.contains("最大工具调用轮数"))
        XCTAssertEqual(provider.requests.count, 2)
        XCTAssertNil(result.errorMessage)
    }
}