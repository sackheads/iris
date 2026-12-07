import Foundation

/// #1043: OpenAI's Responses API, for the one thing Chat Completions cannot give on api.openai.com:
/// the model's reasoning summaries in the status line. Only a streamed chat call on the built-in
/// OpenAI provider whose base URL is api.openai.com comes here, and only when its tier asks for a
/// reasoning effort; every other OpenAI-compatible server, DeepSeek included, every routed
/// endpoint and every non-stream call (guards, judges, evaluators, compaction) stays on Chat
/// Completions. Stateless (`store: false`) and with no reasoning replay: earlier reasoning is never
/// sent back, and a summary is shown, never kept as the thought signature.
struct OpenAIResponsesClient {
    /// The built-in provider's base URL that takes this route: none set, or api.openai.com's host.
    static func applies(baseURL: String) -> Bool {
        let trimmed = baseURL.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return true }
        return URL(string: trimmed)?.host?.lowercased() == "api.openai.com"
    }

    static func endpoint(baseURL: String) -> String {
        var base = baseURL.trimmingCharacters(in: .whitespaces)
        if base.isEmpty { return "https://api.openai.com/v1/responses" }
        if base.hasSuffix("/chat/completions") { base.removeLast("/chat/completions".count) }
        return base.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/responses"
    }

    /// The streamed request. `request.reasoningEffort` rides in `reasoning.effort` beside the summary ask.
    static func makeURLRequest(request: GeminiRequest, model: String, apiKey: String, baseURL: String = "") throws -> URLRequest {
        guard !apiKey.isEmpty else { throw URLError(.userAuthenticationRequired) }

        var input: [[String: Any]] = []
        var callIdCounter = 0
        var pendingIdsForName: [String: [String]] = [:]

        for content in request.contents {
            let role = content.role == "model" ? "assistant" : "user"
            var texts = [String]()
            var blocks = [[String: Any]]()
            var hasInlineData = false
            var calls = [[String: Any]]()
            var outputs = [[String: Any]]()

            for part in content.parts {
                if let text = part.text {
                    texts.append(text)
                    blocks.append(["type": role == "assistant" ? "output_text" : "input_text", "text": text])
                }
                if let inline = part.inlineData {
                    hasInlineData = true
                    blocks.append(["type": "input_image", "image_url": "data:\(inline.mimeType);base64,\(inline.data)"])
                }
                if let fc = part.functionCall {
                    let id = fc.id ?? "call_\(fc.name)_\(callIdCounter)"
                    callIdCounter += 1
                    pendingIdsForName[fc.name, default: []].append(id)
                    let argsData = try? JSONSerialization.data(withJSONObject: fc.args.mapValues { $0.anyValue }, options: [.sortedKeys])
                    calls.append(["type": "function_call", "call_id": id, "name": fc.name,
                                  "arguments": String(data: argsData ?? Data(), encoding: .utf8) ?? "{}"])
                } else if let fr = part.functionResponse {
                    let id: String
                    if let existingId = fr.id {
                        id = existingId
                    } else if var pending = pendingIdsForName[fr.name], !pending.isEmpty {
                        id = pending.removeFirst()
                        pendingIdsForName[fr.name] = pending
                    } else {
                        id = "call_\(fr.name)_0"
                    }
                    let respData = try? JSONSerialization.data(withJSONObject: fr.response.mapValues { $0.anyValue }, options: [.sortedKeys])
                    outputs.append(["type": "function_call_output", "call_id": id,
                                    "output": String(data: respData ?? Data(), encoding: .utf8) ?? "{}"])
                }
            }

            if hasInlineData {
                input.append(["role": role, "content": blocks])
            } else if !texts.isEmpty {
                input.append(["role": role, "content": texts.joined(separator: "\n")])
            } else if calls.isEmpty && outputs.isEmpty {
                input.append(["role": role, "content": ""])
            }
            input += calls
            input += outputs
        }

        var reasoning: [String: Any] = ["summary": "auto"]
        if let effort = request.reasoningEffort, !effort.isEmpty { reasoning["effort"] = effort }
        var body: [String: Any] = ["model": model, "input": input, "store": false, "stream": true, "reasoning": reasoning]
        if let text = request.systemInstruction?.parts.first?.text { body["instructions"] = text }
        if let key = request.cacheHints?.promptCacheKey, !key.isEmpty {
            body["prompt_cache_key"] = ConversationReader.utf8Prefix(key, maxBytes: 64)
        }
        // `strict` defaults to true on this endpoint, which refuses any schema with an optional property.
        let tools = (request.tools?.first?.functionDeclarations ?? []).map { fd -> [String: Any] in
            ["type": "function", "name": fd.name, "description": fd.description,
             "parameters": OpenAIClient.parameters(of: fd), "strict": false]
        }
        if !tools.isEmpty { body["tools"] = tools }

        let endpointUrl = endpoint(baseURL: baseURL)
        guard let url = URL(string: endpointUrl) else {
            throw APIError(message: "Invalid baseURL configuration: \(endpointUrl)")
        }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.addValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        urlRequest.addValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        LLMRequestPolicy.apply(to: &urlRequest)
        return urlRequest
    }

    static func streamContent(request: GeminiRequest, model: String, apiKey: String, baseURL: String = "",
                              session: URLSession = .shared) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        LLMStreaming.stream(provider: "OpenAI", mapper: OpenAIResponsesStreamMapper(), session: session, redacting: [apiKey]) {
            try makeURLRequest(request: request, model: model, apiKey: apiKey, baseURL: baseURL)
        }
    }
}

/// The Responses API's typed stream events, mapped to the same events the Chat Completions mapper
/// yields. Text streams as it comes; summaries are status-line text only; a function call is
/// emitted once its item is done, all of them at the end, as the Chat Completions mapper does.
struct OpenAIResponsesStreamMapper: StreamMapper {
    private var calls: [FunctionCall] = []
    private var finishReason: String?
    private var ended = false

    mutating func handle(_ sse: SSEEvent) throws -> [LLMStreamEvent] {
        let payload = sse.data.trimmingCharacters(in: .whitespacesAndNewlines)
        if payload.isEmpty || payload == "[DONE]" { return [] }
        guard let json = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any] else {
            throw APIError(message: "OpenAI stream: unexpected payload")
        }
        switch json["type"] as? String ?? sse.event ?? "" {
        case "response.output_text.delta":
            if let delta = json["delta"] as? String, !delta.isEmpty { return [.textDelta(delta)] }
        case "response.reasoning_summary_text.delta":
            if let delta = json["delta"] as? String, !delta.isEmpty { return [.thinkingText(delta)] }
        case "response.reasoning_summary_part.added":
            // Summaries come in parts; keep them apart in the status line.
            if (json["summary_index"] as? Int ?? 0) > 0 { return [.thinkingText("\n\n")] }
        case "response.output_item.done":
            if let item = json["item"] as? [String: Any], item["type"] as? String == "function_call",
               let name = item["name"] as? String {
                let args = try Self.decodeArguments(item["arguments"] as? String ?? "")
                calls.append(FunctionCall(name: name, args: args, id: item["call_id"] as? String ?? "call_\(name)_\(calls.count)"))
            }
        case "response.completed", "response.incomplete":
            let response = json["response"] as? [String: Any] ?? [:]
            if let reason = (response["incomplete_details"] as? [String: Any])?["reason"] as? String {
                finishReason = reason == "max_output_tokens" ? "length" : reason
            } else {
                finishReason = calls.isEmpty ? "stop" : "tool_calls"
            }
            var out: [LLMStreamEvent] = []
            if let usage = response["usage"] as? [String: Any] {
                out.append(.usage(UsageMetadata(
                    promptTokenCount: usage["input_tokens"] as? Int,
                    candidatesTokenCount: usage["output_tokens"] as? Int,
                    totalTokenCount: usage["total_tokens"] as? Int,
                    cacheReadTokens: (usage["input_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int,
                    cacheWriteTokens: nil)))
            }
            ended = true
            return out + endEvents()
        case "response.failed":
            let error = (json["response"] as? [String: Any])?["error"] as? [String: Any]
            throw APIError(message: "OpenAI: " + (error?["message"] as? String ?? "the response failed"), provider: "OpenAI")
        case "error":
            throw APIError(message: "OpenAI: " + (json["message"] as? String ?? "stream error"), provider: "OpenAI")
        default:
            break
        }
        return []
    }

    mutating func finish() throws -> [LLMStreamEvent] {
        ended ? [] : endEvents()
    }

    private mutating func endEvents() -> [LLMStreamEvent] {
        let out = calls.map(LLMStreamEvent.functionCall) + [.done(finishReason: finishReason)]
        calls = []
        return out
    }
}

/// #1043: a streamed call that the Responses route refuses goes to Chat Completions instead. Only a
/// 404, or a 400 that names a reasoning parameter (an unverified organization's `reasoning.summary`,
/// a model that takes no reasoning), counts; any other 400 is the request's own fault and surfaces
/// as it is. As in `OpenAIEffortFallback`, the route counts as refused, for that base URL and model
/// until Iris restarts, only when Chat Completions then answers; if it fails too, the first error is
/// thrown and nothing is remembered. Only a failure before the first event falls back.
enum OpenAIResponsesFallback {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var refused = Set<String>()

    static func key(baseURL: String, model: String) -> String { "\(baseURL)|\(model)" }

    static func isRefused(_ key: String) -> Bool { lock.withLock { refused.contains(key) } }

    static func isRefusal(_ error: Error) -> Bool {
        guard let api = error as? APIError, let status = api.statusCode else { return false }
        if status == 404 { return true }
        guard status == 400, let detail = api.detail,
              let json = (try? JSONSerialization.jsonObject(with: Data(detail.utf8))) as? [String: Any],
              let body = json["error"] as? [String: Any] else { return false }
        if let param = body["param"] as? String, param.hasPrefix("reasoning") { return true }
        return ["unsupported_parameter", "unsupported_value"].contains(body["code"] as? String ?? "")
    }

    static func stream(key: String,
                       responses: @escaping @Sendable () -> AsyncThrowingStream<LLMStreamEvent, Error>,
                       chat: @escaping @Sendable () -> AsyncThrowingStream<LLMStreamEvent, Error>)
        -> AsyncThrowingStream<LLMStreamEvent, Error> {
        if isRefused(key) { return chat() }
        return AsyncThrowingStream { continuation in
            let task = Task {
                var yielded = false
                do {
                    for try await event in responses() { yielded = true; continuation.yield(event) }
                    continuation.finish()
                    return
                } catch where !yielded && isRefusal(error) {
                    let first = error
                    var chatYielded = false
                    do {
                        for try await event in chat() {
                            if !chatYielded { chatYielded = true; lock.withLock { _ = refused.insert(key) } }
                            continuation.yield(event)
                        }
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: chatYielded ? error : first)
                    }
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
