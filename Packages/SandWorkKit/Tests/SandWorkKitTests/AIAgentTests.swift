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
            XCTAssertEqual(Set(names), ["list_files", "read_file", "search_files", "inspect_document", "edit_document", "convert_file", "rename_file", "edit_macro", "run_macro", "replace_text", "write_file", "set_cell", "delete_file"])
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

    func testAllWorkspaceFilesAreAccessibleWithoutScope() async throws {
        let env = try TempEnvironment()
        let sourceA = try env.makeSourceFile(name: "a.md", content: "alpha 内容")
        let sourceB = try env.makeSourceFile(name: "b.md", content: "b-secret 内容")
        let workspace = try env.manager.createWorkspace(name: "全工作区访问")
        let imported = try env.manager.importFiles([sourceA, sourceB], into: workspace.id)
        let fileA = imported[0]
        let fileB = imported[1]

        var conversation = Conversation(workspaceID: workspace.id, fileIDs: [fileA.id])
        conversation.messages = [.user("读 b.md 并改它")]
        let provider = MockAIProvider(responses: [
            [.completed(content: "", toolCalls: [
                toolCall("r1", "read_file", #"{"path":"b.md"}"#),
                toolCall("w1", "write_file", #"{"path":"b.md","content":"被修改"}"#)
            ])],
            [.completed(content: "已处理 b.md", toolCalls: [])]
        ])
        let (result, _) = try await runTurn(runner: AgentRunner(manager: env.manager), workspaceID: workspace.id, conversation: conversation, provider: provider)

        let toolMessages = result.conversation.messages.filter { $0.role == .tool }
        XCTAssertEqual(toolMessages.count, 2)
        XCTAssertTrue(toolMessages[0].content.contains("b-secret 内容"), toolMessages[0].content)
        XCTAssertTrue(toolMessages[1].content.contains("已写入 b.md"), toolMessages[1].content)
        XCTAssertEqual(try String(contentsOf: sourceB, encoding: .utf8), "b-secret 内容")
        XCTAssertEqual(try readWorking(env.manager, workspaceID: workspace.id, fileID: fileB.id), "被修改")
        XCTAssertEqual(try env.manager.workspace(id: workspace.id).file(id: fileB.id)!.versions.count, 2)
        XCTAssertEqual(try readWorking(env.manager, workspaceID: workspace.id, fileID: fileA.id), "alpha 内容")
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

    func testListFilesShowsWholeWorkspaceWhenNoScopeSelected() async throws {
        let env = try TempEnvironment()
        let source = try env.makeSourceFile(name: "note.md", content: "hello")
        let workspace = try env.manager.createWorkspace(name: "未选重点文件")
        _ = try env.manager.importFiles([source], into: workspace.id)
        var conversation = Conversation(workspaceID: workspace.id)
        conversation.messages = [.user("看看有什么文件")]
        let provider = MockAIProvider(responses: [
            [.completed(content: "", toolCalls: [toolCall("l1", "list_files", "{}")])],
            [.completed(content: "有 note.md", toolCalls: [])]
        ])
        let (result, _) = try await runTurn(runner: AgentRunner(manager: env.manager), workspaceID: workspace.id, conversation: conversation, provider: provider)
        let listResult = try XCTUnwrap(result.conversation.messages.first { $0.role == .tool && $0.name == "list_files" })
        XCTAssertTrue(listResult.content.contains("note.md"))
        XCTAssertTrue(listResult.content.contains("全部文件都可读取和编辑"))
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
        XCTAssertEqual(AgentRunner(manager: env.manager).maxIterations, 999)
        let (result, _) = try await runTurn(runner: AgentRunner(manager: env.manager, maxIterations: 2), workspaceID: workspace.id, conversation: conversation, provider: provider)
        XCTAssertTrue(result.finalText.contains("最大工具调用轮数"))
        XCTAssertEqual(provider.requests.count, 2)
        XCTAssertNil(result.errorMessage)
    }

    // MARK: - Full-format workspace editing

    private func makeWorkspaceDOCX(_ env: TempEnvironment) throws -> (URL, Workspace) {
        let md = try env.makeSourceFile(name: "report.md", content: "# 报告\n正文内容\n\n| A | B |\n| --- | --- |\n| 1 | 2 |\n")
        let docx = env.sourceDir.appendingPathComponent("report.docx")
        _ = try DocumentService().convert(source: md, kind: .markdown, toExtension: "docx", outputURL: docx)
        let workspace = try env.manager.createWorkspace(name: "文档编辑")
        return (docx, workspace)
    }

    func testEditDocumentOnDOCXAddsTableWithoutConfirmationAndSnapshots() async throws {
        let env = try TempEnvironment()
        let (docx, workspace) = try makeWorkspaceDOCX(env)
        let originalData = try Data(contentsOf: docx)
        let imported = try env.manager.importFiles([docx], into: workspace.id)
        let file = imported[0]
        var conversation = Conversation(workspaceID: workspace.id) // no focused files selected
        conversation.messages = [.user("在报告末尾加一个表格并填内容")]

        let editJSON = #"{"path":"report.docx","operations":[{"op":"docx_create_table","rows":[["项目","金额"],["A","100"]],"after_paragraph":2},{"op":"docx_set_cell","table":2,"row":2,"column":2,"text":"200"},{"op":"docx_insert_row","table":2,"after_row":2,"values":["B","300"]}]}"#
        let provider = MockAIProvider(responses: [
            [.completed(content: "", toolCalls: [
                toolCall("i1", "inspect_document", #"{"path":"report.docx"}"#),
                toolCall("e1", "edit_document", editJSON)
            ])],
            [.completed(content: "已在报告中新增表格。", toolCalls: [])]
        ])
        let recorder = ConfirmationRecorder(approve: false)
        let (result, _) = try await runTurn(runner: AgentRunner(manager: env.manager), workspaceID: workspace.id, conversation: conversation, provider: provider, confirm: recorder.handler)

        XCTAssertTrue(recorder.requests.isEmpty, "普通 DOCX 编辑不应逐项确认")
        let inspectMsg = try XCTUnwrap(result.conversation.messages.first { $0.role == .tool && $0.name == "inspect_document" })
        XCTAssertTrue(inspectMsg.content.contains("\"format\":\"docx\""), inspectMsg.content)
        let editMsg = try XCTUnwrap(result.conversation.messages.first { $0.role == .tool && $0.name == "edit_document" })
        XCTAssertTrue(editMsg.content.contains("已创建"), editMsg.content)
        XCTAssertTrue(editMsg.content.contains("已设置表格"), editMsg.content)
        XCTAssertEqual(result.changedFileIDs, [file.id])
        XCTAssertEqual(result.newVersions.count, 1)
        let working = env.manager.workingCopyURL(workspaceID: workspace.id, file: file)
        let workspaceJSON = try DocumentService().inspectStructured(from: working, kind: .docx)
        XCTAssertTrue(workspaceJSON.contains("\"table_count\":2"), workspaceJSON)
        XCTAssertTrue(workspaceJSON.contains("200"), workspaceJSON)
        XCTAssertTrue(workspaceJSON.contains("300"), workspaceJSON)
        XCTAssertEqual(try Data(contentsOf: docx), originalData, "引用源文件必须保持只读")
    }

    func testClearDocumentConvertOverwriteAndRunMacroRequireConfirmation() async throws {
        let env = try TempEnvironment()
        let (docx, workspace) = try makeWorkspaceDOCX(env)
        let mdSource = try env.makeSourceFile(name: "existing.md", content: "原始 Markdown 内容")
        let imported = try env.manager.importFiles([docx, mdSource], into: workspace.id)
        let docxFile = imported[0]
        let mdFile = imported[1]
        var conversation = Conversation(workspaceID: workspace.id)
        conversation.messages = [.user("清空文档、覆盖转换并运行宏")]

        let macroJSON = #"{"path":"report.docx","action":"set","name":"DoWork","code":"Sub DoWork()\nActiveDocument.Content.InsertAfter \"x\"\nEnd Sub"}"#
        let runJSON = #"{"path":"report.docx","name":"DoWork"}"#
        let clearJSON = #"{"path":"report.docx","operations":[{"op":"docx_clear_document"}]}"#
        let convertJSON = #"{"path":"report.docx","target_format":"md","output_path":"existing.md","overwrite":true}"#

        let provider = MockAIProvider(responses: [
            [.completed(content: "", toolCalls: [
                toolCall("m1", "edit_macro", macroJSON),
                toolCall("c1", "edit_document", clearJSON),
                toolCall("v1", "convert_file", convertJSON),
                toolCall("r1", "run_macro", runJSON)
            ])],
            [.completed(content: "操作被拒绝。", toolCalls: [])]
        ])
        let deny = ConfirmationRecorder(approve: false)
        let (result, _) = try await runTurn(runner: AgentRunner(manager: env.manager), workspaceID: workspace.id, conversation: conversation, provider: provider, confirm: deny.handler)

        XCTAssertEqual(deny.requests.map(\.action), ["清空整个文档", "清空已有文件（格式转换覆盖）", "运行宏"])
        XCTAssertEqual(deny.requests.map(\.toolName), ["edit_document", "edit_document", "run_macro"])
        let macroRequest = deny.requests[2]
        XCTAssertTrue(macroRequest.detail.contains("report.docx"), macroRequest.detail)
        XCTAssertTrue(macroRequest.detail.contains("DoWork"), macroRequest.detail)
        XCTAssertTrue(macroRequest.detail.contains("不是强沙箱"), macroRequest.detail)
        let deniedMessages = result.conversation.messages.filter { $0.role == .tool && $0.content.contains("用户拒绝") }
        XCTAssertEqual(deniedMessages.count, 3)
        XCTAssertFalse(deniedMessages.contains { $0.name == "edit_macro" && $0.content.contains("用户拒绝") })
        // Denied operations left the documents intact.
        let working = env.manager.workingCopyURL(workspaceID: workspace.id, file: docxFile)
        let json = try DocumentService().inspectStructured(from: working, kind: .docx)
        XCTAssertTrue(json.contains("\"table_count\":1"))
        let mdWorking = env.manager.workingCopyURL(workspaceID: workspace.id, file: mdFile)
        XCTAssertEqual(try String(contentsOf: mdWorking, encoding: .utf8), "原始 Markdown 内容")

        // Approved clear: local guard allows after confirmation.
        let approve = ConfirmationRecorder(approve: true)
        var clearConversation = Conversation(workspaceID: workspace.id)
        clearConversation.messages = [.user("确认清空")]
        let clearProvider = MockAIProvider(responses: [
            [.completed(content: "", toolCalls: [toolCall("c2", "edit_document", clearJSON)])],
            [.completed(content: "已清空。", toolCalls: [])]
        ])
        _ = try await runTurn(runner: AgentRunner(manager: env.manager), workspaceID: workspace.id, conversation: clearConversation, provider: clearProvider, confirm: approve.handler)
        XCTAssertEqual(approve.requests.map(\.action), ["清空整个文档"])
        let cleared = try DocumentService().inspectStructured(from: working, kind: .docx)
        XCTAssertTrue(cleared.contains("\"table_count\":0"), cleared)
    }

    func testConvertNewFileAndRenameNeedNoConfirmation() async throws {
        let env = try TempEnvironment()
        let (docx, workspace) = try makeWorkspaceDOCX(env)
        let _ = try env.manager.importFiles([docx], into: workspace.id)
        var conversation = Conversation(workspaceID: workspace.id)
        conversation.messages = [.user("导出一份 Markdown 并改名")]

        let provider = MockAIProvider(responses: [
            [.completed(content: "", toolCalls: [
                toolCall("v1", "convert_file", #"{"path":"report.docx","target_format":"md"}"#),
                toolCall("n1", "rename_file", #"{"path":"report.md","new_name":"notes.md"}"#)
            ])],
            [.completed(content: "已生成 notes.md。", toolCalls: [])]
        ])
        let recorder = ConfirmationRecorder(approve: true)
        let (result, _) = try await runTurn(runner: AgentRunner(manager: env.manager), workspaceID: workspace.id, conversation: conversation, provider: provider, confirm: recorder.handler)

        XCTAssertTrue(recorder.requests.isEmpty)
        let workspaceAfter = try env.manager.workspace(id: workspace.id)
        XCTAssertNotNil(workspaceAfter.file(named: "notes.md"))
        XCTAssertNil(workspaceAfter.file(named: "report.md"))
        let notes = try XCTUnwrap(workspaceAfter.file(named: "notes.md"))
        XCTAssertTrue(notes.isCreatedInWorkspace)
        let content = try readWorking(env.manager, workspaceID: workspace.id, fileID: notes.id)
        XCTAssertTrue(content.contains("报告") || content.contains("正文内容"), content)
        let convertMessage = try XCTUnwrap(result.conversation.messages.first { $0.role == .tool && $0.name == "convert_file" })
        XCTAssertTrue(convertMessage.content.contains("report.md"), convertMessage.content)
        let renameMessage = try XCTUnwrap(result.conversation.messages.first { $0.role == .tool && $0.name == "rename_file" })
        XCTAssertTrue(renameMessage.content.contains("notes.md"), renameMessage.content)
    }
}
