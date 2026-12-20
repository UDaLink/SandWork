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
    /// Older messages were summarized out of the model context to save tokens.
    /// The full transcript remains available in the conversation and interface.
    case contextCompacted(omittedMessages: Int)
    case turnCompleted(AgentTurnResult)
}

/// Runs the streaming tool-calling loop. The rule-guard prompt is rebuilt and injected
/// before every single model request, so long conversations cannot dilute it.
public final class AgentRunner: @unchecked Sendable {
    public let manager: WorkspaceManager
    public let ruleGuard: RuleGuardEngine
    public let maxIterations: Int
    public let compactionPolicy: ContextCompactionPolicy

    public init(manager: WorkspaceManager,
                ruleGuard: RuleGuardEngine = RuleGuardEngine(),
                maxIterations: Int = AppSettings.defaultMaxToolIterations,
                compactionPolicy: ContextCompactionPolicy = .default) {
        self.manager = manager
        self.ruleGuard = ruleGuard
        self.maxIterations = max(1, maxIterations)
        self.compactionPolicy = compactionPolicy
    }

    public func run(workspaceID: UUID,
                    conversation: Conversation,
                    globalRules: [Rule],
                    provider: AIProvider,
                    computerController: ComputerUseController? = nil,
                    confirmationHandler: @escaping @Sendable (ConfirmationRequest) async -> Bool) -> AsyncThrowingStream<AgentEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                // `transcript` is the complete, UI-visible history that gets persisted.
                // `modelMessages` is the smaller window actually sent to the model; it may
                // contain folded tool stubs, transient screenshots, or omit summarized prefix.
                var workingConversation = conversation
                var transcript = conversation.messages.map { message -> AIMessage in
                    var copy = message
                    copy.images = nil
                    return copy
                }
                var contextSummary = conversation.contextSummary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                var compactedCount = max(0, conversation.contextCompactedCount ?? 0)
                if compactedCount == 0 || compactedCount > transcript.count || contextSummary.isEmpty {
                    compactedCount = 0
                    contextSummary = ""
                }
                var modelMessages = Array(transcript.dropFirst(compactedCount))
                var dirtyFileIDs: Set<UUID> = []
                var accumulatedText = ""
                var lastRoundText = ""
                var errorMessage: String?

                let toolbox = AgentToolbox(workspaceID: workspaceID,
                                           manager: manager,
                                           scopedFileIDs: Set(conversation.fileIDs),
                                           computerController: computerController,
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
                            ),
                            computerUseEnabled: toolbox.computerToolsEnabled,
                            computerVisionEnabled: toolbox.computerVisionEnabled
                        )

                        // Context compression happens before every model call, including
                        // mid-task tool loops. Deterministic folding is free; only if that
                        // is insufficient do we spend one model call on a structured summary.
                        let preFoldTokens = ContextCompactor.estimateRequestTokens(
                            systemPrompt: systemPrompt,
                            summary: contextSummary.isEmpty ? nil : contextSummary,
                            messages: modelMessages,
                            tools: toolbox.tools
                        )
                        var estimatedTokens = preFoldTokens
                        if preFoldTokens > compactionPolicy.foldTriggerTokens {
                            _ = ContextCompactor.foldOlderToolResults(
                                in: &modelMessages,
                                keepRecentTokens: compactionPolicy.foldKeepRecentTokens,
                                minCharacters: compactionPolicy.foldMinCharacters
                            )
                            estimatedTokens = ContextCompactor.estimateRequestTokens(
                                systemPrompt: systemPrompt,
                                summary: contextSummary.isEmpty ? nil : contextSummary,
                                messages: modelMessages,
                                tools: toolbox.tools
                            )
                        }
                        if estimatedTokens > compactionPolicy.summaryTriggerTokens,
                           modelMessages.count > 1 {
                            let cutoff = ContextCompactor.safeCutoffIndex(
                                in: modelMessages,
                                keepRecentTokens: compactionPolicy.summaryKeepRecentTokens
                            )
                            if cutoff > 0 {
                                let older = Array(modelMessages.prefix(cutoff))
                                if let newSummary = await ContextCompactor.summarize(
                                    olderMessages: older,
                                    existingSummary: contextSummary.isEmpty ? nil : contextSummary,
                                    provider: provider,
                                    policy: compactionPolicy
                                ) {
                                    try Task.checkCancellation()
                                    contextSummary = newSummary
                                    compactedCount += cutoff
                                    modelMessages.removeFirst(cutoff)
                                    continuation.yield(.contextCompacted(omittedMessages: cutoff))
                                }
                            }
                        }

                        let requestMessages = [AIMessage.system(systemPrompt)] + ContextCompactor.buildModelInput(
                            summary: contextSummary.isEmpty ? nil : contextSummary,
                            recentMessages: modelMessages
                        )

                        var roundText = ""
                        var toolCalls: [ToolCall] = []
                        for try await event in provider.stream(messages: requestMessages, tools: toolbox.tools) {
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
                        let assistantMessage = AIMessage.assistant(roundText, toolCalls: toolCalls)
                        modelMessages.append(assistantMessage)
                        transcript.append(assistantMessage)

                        if toolCalls.isEmpty {
                            finished = true
                            break
                        }

                        for call in toolCalls {
                            try Task.checkCancellation()
                            continuation.yield(.toolStarted(name: call.name, detail: AgentRunner.briefArguments(call)))
                            let result = await toolbox.execute(call)
                            dirtyFileIDs.formUnion(result.modifiedFileIDs)
                            let liveToolMessage = AIMessage.tool(result.content,
                                                                 toolCallID: call.id,
                                                                 name: call.name,
                                                                 images: result.images?.isEmpty == false ? result.images : nil)
                            modelMessages.append(liveToolMessage)
                            var persistedToolMessage = liveToolMessage
                            persistedToolMessage.images = nil
                            transcript.append(persistedToolMessage)
                            continuation.yield(.toolFinished(name: call.name, summary: String(result.content.prefix(160))))
                        }
                    }
                    if !finished {
                        let note = "（已达到单次回复的最大工具调用轮数，任务停止。）"
                        let noteMessage = AIMessage.assistant(note)
                        modelMessages.append(noteMessage)
                        transcript.append(noteMessage)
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
                                                  messages: transcript,
                                                  contextSummary: contextSummary,
                                                  contextCompactedCount: compactedCount,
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
                                 contextSummary: String,
                                 contextCompactedCount: Int,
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

        conversation.messages = messages.map { message -> AIMessage in
            var clean = message
            clean.images = nil
            return clean
        }
        let trimmedSummary = contextSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        conversation.contextSummary = trimmedSummary.isEmpty ? nil : trimmedSummary
        conversation.contextCompactedCount = trimmedSummary.isEmpty ? nil : min(max(contextCompactedCount, 0), conversation.messages.count)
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
        if let app = args["app"] as? String { return app }
        return call.name
    }
}
