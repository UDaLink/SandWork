import Foundation

public struct AnthropicProvider: AIProvider {
    public let baseURL: URL
    public let model: String
    public let apiKey: String?
    public let maxTokens: Int
    private let session: URLSession

    public init(baseURL: URL = URL(string: "https://api.anthropic.com")!, model: String, apiKey: String?, maxTokens: Int = 4096, session: URLSession? = nil) {
        self.baseURL = baseURL
        self.model = model
        self.apiKey = apiKey
        self.maxTokens = maxTokens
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
                    var blocks: [Int: (id: String, name: String, arguments: String)] = [:]
                    var finished = false

                    for try await line in bytes.lines {
                        try Task.checkCancellation()
                        guard line.hasPrefix("data:") else { continue }
                        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                        guard !payload.isEmpty,
                              let data = payload.data(using: .utf8),
                              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                              let type = object["type"] as? String else { continue }

                        switch type {
                        case "content_block_start":
                            if let index = object["index"] as? Int,
                               let block = object["content_block"] as? [String: Any],
                               block["type"] as? String == "tool_use" {
                                blocks[index] = (id: block["id"] as? String ?? "",
                                                 name: block["name"] as? String ?? "",
                                                 arguments: "")
                            }
                        case "content_block_delta":
                            guard let index = object["index"] as? Int,
                                  let delta = object["delta"] as? [String: Any] else { continue }
                            if delta["type"] as? String == "text_delta", let text = delta["text"] as? String {
                                content += text
                                continuation.yield(.textDelta(text))
                            } else if delta["type"] as? String == "input_json_delta", let partial = delta["partial_json"] as? String {
                                var block = blocks[index] ?? (id: "", name: "", arguments: "")
                                block.arguments += partial
                                blocks[index] = block
                            }
                        case "message_stop":
                            finished = true
                        case "error":
                            let message = (object["error"] as? [String: Any])?["message"] as? String ?? "未知错误"
                            throw SandWorkError.aiRequestFailed(message)
                        default:
                            break
                        }
                        if finished { break }
                    }

                    let toolCalls = blocks.keys.sorted().compactMap { index -> ToolCall? in
                        guard let block = blocks[index], !block.name.isEmpty else { return nil }
                        return ToolCall(id: block.id.isEmpty ? "toolu_\(index)" : block.id,
                                        name: block.name,
                                        argumentsJSON: block.arguments.isEmpty ? "{}" : block.arguments)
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
        if baseURL.path.hasSuffix("/v1/messages") { return baseURL }
        return baseURL.appendingPathComponent("v1/messages")
    }

    private func makeRequest(messages: [AIMessage], tools: [ToolSpec]) throws -> URLRequest {
        let systemText = messages.filter { $0.role == .system }.map(\.content).joined(separator: "\n\n")
        var encoded: [[String: Any]] = []
        for message in messages where message.role != .system {
            switch message.role {
            case .user:
                var userBlocks: [[String: Any]] = [["type": "text", "text": message.content]]
                if let images = message.images, !images.isEmpty {
                    for image in images {
                        userBlocks.append([
                            "type": "image",
                            "source": [
                                "type": "base64",
                                "media_type": image.mimeType,
                                "data": image.base64
                            ]
                        ])
                    }
                }
                appendBlocks(userBlocks, role: "user", to: &encoded)
            case .assistant:
                var contentBlocks: [[String: Any]] = []
                if !message.content.isEmpty {
                    contentBlocks.append(["type": "text", "text": message.content])
                }
                for call in message.toolCalls {
                    contentBlocks.append([
                        "type": "tool_use",
                        "id": call.id,
                        "name": call.name,
                        "input": AnthropicProvider.parseObject(call.argumentsJSON)
                    ])
                }
                appendBlocks(contentBlocks, role: "assistant", to: &encoded)
            case .tool:
                if let images = message.images, !images.isEmpty {
                    var blocks: [[String: Any]] = [
                        ["type": "text", "text": message.content.isEmpty ? "（附带截图）" : message.content]
                    ]
                    for image in images {
                        blocks.append([
                            "type": "image",
                            "source": [
                                "type": "base64",
                                "media_type": image.mimeType,
                                "data": image.base64
                            ]
                        ])
                    }
                    appendBlocks([[
                        "type": "tool_result",
                        "tool_use_id": message.toolCallID ?? "",
                        "content": blocks
                    ]], role: "user", to: &encoded)
                } else {
                    appendBlocks([[
                        "type": "tool_result",
                        "tool_use_id": message.toolCallID ?? "",
                        "content": message.content
                    ]], role: "user", to: &encoded)
                }
            case .system:
                break
            }
        }
        if encoded.first?["role"] as? String != "user" {
            encoded.insert(["role": "user", "content": [["type": "text", "text": "请继续。"]]], at: 0)
        }

        var body: [String: Any] = [
            "model": model,
            "max_tokens": maxTokens,
            "stream": true,
            "messages": encoded
        ]
        if !systemText.isEmpty {
            body["system"] = systemText
        }
        if !tools.isEmpty {
            body["tools"] = tools.map { tool in
                [
                    "name": tool.name,
                    "description": tool.description,
                    "input_schema": tool.parametersObject()
                ] as [String: Any]
            }
        }
        let data = try JSONSerialization.data(withJSONObject: body)
        var request = URLRequest(url: endpoint())
        request.httpMethod = "POST"
        request.httpBody = data
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue("text/event-stream", forHTTPHeaderField: "accept")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        if let apiKey, !apiKey.isEmpty {
            request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        }
        return request
    }

    private func appendBlocks(_ blocks: [[String: Any]], role: String, to encoded: inout [[String: Any]]) {
        if let last = encoded.last, last["role"] as? String == role {
            var content = last["content"] as? [[String: Any]] ?? []
            content.append(contentsOf: blocks)
            encoded[encoded.count - 1]["content"] = content
        } else {
            encoded.append(["role": role, "content": blocks])
        }
    }

    static func parseObject(_ json: String) -> [String: Any] {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return object
    }
}