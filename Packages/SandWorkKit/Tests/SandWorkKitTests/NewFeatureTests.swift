import XCTest
@testable import SandWorkKit

final class ContextCompactionTests: XCTestCase {
    private func longText(_ count: Int, _ seed: String = "内容") -> String {
        String(repeating: seed, count: count)
    }

    func testFoldOlderToolResultsOnlyMutatesModelWindow() {
        let messages: [AIMessage] = [
            .user("读文件并修改"),
            .assistant("", toolCalls: [ToolCall(id: "c1", name: "read_file", argumentsJSON: #"{"path":"doc.md"}"#)]),
            .tool(longText(900, "旧内容"), toolCallID: "c1", name: "read_file",
                  images: [ToolImage(mimeType: "image/jpeg", base64: "AAAA")]),
            .assistant("已读取"),
            .user("继续修改"),
            .assistant("", toolCalls: [ToolCall(id: "c2", name: "read_file", argumentsJSON: #"{"path":"doc.md"}"#)]),
            .tool(longText(900, "最新内容"), toolCallID: "c2", name: "read_file")
        ]
        let original = messages
        var window = messages
        let folded = ContextCompactor.foldOlderToolResults(in: &window, keepRecentTokens: 50, minCharacters: 100)
        XCTAssertEqual(folded, 1)
        XCTAssertTrue(window[2].content.contains("已压缩省略"))
        XCTAssertTrue(window[2].content.contains("read_file"))
        XCTAssertNil(window[2].images)
        // Recent tool result stays verbatim.
        XCTAssertEqual(window[6].content, original[6].content)
        // Persisted transcript remains untouched.
        XCTAssertEqual(original[2].content, longText(900, "旧内容"))
        XCTAssertEqual(original[2].images?.count, 1)
        XCTAssertEqual(messages, original)
    }

    func testSafeCutoffNeverSplitsAssistantToolCallsFromResults() {
        let messages: [AIMessage] = [
            .user("u0 " + longText(80, "甲")),
            .assistant("", toolCalls: [
                ToolCall(id: "c1", name: "read_file", argumentsJSON: "{\"path\":\"a.md\"}"),
                ToolCall(id: "c2", name: "read_file", argumentsJSON: "{\"path\":\"b.md\"}")
            ]),
            .tool("r1 " + longText(50, "乙"), toolCallID: "c1", name: "read_file"),
            .tool("r2 " + longText(50, "丙"), toolCallID: "c2", name: "read_file"),
            .assistant("总结"),
            .user("下一步")
        ]
        for budget in [5, 20, 60, 120, 300] {
            let cutoff = ContextCompactor.safeCutoffIndex(in: messages, keepRecentTokens: budget)
            if cutoff > 0, cutoff < messages.count {
                XCTAssertNotEqual(messages[cutoff].role, .tool, "cutoff \(cutoff) split tool pair for budget \(budget)")
            }
            if cutoff > 1, messages[cutoff - 1].role == .assistant, !messages[cutoff - 1].toolCalls.isEmpty {
                // If an assistant with tool calls is included, all of its tool results must follow in the kept suffix.
                let needed = Set(messages[cutoff - 1].toolCalls.map(\.id))
                let suffixIDs = Set(messages[cutoff...].compactMap(\.toolCallID))
                XCTAssertTrue(needed.isSubset(of: suffixIDs), "orphaned tool call at budget \(budget)")
            }
        }
    }

    func testSummaryBuildsRequestAndHandlesFailureSafely() async {
        let older: [AIMessage] = [
            .user("把文档里的旧公司改成新公司"),
            .assistant("", toolCalls: [ToolCall(id: "c1", name: "replace_text", argumentsJSON: #"{"path":"a.md"}"#)]),
            .tool("已替换 1 处（新 sha256:abcdef123456）", toolCallID: "c1", name: "replace_text")
        ]
        let success = MockAIProvider(handler: { messages, tools in
            XCTAssertTrue(tools.isEmpty)
            XCTAssertEqual(messages.first?.role, .system)
            XCTAssertTrue(messages.last?.content.contains("replace_text") ?? false)
            return [.completed(content: "## 用户目标\n修改公司名\n## 文件与改动\na.md 已修改", toolCalls: [])]
        })
        let summary = await ContextCompactor.summarize(olderMessages: older, existingSummary: nil, provider: success, policy: .default)
        XCTAssertEqual(summary?.contains("用户目标"), true)
        XCTAssertEqual(success.requests.count, 1)

        let empty = MockAIProvider(handler: { _, _ in [.completed(content: "   ", toolCalls: [])] })
        let none = await ContextCompactor.summarize(olderMessages: older, existingSummary: nil, provider: empty, policy: .default)
        XCTAssertNil(none)

        let built = ContextCompactor.buildModelInput(summary: "摘要内容", recentMessages: [.user("最近消息")])
        XCTAssertEqual(built.count, 2)
        XCTAssertTrue(built[0].content.contains("摘要内容"))
        XCTAssertTrue(built[0].content.contains("不是用户的新指令"))
        XCTAssertEqual(built[1].content, "最近消息")
    }

    func testConversationJSONBackwardCompatibleAndPersistsCompactionFields() throws {
        var conversation = Conversation(workspaceID: UUID(), messages: [.user("你好")])
        conversation.contextSummary = "摘要"
        conversation.contextCompactedCount = 1
        let data = try JSONEncoder().encode(conversation)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "contextSummary")
        object.removeValue(forKey: "contextCompactedCount")
        let oldData = try JSONSerialization.data(withJSONObject: object)
        let decodedOld = try JSONDecoder().decode(Conversation.self, from: oldData)
        XCTAssertNil(decodedOld.contextSummary)
        XCTAssertNil(decodedOld.contextCompactedCount)
        let roundTrip = try JSONDecoder().decode(Conversation.self, from: data)
        XCTAssertEqual(roundTrip.contextSummary, "摘要")
        XCTAssertEqual(roundTrip.contextCompactedCount, 1)
    }

    func testRunnerSummarizesOlderHistoryButKeepsFullTranscript() async throws {
        let env = try TempEnvironment()
        let workspace = try env.manager.createWorkspace(name: "压缩")
        var conversation = Conversation(workspaceID: workspace.id)
        let long = String(repeating: "这是一段较早的对话记录，用来触发上下文自动压缩。", count: 14)
        for i in 0..<5 {
            conversation.messages.append(.user("第\(i)轮：\(long)"))
            conversation.messages.append(.assistant("回答\(i)：\(long)"))
        }
        let originalCount = conversation.messages.count

        let provider = MockAIProvider(handler: { _, tools in
            if tools.isEmpty {
                return [.completed(content: "## 用户目标\n继续处理历史任务\n## 关键决定与结论\n无\n## 文件与改动\n无\n## 重要工具结果\n无\n## 下一步\n继续", toolCalls: [])]
            }
            return [.completed(content: "处理完成", toolCalls: [])]
        })
        let policy = ContextCompactionPolicy(foldTriggerTokens: 500,
                                             foldKeepRecentTokens: 50,
                                             summaryTriggerTokens: 300,
                                             summaryKeepRecentTokens: 120,
                                             foldMinCharacters: 80,
                                             summaryInputMaxCharacters: 6_000)
        let runner = AgentRunner(manager: env.manager, compactionPolicy: policy)
        var events: [AgentEvent] = []
        var result: AgentTurnResult?
        for try await event in runner.run(workspaceID: workspace.id,
                                          conversation: conversation,
                                          globalRules: [],
                                          provider: provider,
                                          confirmationHandler: { _ in false }) {
            events.append(event)
            if case .turnCompleted(let value) = event { result = value }
        }
        let turn = try XCTUnwrap(result)
        XCTAssertTrue(events.contains { if case .contextCompacted = $0 { return true } else { return false } })
        XCTAssertNotNil(turn.conversation.contextSummary)
        XCTAssertGreaterThan(turn.conversation.contextCompactedCount ?? 0, 0)
        // UI transcript preserves all original messages plus the final assistant reply.
        XCTAssertEqual(turn.conversation.messages.count, originalCount + 1)
        XCTAssertTrue(turn.conversation.messages.contains { $0.content == conversation.messages[0].content })
        XCTAssertEqual(turn.finalText, "处理完成")

        // First provider call is the summary request (no tools); second is the main model request.
        XCTAssertEqual(provider.requests.count, 2)
        XCTAssertTrue(provider.toolLists[0].isEmpty)
        XCTAssertFalse(provider.toolLists[1].isEmpty)
        let mainRequest = provider.requests[1]
        XCTAssertTrue(mainRequest.first?.content.contains("computer_snapshot") == false)
        XCTAssertTrue(mainRequest.contains { $0.role == .user && $0.content.contains("系统生成的早期对话摘要") })
        XCTAssertLessThan(mainRequest.count, originalCount + 2)
    }

    func testRunnerFoldsOlderLongToolResultsInModelWindowOnly() async throws {
        let env = try TempEnvironment()
        let source = try env.makeSourceFile(name: "big.md", content: "第一行\n第二行\n")
        let workspace = try env.manager.createWorkspace(name: "折叠")
        let file = try env.manager.importFiles([source], into: workspace.id)[0]
        let huge = longText(2500, "甲乙丙丁戊己庚辛壬癸")
        var conversation = Conversation(workspaceID: workspace.id, fileIDs: [file.id])
        conversation.messages = [
            .user("看看 big.md"),
            .assistant("", toolCalls: [ToolCall(id: "c1", name: "read_file", argumentsJSON: #"{"path":"big.md"}"#)]),
            .tool(huge, toolCallID: "c1", name: "read_file"),
            .assistant("看完了"),
            .user("继续")
        ]
        let provider = MockAIProvider(handler: { _, tools in
            XCTAssertFalse(tools.isEmpty)
            return [.completed(content: "好的", toolCalls: [])]
        })
        let policy = ContextCompactionPolicy(foldTriggerTokens: 100,
                                             foldKeepRecentTokens: 30,
                                             summaryTriggerTokens: 100_000,
                                             summaryKeepRecentTokens: 100,
                                             foldMinCharacters: 100,
                                             summaryInputMaxCharacters: 6_000)
        let runner = AgentRunner(manager: env.manager, compactionPolicy: policy)
        var result: AgentTurnResult?
        for try await event in runner.run(workspaceID: workspace.id,
                                          conversation: conversation,
                                          globalRules: [],
                                          provider: provider,
                                          confirmationHandler: { _ in false }) {
            if case .turnCompleted(let value) = event { result = value }
        }
        let turn = try XCTUnwrap(result)
        // Model saw a one-line stub instead of the huge result.
        let modelTool = provider.requests[0].first { $0.role == .tool }
        XCTAssertNotNil(modelTool)
        XCTAssertTrue(modelTool?.content.contains("已压缩省略") ?? false)
        XCTAssertLessThan(modelTool?.content.count ?? .max, 400)
        // Persisted conversation still has the complete tool result.
        let storedTool = turn.conversation.messages.first { $0.role == .tool && $0.toolCallID == "c1" }
        XCTAssertEqual(storedTool?.content, huge)
    }
}

final class HashAndToolExposureTests: XCTestCase {
    func testFileToolsReturnContentHashesThatChangeAfterEdit() async throws {
        let env = try TempEnvironment()
        let source = try env.makeSourceFile(name: "notes.md", content: "甲方：旧公司\n备注\n")
        let workspace = try env.manager.createWorkspace(name: "哈希")
        let file = try env.manager.importFiles([source], into: workspace.id)[0]
        let toolbox = AgentToolbox(workspaceID: workspace.id,
                                   manager: env.manager,
                                   scopedFileIDs: [file.id],
                                   confirmationHandler: { _ in false })
        let oldHash = String(try Hashing.sha256Hex(of: Data("甲方：旧公司\n备注\n".utf8)).prefix(12))

        let list = await toolbox.execute(ToolCall(id: "1", name: "list_files", argumentsJSON: "{}"))
        XCTAssertTrue(list.content.contains("sha256:\(oldHash)"), list.content)

        let read = await toolbox.execute(ToolCall(id: "2", name: "read_file", argumentsJSON: #"{"path":"notes.md"}"#))
        XCTAssertTrue(read.content.contains("sha256:\(oldHash)"), read.content)

        let inspect = await toolbox.execute(ToolCall(id: "3", name: "inspect_document", argumentsJSON: #"{"path":"notes.md"}"#))
        XCTAssertTrue(inspect.content.contains("sha256:\(oldHash)"), inspect.content)

        let edit = await toolbox.execute(ToolCall(id: "4", name: "replace_text", argumentsJSON: #"{"path":"notes.md","old":"旧公司","new":"新公司"}"#))
        XCTAssertTrue(edit.content.contains("新 sha256:"))
        XCTAssertEqual(try readWorking(env.manager, workspaceID: workspace.id, fileID: file.id), "甲方：新公司\n备注\n")
        let newHash = String(try Hashing.sha256Hex(of: Data("甲方：新公司\n备注\n".utf8)).prefix(12))
        XCTAssertNotEqual(oldHash, newHash)
        XCTAssertTrue(edit.content.contains(newHash), edit.content)
        XCTAssertTrue(edit.content.contains("替换 1 处"))

        let readAgain = await toolbox.execute(ToolCall(id: "5", name: "read_file", argumentsJSON: #"{"path":"notes.md"}"#))
        XCTAssertTrue(readAgain.content.contains("sha256:\(newHash)"), readAgain.content)
    }

    func testComputerToolsOnlyExposedWhileTakeoverActive() async throws {
        let env = try TempEnvironment()
        let workspace = try env.manager.createWorkspace(name: "电脑工具")
        let controller = ComputerUseController()

        let inactiveBox = AgentToolbox(workspaceID: workspace.id,
                                       manager: env.manager,
                                       scopedFileIDs: [],
                                       computerController: controller,
                                       confirmationHandler: { _ in false })
        XCTAssertFalse(inactiveBox.computerToolsEnabled)
        XCTAssertFalse(inactiveBox.tools.contains { $0.name == "computer_snapshot" })
        let blocked = await inactiveBox.execute(ToolCall(id: "x", name: "computer_click", argumentsJSON: #"{"element":1}"#))
        XCTAssertTrue(blocked.content.contains("尚未开启"), blocked.content)

        controller.setActive(true)
        controller.setVisionEnabled(false)
        let activeBox = AgentToolbox(workspaceID: workspace.id,
                                     manager: env.manager,
                                     scopedFileIDs: [],
                                     computerController: controller,
                                     confirmationHandler: { _ in false })
        XCTAssertTrue(activeBox.computerToolsEnabled)
        XCTAssertFalse(activeBox.computerVisionEnabled)
        let names = Set(activeBox.tools.map(\.name))
        XCTAssertTrue(names.isSuperset(of: ["computer_snapshot", "computer_screenshot", "computer_click", "computer_type", "computer_key"]))
        XCTAssertEqual(activeBox.tools.count, AgentToolbox.tools.count + AgentToolbox.computerTools.count)

        let shot = await controller.screenshot()
        XCTAssertTrue(shot.text.contains("未启用图片输入"), shot.text)
        XCTAssertNil(shot.images)
        let noPermissionOrBlocked = await controller.click(element: 999)
        XCTAssertTrue(noPermissionOrBlocked.text.contains("辅助功能") || noPermissionOrBlocked.text.contains("元素编号") || noPermissionOrBlocked.text.contains("尚未"), noPermissionOrBlocked.text)

        controller.setActive(false)
        XCTAssertFalse(activeBox.computerToolsEnabled)
        let stopped = await controller.type(text: "abc")
        XCTAssertTrue(stopped.text.contains("尚未开启"), stopped.text)
    }

    func testRuleGuardPromptMentionsHashAndComputerRules() {
        let engine = RuleGuardEngine()
        let context = RuleGuardContext(workspaceName: "测试", scopedFiles: [])
        let off = engine.buildSystemPrompt(globalRules: [], sessionRules: [], context: context)
        XCTAssertTrue(off.contains("增量读取与哈希校验"))
        XCTAssertFalse(off.contains("computer_snapshot"))
        XCTAssertTrue(off.contains("delete_file"))

        let onNoVision = engine.buildSystemPrompt(globalRules: [], sessionRules: [], context: context,
                                                  computerUseEnabled: true, computerVisionEnabled: false)
        XCTAssertTrue(onNoVision.contains("computer_snapshot"))
        XCTAssertTrue(onNoVision.contains("只有用户点击“停止接管”"))
        XCTAssertTrue(onNoVision.contains("不要调用 computer_screenshot"))

        let onVision = engine.buildSystemPrompt(globalRules: [], sessionRules: [], context: context,
                                                computerUseEnabled: true, computerVisionEnabled: true)
        XCTAssertTrue(onVision.contains("已开启图片输入"))
    }

    func testVisionSupportInferenceAndOverrides() throws {
        var config = AIProviderConfig(name: "DeepSeek", kind: .openAICompatible, baseURL: "https://api.deepseek.com/v1", model: "deepseek-chat")
        XCTAssertNil(config.supportsVision)
        XCTAssertFalse(config.effectiveSupportsVision)
        config.supportsVision = true
        XCTAssertTrue(config.effectiveSupportsVision)
        config.supportsVision = false
        config.model = "gpt-4.1"
        XCTAssertFalse(config.effectiveSupportsVision)
        config.supportsVision = nil
        XCTAssertTrue(config.effectiveSupportsVision)
        XCTAssertTrue(AIProviderConfig.inferVisionSupport(fromModel: "claude-sonnet-4-5"))
        XCTAssertTrue(AIProviderConfig.inferVisionSupport(fromModel: "qwen2.5-vl:7b"))
        XCTAssertFalse(AIProviderConfig.inferVisionSupport(fromModel: "qwen3:8b"))
        XCTAssertFalse(AIProviderConfig.inferVisionSupport(fromModel: "deepseek-flash"))

        // Old provider JSON without supportsVision still decodes.
        let encoded = try JSONEncoder().encode(AIProviderConfig(name: "旧配置", kind: .openAICompatible, baseURL: "http://localhost", model: "deepseek-chat"))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object.removeValue(forKey: "supportsVision")
        let decoded = try JSONDecoder().decode(AIProviderConfig.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(decoded.supportsVision)
        XCTAssertFalse(decoded.effectiveSupportsVision)

        XCTAssertEqual(try JSONDecoder().decode(EditorMode.self, from: Data("\"virtual\"".utf8)), .virtual)
        XCTAssertEqual(EditorMode.virtual.displayName, "虚拟界面")
        // The former 停靠 mode (raw value "dock") is now called 应用窗口 and stays readable.
        XCTAssertEqual(try JSONDecoder().decode(EditorMode.self, from: Data("\"dock\"".utf8)), .appWindow)
        XCTAssertEqual(EditorMode.appWindow.displayName, "应用窗口")
        XCTAssertEqual(AppSettings().maxToolIterations, 999)
    }

    func testOpenAICompatibleProviderAttachesToolImagesAsUserImagePart() {
        let tool = AIMessage.tool("截图如下",
                                  toolCallID: "call_1",
                                  name: "computer_screenshot",
                                  images: [ToolImage(mimeType: "image/jpeg", base64: "QUJD")])
        let encoded = OpenAICompatibleProvider.encodeMessages([tool])
        XCTAssertEqual(encoded.count, 2)
        XCTAssertEqual(encoded[0]["role"] as? String, "tool")
        XCTAssertEqual(encoded[0]["tool_call_id"] as? String, "call_1")
        XCTAssertEqual(encoded[1]["role"] as? String, "user")
        let parts = encoded[1]["content"] as? [[String: Any]]
        XCTAssertEqual(parts?.count, 2)
        XCTAssertEqual(parts?[1]["type"] as? String, "image_url")
        let imageURL = (parts?[1]["image_url"] as? [String: Any])?["url"] as? String
        XCTAssertEqual(imageURL, "data:image/jpeg;base64,QUJD")

        // Without images the encoding stays a single plain tool message.
        let plain = OpenAICompatibleProvider.encodeMessages([.tool("ok", toolCallID: "c", name: "read_file")])
        XCTAssertEqual(plain.count, 1)
        XCTAssertEqual(plain[0]["content"] as? String, "ok")
    }
}
