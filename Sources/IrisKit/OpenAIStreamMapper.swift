import Foundation

/// OpenAI Chat Completions streaming (`"stream": true` + `stream_options.include_usage`).
/// `delta.content` streams; `delta.tool_calls[]` fragments accumulate per `index` and are
/// emitted in index order when the stream ends (`[DONE]` or end of input); the choices-less
/// usage chunk maps to `usage`; `reasoning_content` is kept as the thought signature so the
/// streamed turn round-trips like the non-streaming decoder's.
struct OpenAIStreamMapper: StreamMapper {
    private struct Call { var id: String?; var name: String?; var arguments = "" }
    private var calls: [Int: Call] = [:]
    private var finishReason: String?
    private var reasoning = ""
    private var ended = false
    /// The request went to a custom endpoint (`EndpointSpecialTokens`): the joiner comes back out of the reply's text,
    /// across deltas, and out of each call's arguments.
    private let restoresSpecialTokens: Bool
    private var restorer = EndpointSpecialTokens.StreamRestorer()

    init(restoresSpecialTokens: Bool = false) { self.restoresSpecialTokens = restoresSpecialTokens }

    mutating func handle(_ sse: SSEEvent) throws -> [LLMStreamEvent] {
        let payload = sse.data.trimmingCharacters(in: .whitespacesAndNewlines)
        if payload == "[DONE]" {
            ended = true
            return try endEvents()
        }
        guard let object = try? JSONSerialization.jsonObject(with: Data(payload.utf8)),
              let json = object as? [String: Any] else {
            throw APIError(message: "OpenAI stream: unexpected payload")
        }
        var out: [LLMStreamEvent] = []
        if let choice = (json["choices"] as? [[String: Any]])?.first {
            if let delta = choice["delta"] as? [String: Any] {
                if let text = delta["content"] as? String, !text.isEmpty {
                    let shown = restoresSpecialTokens ? restorer.take(text) : text
                    if !shown.isEmpty { out.append(.textDelta(shown)) }
                }
                if let r = delta["reasoning_content"] as? String {
                    reasoning += r
                    if !r.isEmpty { out.append(.thinkingText(r)) }
                }
                // #1020: Ollama and OpenRouter name the same stream `reasoning`. It is shown, not
                // kept: only `reasoning_content` round-trips as the thought signature. A server
                // that sends both in one delta says the same thing twice; show it once.
                if (delta["reasoning_content"] as? String ?? "").isEmpty, let r = delta["reasoning"] as? String, !r.isEmpty {
                    out.append(.thinkingText(r))
                }
                for fragment in delta["tool_calls"] as? [[String: Any]] ?? [] {
                    let index = fragment["index"] as? Int ?? 0
                    var call = calls[index] ?? Call()
                    if let id = fragment["id"] as? String { call.id = id }
                    if let function = fragment["function"] as? [String: Any] {
                        if let name = function["name"] as? String { call.name = name }
                        if let arguments = function["arguments"] as? String { call.arguments += arguments }
                    }
                    calls[index] = call
                }
            }
            if let reason = choice["finish_reason"] as? String { finishReason = reason }
        }
        if let usage = json["usage"] as? [String: Any] {
            let cacheRead = (usage["prompt_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int
            out.append(.usage(UsageMetadata(promptTokenCount: usage["prompt_tokens"] as? Int,
                                            candidatesTokenCount: usage["completion_tokens"] as? Int,
                                            totalTokenCount: usage["total_tokens"] as? Int,
                                            cacheReadTokens: cacheRead, cacheWriteTokens: nil)))
        }
        return out
    }

    mutating func finish() throws -> [LLMStreamEvent] {
        ended ? [] : try endEvents()
    }

    private mutating func endEvents() throws -> [LLMStreamEvent] {
        var out: [LLMStreamEvent] = []
        if restoresSpecialTokens {
            let rest = restorer.flush()
            if !rest.isEmpty { out.append(.textDelta(rest)) }
        }
        let signature = reasoning.isEmpty ? nil : reasoning
        for index in calls.keys.sorted() {
            guard let call = calls[index], let name = call.name else { continue }
            var args = try Self.decodeArguments(call.arguments)
            if restoresSpecialTokens { args = args.mapValues { EndpointSpecialTokens.restore($0) } }
            out.append(.functionCall(FunctionCall(name: name, args: args, id: call.id ?? "call_\(name)_\(index)",
                                                  thought_signature: signature, thoughtSignature: signature)))
        }
        calls = [:]
        if let signature { out.append(.thoughtSignature(signature)) }
        out.append(.done(finishReason: finishReason))
        return out
    }
}
