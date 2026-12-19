import Foundation

public struct AgentTurnResult: Sendable {
    public var conversation: Conversation
    public var finalText: String
    public var newVersions: [FileVersion]
    public var changedFileIDs: [UUID]
    public var errorMessage: String?

    public init(conversation: Conversation,
                finalText: String,
                newVersions: [FileVersion],
                changedFileIDs: [UUID],
                errorMessage: String? = nil) {
        self.conversation = conversation
        self.finalText = finalText
        self.newVersions = newVersions
        self.changedFileIDs = changedFileIDs
        self.errorMessage = errorMessage
    }
}

public enum AgentEvent: Sendable {
    case textDelta(String)
    case toolStarted(name: String, detail: String)
    case toolFinished(name: String, summary: String)
    case turnCompleted(AgentTurnResult)
}

/// Runs the streaming tool-calling loop. The rule-guard prompt is rebuilt and injected
/// before every single model request, so long conversations cannot dilute it.
public final class AgentRunner: @unchecked Sendable {
    public let manager: WorkspaceManager
    public let ruleGuard: RuleGuardEngine
    public let maxIterations: Int

    public init(manager: WorkspaceManager, ruleGuard: RuleGuardEngine = RuleGuardEngine(), maxIterations: Int = 8) {
        self.manager = manager
        self.ruleGuard = ruleGuard
        self.maxIterations = maxIterations
    }

    public func run(workspaceID: UUID,
                    conversation: Conversation,
                    globalRules: [Rule],
                    provider: AIProvider,
                    confirmationHandler: @escaping @Sendable (ConfirmationRequest) async -> Bool) -> AsyncThrowingStream<AgentEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var workingConversation = conversation
                var messages = conversation.messages
                var dirtyFileIDs: Set<UUID> = []
                var accumulatedText = ""
                var lastRoundText = ""
                var errorMessage: String?

                let toolbox = AgentToolbox(workspaceID: workspaceID,
                                           manager: manager,
                                           scopedFileIDs: Set(conversation.fileIDs),
                                           confirmationHandler: confirmationHandler)

                do {
                    var finished = false
                    for _ in 0..<maxIterations {
                        try Task.checkCancellation()
                        let workspace = try manager.workspace(id: workspaceID)
                        let scoped = workingConversation.fileIDs.compactMap { workspace.file(id: $0) }
                        let systemPrompt = ruleGuard.buildSystemPrompt(
                            globalRules: globalRules,
                            sessionRules: workingConversation.sessionRules,
                            context: RuleGuardContext(
                                workspaceName: workspace.name,
                                scopedFiles: scoped.map { .init(name: $0.displayName, kind: $0.kind) }
                            )
                        )

                        var roundText = ""
                        var toolCalls: [ToolCall] = []
                        for try await event in provider.stream(messages: [.system(systemPrompt)] + messages, tools: toolbox.tools) {
                            try Task.checkCancellation()
                            switch event {
                            case .textDelta(let delta):
                                roundText += delta
                                accumulatedText += delta
                                continuation.yield(.textDelta(delta))
                            case .completed(let content, let calls):
                                if roundText.isEmpty, !content.isEmpty {
                                    roundText = content
                                    accumulatedText += content
                                    continuation.yield(.textDelta(content))
                                }
                                toolCalls = calls
                            }
                        }
                        lastRoundText = roundText
                        messages.append(.assistant(roundText, toolCalls: toolCalls))

                        if toolCalls.isEmpty {
                            finished = true
                            break
                        }

                        for call in toolCalls {
                            try Task.checkCancellation()
                            continuation.yield(.toolStarted(name: call.name, detail: AgentRunner.briefArguments(call)))
                            let result = await toolbox.execute(call)
                            dirtyFileIDs.formUnion(result.modifiedFileIDs)
                            messages.append(.tool(result.content, toolCallID: call.id, name: call.name))
                            continuation.yield(.toolFinished(name: call.name, summary: String(result.content.prefix(160))))
                        }
                    }
                    if !finished {
                        let note = "（已达到单次回复的最大工具调用轮数，任务停止。）"
                        messages.append(.assistant(note))
                        accumulatedText += note
                        continuation.yield(.textDelta(note))
                    }
                } catch is CancellationError {
                    errorMessage = "已停止生成。"
                } catch let error as SandWorkError where error == .cancelled {
                    errorMessage = "已停止生成。"
                } catch {
                    errorMessage = error.localizedDescription
                }

                let result = AgentRunner.finalize(workspaceID: workspaceID,
                                                  conversation: &workingConversation,
                                                  messages: messages,
                                                  dirtyFileIDs: dirtyFileIDs,
                                                  accumulatedText: accumulatedText,
                                                  lastRoundText: lastRoundText,
                                                  errorMessage: errorMessage,
                                                  manager: manager)
                continuation.yield(.turnCompleted(result))
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    private static func finalize(workspaceID: UUID,
                                 conversation: inout Conversation,
                                 messages: [AIMessage],
                                 dirtyFileIDs: Set<UUID>,
                                 accumulatedText: String,
                                 lastRoundText: String,
                                 errorMessage: String?,
                                 manager: WorkspaceManager) -> AgentTurnResult {
        var newVersions: [FileVersion] = []
        let summarySource = lastRoundText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? accumulatedText.trimmingCharacters(in: .whitespacesAndNewlines)
            : lastRoundText.trimmingCharacters(in: .whitespacesAndNewlines)
        let summaryLine = summarySource.split(whereSeparator: \.isNewline).first.map(String.init) ?? "AI 修改"
        let summary = "AI 修改：" + (summaryLine.count > 60 ? String(summaryLine.prefix(60)) + "…" : summaryLine)

        for fileID in dirtyFileIDs {
            if let version = try? manager.snapshot(workspaceID: workspaceID,
                                                   fileID: fileID,
                                                   reason: .aiTurn,
                                                   actor: .ai,
                                                   summary: summary) {
                newVersions.append(version)
            }
        }

        conversation.messages = messages
        conversation.updatedAt = Date()
        if conversation.title == "新对话", let firstUser = messages.first(where: { $0.role == .user }) {
            let line = firstUser.content
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .split(whereSeparator: \.isNewline)
                .first.map(String.init) ?? ""
            if !line.isEmpty {
                conversation.title = line.count > 18 ? String(line.prefix(18)) + "…" : line
            }
        }

        return AgentTurnResult(conversation: conversation,
                               finalText: accumulatedText,
                               newVersions: newVersions,
                               changedFileIDs: Array(dirtyFileIDs),
                               errorMessage: errorMessage)
    }

    private static func briefArguments(_ call: ToolCall) -> String {
        guard let data = call.argumentsJSON.data(using: .utf8),
              let args = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return call.name
        }
        if let path = args["path"] as? String { return path }
        if let query = args["query"] as? String { return query }
        if let cell = args["cell"] as? String { return cell }
        return call.name
    }
}