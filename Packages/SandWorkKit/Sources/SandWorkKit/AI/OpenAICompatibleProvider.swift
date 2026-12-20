import Foundation

public struct OpenAICompatibleProvider: AIProvider {
    public let baseURL: URL
    public let model: String
    public let apiKey: String?
    public let extraHeaders: [String: String]
    private let session: URLSession

    public init(baseURL: URL, model: String, apiKey: String? = nil, extraHeaders: [String: String] = [:], session: URLSession? = nil) {
        self.baseURL = baseURL
        self.model = model
        self.apiKey = apiKey
        self.extraHeaders = extraHeaders
        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 120
            configuration.timeoutIntervalForResource = 600
            self.session = URLSession(configuration: configuration)
        }
    }

    public func stream(messages: [AIMessage], tools: [ToolSpec]) -> AsyncThrowingStream<AIStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let request = try makeRequest(messages: messages, tools: tools)
                    let (bytes, response) = try await session.bytes(for: request)
                    guard let http = response as? HTTPURLResponse else {
                        throw SandWorkError.aiRequestFailed("无效的响应")
                    }
                    guard (200..<300).contains(http.statusCode) else {
                        var body = ""
                        for try await line in bytes.lines {
                            body += line
                            if body.count > 2000 { break }
                        }
                        throw SandWorkError.aiRequestFailed("HTTP \(http.statusCode)：\(body.prefix(500))")
                    }

                    var content = ""
                    var toolAccumulators: [Int: (id: String, name: String, arguments: String)] = [:]

                    for try await line in bytes.lines {
                        try Task.checkCancellation()
                        guard line.hasPrefix("data:") else { continue }
                        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                        if payload.isEmpty { continue }
                        if payload == "[DONE]" { break }
                        guard let data = payload.data(using: .utf8),
                              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                              let choices = object["choices"] as? [[String: Any]],
                              let first = choices.first,
                              let delta = first["delta"] as? [String: Any] else {
                            continue
                        }
                        if let text = delta["content"] as? String, !text.isEmpty {
                            content += text
                            continuation.yield(.textDelta(text))
                        }
                        if let toolCalls = delta["tool_calls"] as? [[String: Any]] {
                            for call in toolCalls {
                                let index = call["index"] as? Int ?? 0
                                var accumulator = toolAccumulators[index] ?? (id: "", name: "", arguments: "")
                                if let id = call["id"] as? String, !id.isEmpty {
                                    accumulator.id = id
                                }
                                if let function = call["function"] as? [String: Any] {
                                    if let name = function["name"] as? String, !name.isEmpty {
                                        accumulator.name += accumulator.name.isEmpty ? name : ""
                                    }
                                    if let arguments = function["arguments"] as? String {
                                        accumulator.arguments += arguments
                                    }
                                }
                                toolAccumulators[index] = accumulator
                            }
                        }
                    }

                    let toolCalls = toolAccumulators.keys.sorted().compactMap { index -> ToolCall? in
                        guard let accumulator = toolAccumulators[index], !accumulator.name.isEmpty else { return nil }
                        let id = accumulator.id.isEmpty ? "call_\(index)" : accumulator.id
                        return ToolCall(id: id, name: accumulator.name, argumentsJSON: accumulator.arguments.isEmpty ? "{}" : accumulator.arguments)
                    }
                    continuation.yield(.completed(content: content, toolCalls: toolCalls))
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: SandWorkError.cancelled)
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    private func endpoint() -> URL {
        if baseURL.path.hasSuffix("/chat/completions") { return baseURL }
        return baseURL.appendingPathComponent("chat/completions")
    }

    private func makeRequest(messages: [AIMessage], tools: [ToolSpec]) throws -> URLRequest {
        var body: [String: Any] = [
            "model": model,
            "stream": true,
            "messages": OpenAICompatibleProvider.encodeMessages(messages)
        ]
        if !tools.isEmpty {
            body["tools"] = tools.map { tool -> [String: Any] in
                [
                    "type": "function",
                    "function": [
                        "name": tool.name,
                        "description": tool.description,
                        "parameters": tool.parametersObject()
                    ]
                ]
            }
            body["tool_choice"] = "auto"
        }
        let data = try JSONSerialization.data(withJSONObject: body)
        var request = URLRequest(url: endpoint())
        request.httpMethod = "POST"
        request.httpBody = data
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        if let apiKey, !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        for (key, value) in extraHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }
        return request
    }

    static func encodeMessages(_ messages: [AIMessage]) -> [[String: Any]] {
        var encoded: [[String: Any]] = []
        for message in messages {
            encoded.append(encodeMessage(message))
            // OpenAI-compatible chat APIs only allow text content on `role: tool`.
            // Attach tool screenshots as a follow-up user message with image parts.
            if message.role == .tool, let images = message.images, !images.isEmpty {
                var parts: [[String: Any]] = [
                    ["type": "text", "text": "上面工具结果的附带截图（当前桌面画面）："]
                ]
                for image in images {
                    parts.append([
                        "type": "image_url",
                        "image_url": ["url": "data:\(image.mimeType);base64,\(image.base64)"]
                    ])
                }
                encoded.append(["role": "user", "content": parts])
            }
        }
        return encoded
    }

    static func encodeMessage(_ message: AIMessage) -> [String: Any] {
        switch message.role {
        case .system:
            return ["role": "system", "content": message.content]
        case .user:
            if let images = message.images, !images.isEmpty {
                var parts: [[String: Any]] = []
                if !message.content.isEmpty {
                    parts.append(["type": "text", "text": message.content])
                }
                for image in images {
                    parts.append([
                        "type": "image_url",
                        "image_url": ["url": "data:\(image.mimeType);base64,\(image.base64)"]
                    ])
                }
                return ["role": "user", "content": parts]
            }
            return ["role": "user", "content": message.content]
        case .assistant:
            var dict: [String: Any] = ["role": "assistant", "content": message.content]
            if !message.toolCalls.isEmpty {
                dict["tool_calls"] = message.toolCalls.map { call in
                    [
                        "id": call.id,
                        "type": "function",
                        "function": [
                            "name": call.name,
                            "arguments": call.argumentsJSON
                        ]
                    ] as [String: Any]
                }
            }
            return dict
        case .tool:
            return [
                "role": "tool",
                "tool_call_id": message.toolCallID ?? "",
                "content": message.content
            ]
        }
    }
}