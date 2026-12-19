import Foundation

/// Scripted provider for tests and previews. Records every request it receives.
public final class MockAIProvider: AIProvider, @unchecked Sendable {
    public typealias Handler = @Sendable (_ messages: [AIMessage], _ tools: [ToolSpec]) -> [AIStreamEvent]

    private let handler: Handler
    private let lock = NSLock()
    private var recordedRequests: [[AIMessage]] = []
    private var recordedTools: [[ToolSpec]] = []
    private var scripted: [[AIStreamEvent]] = []
    private var scriptIndex = 0

    public init(responses: [[AIStreamEvent]]) {
        self.scripted = responses
        self.handler = { _, _ in [] }
    }

    public init(handler: @escaping Handler) {
        self.handler = handler
    }

    public var requests: [[AIMessage]] {
        lock.lock(); defer { lock.unlock() }
        return recordedRequests
    }

    public var toolLists: [[ToolSpec]] {
        lock.lock(); defer { lock.unlock() }
        return recordedTools
    }

    public func stream(messages: [AIMessage], tools: [ToolSpec]) -> AsyncThrowingStream<AIStreamEvent, Error> {
        lock.lock()
        recordedRequests.append(messages)
        recordedTools.append(tools)
        let events: [AIStreamEvent]
        if scripted.isEmpty {
            events = handler(messages, tools)
        } else if scriptIndex < scripted.count {
            events = scripted[scriptIndex]
            scriptIndex += 1
        } else {
            events = [.completed(content: "", toolCalls: [])]
        }
        lock.unlock()

        return AsyncThrowingStream { continuation in
            for event in events {
                continuation.yield(event)
            }
            continuation.finish()
        }
    }
}