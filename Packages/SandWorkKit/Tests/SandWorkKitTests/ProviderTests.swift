import XCTest
@testable import SandWorkKit

final class StubURLProtocol: URLProtocol {
    struct Stub {
        var status: Int = 200
        var headers: [String: String] = ["Content-Type": "text/event-stream"]
        var body: Data
    }

    private static let lock = NSLock()
    private static var _handler: ((URLRequest) throws -> Stub)?
    private static var _captured: [URLRequest] = []
    private static var _bodies: [Data?] = []

    static func install(_ handler: @escaping (URLRequest) throws -> Stub) {
        lock.lock()
        _handler = handler
        _captured = []
        _bodies = []
        lock.unlock()
    }

    static var captured: [URLRequest] {
        lock.lock(); defer { lock.unlock() }
        return _captured
    }

    static var capturedBodies: [Data?] {
        lock.lock(); defer { lock.unlock() }
        return _bodies
    }

    static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    static func requestBodyData(_ request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let handler = Self._handler
        Self._captured.append(request)
        Self._bodies.append(Self.requestBodyData(request))
        Self.lock.unlock()

        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        do {
            let stub = try handler(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: stub.status, httpVersion: "HTTP/1.1", headerFields: stub.headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: stub.body)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class ProviderTests: XCTestCase {
    private func collect(_ provider: AIProvider, messages: [AIMessage], tools: [ToolSpec]) async throws -> (text: String, calls: [ToolCall]) {
        var text = ""
        var calls: [ToolCall] = []
        for try await event in provider.stream(messages: messages, tools: tools) {
            switch event {
            case .textDelta(let delta): text += delta
            case .completed(let content, let toolCalls):
                if text.isEmpty { text = content }
                calls = toolCalls
            }
        }
        return (text, calls)
    }

    private func jsonBody(_ index: Int) -> [String: Any] {
        let data = StubURLProtocol.capturedBodies[index] ?? Data()
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    // MARK: - OpenAI compatible

    func testOpenAIStreamingTextToolCallsAndRequestShape() async throws {
        let sse = """
        data: {"choices":[{"delta":{"content":"你好"}}]}

        data: {"choices":[{"delta":{"content":"，世界"}}]}

        data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_1","function":{"name":"read_file","arguments":"{\\"path\\":"}}]}}]}

        data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\\"a.md\\"}"}}]}}]}

        data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}]}

        data: [DONE]

        """
        StubURLProtocol.install { _ in StubURLProtocol.Stub(body: Data(sse.utf8)) }
        let provider = OpenAICompatibleProvider(baseURL: URL(string: "https://example.test/v1")!,
                                                model: "test-model",
                                                apiKey: "sk-test",
                                                extraHeaders: ["X-Custom": "1"],
                                                session: StubURLProtocol.makeSession())

        let messages: [AIMessage] = [
            .system("系统规则"),
            .user("读取 a.md"),
            .assistant("好的", toolCalls: [ToolCall(id: "call_0", name: "list_files", argumentsJSON: "{}")]),
            .tool("文件列表", toolCallID: "call_0", name: "list_files")
        ]
        let tools = [ToolSpec(name: "read_file", description: "读取", parametersJSON: #"{"type":"object","properties":{"path":{"type":"string"}}}"#)]
        let result = try await collect(provider, messages: messages, tools: tools)

        XCTAssertEqual(result.text, "你好，世界")
        XCTAssertEqual(result.calls.count, 1)
        XCTAssertEqual(result.calls[0].id, "call_1")
        XCTAssertEqual(result.calls[0].name, "read_file")
        XCTAssertEqual(result.calls[0].argumentsJSON, #"{"path":"a.md"}"#)

        // Request shape
        let request = StubURLProtocol.captured[0]
        XCTAssertEqual(request.url?.absoluteString, "https://example.test/v1/chat/completions")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer sk-test")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Custom"), "1")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "text/event-stream")

        let body = jsonBody(0)
        XCTAssertEqual(body["model"] as? String, "test-model")
        XCTAssertEqual(body["stream"] as? Bool, true)
        let encodedMessages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        XCTAssertEqual(encodedMessages.count, 4)
        XCTAssertEqual(encodedMessages[0]["role"] as? String, "system")
        XCTAssertEqual(encodedMessages[2]["role"] as? String, "assistant")
        let toolCalls = try XCTUnwrap(encodedMessages[2]["tool_calls"] as? [[String: Any]])
        XCTAssertEqual((toolCalls[0]["function"] as? [String: Any])?["name"] as? String, "list_files")
        XCTAssertEqual(encodedMessages[3]["role"] as? String, "tool")
        XCTAssertEqual(encodedMessages[3]["tool_call_id"] as? String, "call_0")
        XCTAssertEqual(encodedMessages[3]["content"] as? String, "文件列表")

        let encodedTools = try XCTUnwrap(body["tools"] as? [[String: Any]])
        XCTAssertEqual((encodedTools[0]["function"] as? [String: Any])?["name"] as? String, "read_file")
        XCTAssertEqual(body["tool_choice"] as? String, "auto")
    }

    func testOpenAIHTTPErrorSurfacesMessage() async throws {
        StubURLProtocol.install { _ in
            StubURLProtocol.Stub(status: 401, headers: ["Content-Type": "application/json"], body: Data(#"{"error":"invalid api key"}"#.utf8))
        }
        let provider = OpenAICompatibleProvider(baseURL: URL(string: "https://example.test/v1/chat/completions")!,
                                                model: "m",
                                                apiKey: "bad",
                                                session: StubURLProtocol.makeSession())
        do {
            _ = try await collect(provider, messages: [.user("hi")], tools: [])
            XCTFail("expected error")
        } catch {
            let message = error.localizedDescription
            XCTAssertTrue(message.contains("401"), message)
            XCTAssertTrue(message.contains("invalid api key"), message)
        }
    }

    // MARK: - Anthropic

    func testAnthropicStreamingTextToolUseAndRequestShape() async throws {
        let sse = """
        event: message_start
        data: {"type":"message_start","message":{"id":"msg_1"}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"好的，"}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"我来写"}}

        event: content_block_start
        data: {"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"toolu_1","name":"write_file","input":{}}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\\"path\\":\\"b.md\\","}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"\\"content\\":\\"hi\\"}"}}

        event: content_block_stop
        data: {"type":"content_block_stop","index":1}

        event: message_stop
        data: {"type":"message_stop"}

        """
        StubURLProtocol.install { _ in StubURLProtocol.Stub(body: Data(sse.utf8)) }
        let provider = AnthropicProvider(baseURL: URL(string: "https://api.anthropic.test")!,
                                         model: "claude-test",
                                         apiKey: "ant-key",
                                         session: StubURLProtocol.makeSession())
        let messages: [AIMessage] = [
            .system("规则A\n\n规则B"),
            .user("写 b.md"),
            .assistant("", toolCalls: [ToolCall(id: "toolu_0", name: "read_file", argumentsJSON: #"{"path":"a.md"}"#)]),
            .tool("a.md 内容", toolCallID: "toolu_0", name: "read_file"),
            .assistant("看完了"),
            .user("继续")
        ]
        let tools = [ToolSpec(name: "write_file", description: "写入", parametersJSON: #"{"type":"object","properties":{"path":{"type":"string"}}}"#)]
        let result = try await collect(provider, messages: messages, tools: tools)

        XCTAssertEqual(result.text, "好的，我来写")
        XCTAssertEqual(result.calls.count, 1)
        XCTAssertEqual(result.calls[0].id, "toolu_1")
        XCTAssertEqual(result.calls[0].name, "write_file")
        XCTAssertEqual(result.calls[0].argumentsJSON, #"{"path":"b.md","content":"hi"}"#)

        let request = StubURLProtocol.captured[0]
        XCTAssertEqual(request.url?.absoluteString, "https://api.anthropic.test/v1/messages")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "ant-key")
        XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-version"), "2023-06-01")

        let body = jsonBody(0)
        XCTAssertEqual(body["model"] as? String, "claude-test")
        XCTAssertEqual(body["stream"] as? Bool, true)
        XCTAssertEqual(body["system"] as? String, "规则A\n\n规则B")
        let encodedTools = try XCTUnwrap(body["tools"] as? [[String: Any]])
        XCTAssertEqual(encodedTools[0]["name"] as? String, "write_file")
        XCTAssertNotNil(encodedTools[0]["input_schema"])
        XCTAssertNil(encodedTools[0]["parameters"])

        let encoded = try XCTUnwrap(body["messages"] as? [[String: Any]])
        // system is hoisted out; tool messages become user-role tool_result blocks.
        XCTAssertFalse(encoded.contains { ($0["role"] as? String) == "system" })
        XCTAssertEqual(encoded.first?["role"] as? String, "user")
        let assistantMessage = encoded.first { $0["role"] as? String == "assistant" }
        let assistantBlocks = try XCTUnwrap(assistantMessage?["content"] as? [[String: Any]])
        XCTAssertTrue(assistantBlocks.contains { $0["type"] as? String == "tool_use" && $0["id"] as? String == "toolu_0" })
        let allBlocks = encoded.flatMap { ($0["content"] as? [[String: Any]]) ?? [] }
        XCTAssertTrue(allBlocks.contains { $0["type"] as? String == "tool_result" && $0["tool_use_id"] as? String == "toolu_0" })
        // Roles strictly alternate after merging.
        let roles = encoded.compactMap { $0["role"] as? String }
        for i in 1..<roles.count {
            XCTAssertNotEqual(roles[i], roles[i - 1], "consecutive same-role messages should be merged: \(roles)")
        }
    }

    func testAnthropicErrorEventThrows() async throws {
        let sse = """
        data: {"type":"error","error":{"type":"overloaded_error","message":"服务繁忙"}}

        """
        StubURLProtocol.install { _ in StubURLProtocol.Stub(body: Data(sse.utf8)) }
        let provider = AnthropicProvider(baseURL: URL(string: "https://api.anthropic.test")!, model: "m", apiKey: "k", session: StubURLProtocol.makeSession())
        do {
            _ = try await collect(provider, messages: [.user("hi")], tools: [])
            XCTFail("expected error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("服务繁忙"), error.localizedDescription)
        }
    }
}