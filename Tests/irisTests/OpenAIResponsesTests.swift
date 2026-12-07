import Testing
import Foundation
@testable import IrisKit

/// #1043: reasoning summaries on api.openai.com through the Responses API. No live key: the stream
/// fixtures follow OpenAI's published Responses event shapes, and a live call is unverified.
@Suite("OpenAI Responses API reasoning summaries (#1043)", .timeLimit(.minutes(1)))
struct OpenAIResponsesTests {
    private let hello = GeminiRequest(contents: [Content(role: "user", parts: [Part(text: "hi")])], systemInstruction: nil, tools: nil)

    private static func body(of request: URLRequest) -> [String: Any] {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: buffer.count); if n <= 0 { break }; data.append(buffer, count: n) }
        }
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    private static func sse(_ events: [String]) -> Data {
        Data(events.map { json -> String in
            let type = (try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])?["type"] as? String ?? ""
            return "event: \(type)\ndata: \(json)\n\n"
        }.joined().utf8)
    }

    private static func ok(_ request: URLRequest, _ data: Data) -> (HTTPURLResponse, Data) {
        (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!, data)
    }

    private static func status(_ request: URLRequest, _ code: Int, _ body: String) -> (HTTPURLResponse, Data) {
        (HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
    }

    private static func collect(_ stream: AsyncThrowingStream<LLMStreamEvent, Error>) async throws -> [LLMStreamEvent] {
        var out: [LLMStreamEvent] = []
        for try await event in stream { out.append(event) }
        return out
    }

    private static func events(_ list: [LLMStreamEvent]) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        AsyncThrowingStream { c in for e in list { c.yield(e) }; c.finish() }
    }

    private static func failing(_ error: Error) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        AsyncThrowingStream { $0.finish(throwing: error) }
    }

    private static func http400(param: String?, code: String?, message: String = "x") -> APIError {
        var error: [String: Any] = ["message": message, "type": "invalid_request_error"]
        if let param { error["param"] = param }
        if let code { error["code"] = code }
        let data = try! JSONSerialization.data(withJSONObject: ["error": error])
        return APIError.http(provider: "OpenAI", statusCode: 400, body: data)
    }

    // MARK: routing

    @Test("only no base URL or api.openai.com's host takes the Responses route; DeepSeek and others never do")
    func appliesByHost() {
        for url in ["", "  ", "https://api.openai.com/v1", "https://API.openai.com/v1/", "https://api.openai.com/v1/chat/completions"] {
            #expect(OpenAIResponsesClient.applies(baseURL: url), "\(url)")
        }
        for url in ["https://api.deepseek.com", "https://api.deepseek.com/v1", "https://openrouter.ai/api/v1",
                    "http://localhost:11434/v1", "https://api.openai.com.evil.example/v1", "https://proxy.example/api.openai.com"] {
            #expect(!OpenAIResponsesClient.applies(baseURL: url), "\(url)")
        }
        #expect(OpenAIResponsesClient.endpoint(baseURL: "") == "https://api.openai.com/v1/responses")
        #expect(OpenAIResponsesClient.endpoint(baseURL: "https://api.openai.com/v1/") == "https://api.openai.com/v1/responses")
        #expect(OpenAIResponsesClient.endpoint(baseURL: "https://api.openai.com/v1/chat/completions") == "https://api.openai.com/v1/responses")
    }

    @Test("a call goes to Responses only with an effort set and not refused for that route and model")
    func routesOnlyWithEffort() {
        let model = "gpt-test-\(UUID().uuidString)"
        let key = OpenAIEffortFallback.key(baseURL: "", model: model, effort: "high")
        #expect(LLMClient.usesResponses(baseURL: "", effort: "high", effortKey: key, principal: .main))
        #expect(!LLMClient.usesResponses(baseURL: "", effort: nil, effortKey: "", principal: .main), "no effort: gpt-4o and the like stay on Chat Completions")
        #expect(!LLMClient.usesResponses(baseURL: "", effort: "", effortKey: "", principal: .main))
        #expect(!LLMClient.usesResponses(baseURL: "https://api.deepseek.com", effort: "high",
                                         effortKey: OpenAIEffortFallback.key(baseURL: "https://api.deepseek.com", model: model, effort: "high"),
                                         principal: .main))
        // Only a main turn: an evaluator's verdict is a tool call, and it keeps Chat Completions' parsing.
        for other in [Principal.subagent, .evaluator, .mcpGuest, .broker, .a2aPeer] {
            #expect(!LLMClient.usesResponses(baseURL: "", effort: "high", effortKey: key, principal: other), "\(other)")
        }
        #expect(!LLMClient.usesResponses(baseURL: "", effort: "high", effortKey: key, principal: nil), "no engine round")
    }

    @Test("an effort Chat Completions already refused keeps the call off Responses")
    func refusedEffortStaysOnChat() async throws {
        let model = "gpt-test-\(UUID().uuidString)"
        let key = OpenAIEffortFallback.key(baseURL: "", model: model, effort: "minimal")
        // Teach the effort fallback the refusal the way production does: a 400, then success without it.
        _ = try await OpenAIEffortFallback.run(key: key, effort: "minimal") { effort -> Int in
            if effort != nil { throw Self.http400(param: "reasoning_effort", code: "unsupported_value") }
            return 1
        }
        #expect(OpenAIEffortFallback.isRefused(key))
        #expect(!LLMClient.usesResponses(baseURL: "", effort: "minimal", effortKey: key, principal: .main))
    }

    @Test("a routed endpoint, even one at api.openai.com, and DeepSeek stay on Chat Completions")
    func routedEndpointsStayOnChat() async throws {
        let seen = LockedBox<[String]>([])
        let (session, remove) = MockURLProtocol.scopedSession { request in
            seen.withLock { $0.append(request.url?.absoluteString ?? "") }
            #expect(Self.body(of: request)["reasoning"] == nil && Self.body(of: request)["store"] == nil)
            return Self.ok(request, Data("data: {\"choices\":[{\"delta\":{\"content\":\"ok\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n".utf8))
        }
        defer { remove() }
        for base in ["https://api.openai.com/v1", "https://api.deepseek.com/v1"] {
            let route = ProviderRoute(providerId: "x", target: .endpoint(baseURL: base, apiKey: "test-key-not-real"), model: "m")
            let out = try await Self.collect(LLMClient(route: route, endpointSession: session).streamContent(request: hello, tier: .medium))
            #expect(out.contains(.textDelta("ok")))
        }
        #expect(seen.withLock { $0 } == ["https://api.openai.com/v1/chat/completions", "https://api.deepseek.com/v1/chat/completions"])
    }

    @Test("DeepSeek's Chat Completions request is byte-for-byte what it was, effort and reasoning_content included")
    func deepSeekBytesUnchanged() throws {
        var request = GeminiRequest(contents: [
            Content(role: "user", parts: [Part(text: "hi")]),
            Content(role: "model", parts: [Part(text: "a", functionCall: nil, functionResponse: nil, thought_signature: "r", thoughtSignature: "r")]),
        ], systemInstruction: Content(role: "system", parts: [Part(text: "sys")]), tools: [Tool(functionDeclarations: [
            FunctionDeclaration(name: "read_file", description: "d", parameters: Schema(type: "OBJECT", properties: ["path": Schema(type: "STRING")], required: ["path"]))])])
        request.reasoningEffort = "high"
        let urlRequest = try OpenAIClient.makeURLRequest(request: request, model: "deepseek-reasoner", apiKey: "k",
                                                         baseURL: "https://api.deepseek.com", stream: true)
        #expect(urlRequest.url?.absoluteString == "https://api.deepseek.com/chat/completions")
        let expected = #"{"messages":[{"content":"sys","role":"system"},{"content":"hi","role":"user"},{"content":"a","reasoning_content":"r","role":"assistant"}],"model":"deepseek-reasoner","reasoning_effort":"high","stream":true,"stream_options":{"include_usage":true},"tools":[{"function":{"description":"d","name":"read_file","parameters":{"properties":{"path":{"type":"string"}},"required":["path"],"type":"object"}},"type":"function"}]}"#
        #expect(String(data: urlRequest.httpBody ?? Data(), encoding: .utf8) == expected)
    }

    // MARK: request

    @Test("the request is stateless, asks for a summary with the effort, and declares non-strict flat tools")
    func requestShape() throws {
        var request = GeminiRequest(contents: hello.contents, systemInstruction: Content(role: "system", parts: [Part(text: "be brief")]),
                                    tools: [Tool(functionDeclarations: [FunctionDeclaration(name: "read_file", description: "reads",
                                                                                              parameters: Schema(type: "OBJECT", properties: ["path": Schema(type: "STRING")], required: ["path"]))])])
        request.reasoningEffort = "high"
        request.cacheHints = CacheHints(promptCacheKey: "conv-1")
        let urlRequest = try OpenAIResponsesClient.makeURLRequest(request: request, model: "gpt-5", apiKey: "k")
        #expect(urlRequest.url?.absoluteString == "https://api.openai.com/v1/responses")
        let body = Self.body(of: urlRequest)
        #expect(body["store"] as? Bool == false)
        #expect(body["stream"] as? Bool == true)
        #expect(body["instructions"] as? String == "be brief")
        #expect(body["prompt_cache_key"] as? String == "conv-1")
        #expect(body["include"] == nil, "no encrypted reasoning: nothing is replayed")
        let reasoning = try #require(body["reasoning"] as? [String: Any])
        #expect(reasoning["summary"] as? String == "auto" && reasoning["effort"] as? String == "high")
        let tool = try #require((body["tools"] as? [[String: Any]])?.first)
        #expect(tool["type"] as? String == "function" && tool["name"] as? String == "read_file" && tool["strict"] as? Bool == false)
        #expect((tool["parameters"] as? [String: Any])?["type"] as? String == "object")
        #expect(body["messages"] == nil && body["reasoning_effort"] == nil)
    }

    @Test("history maps to input items; an earlier reply's reasoning is never sent back")
    func historyItems() throws {
        let request = GeminiRequest(contents: [
            Content(role: "user", parts: [Part(text: "read it")]),
            Content(role: "model", parts: [
                Part(text: "sure", functionCall: nil, functionResponse: nil, thought_signature: "old reasoning", thoughtSignature: "old reasoning"),
                Part(text: nil, functionCall: FunctionCall(name: "read_file", args: ["path": .string("/a")], id: "call_1"), functionResponse: nil,
                     thought_signature: nil, thoughtSignature: nil),
            ]),
            Content(role: "user", parts: [Part(text: nil, functionCall: nil,
                                               functionResponse: FunctionResponse(name: "read_file", response: ["content": .string("A")], id: "call_1"),
                                               thought_signature: nil, thoughtSignature: nil)]),
        ], systemInstruction: nil, tools: nil)
        let urlRequest = try OpenAIResponsesClient.makeURLRequest(request: request, model: "gpt-5", apiKey: "k")
        let input = try #require(Self.body(of: urlRequest)["input"] as? [[String: Any]])
        #expect(input.count == 4)
        #expect(input[0]["role"] as? String == "user" && input[0]["content"] as? String == "read it")
        #expect(input[1]["role"] as? String == "assistant" && input[1]["content"] as? String == "sure")
        #expect(input[2]["type"] as? String == "function_call" && input[2]["call_id"] as? String == "call_1"
                && input[2]["name"] as? String == "read_file" && input[2]["arguments"] as? String == #"{"path":"\/a"}"#)
        #expect(input[3]["type"] as? String == "function_call_output" && input[3]["call_id"] as? String == "call_1"
                && input[3]["output"] as? String == #"{"content":"A"}"#)
        let wire = String(data: urlRequest.httpBody ?? Data(), encoding: .utf8) ?? ""
        #expect(!wire.contains("old reasoning") && !wire.contains("reasoning_content"))
    }

    @Test("no key, no request")
    func needsKey() {
        #expect(throws: URLError.self) { try OpenAIResponsesClient.makeURLRequest(request: hello, model: "m", apiKey: "") }
    }

    // MARK: stream

    @Test("summary deltas go to the status line, text to the reply, usage maps, and nothing is kept as a signature")
    func mapsSummaryAndText() throws {
        var mapper = OpenAIResponsesStreamMapper()
        var out: [LLMStreamEvent] = []
        for json in [
            #"{"type":"response.created","sequence_number":0,"response":{"id":"resp_1","status":"in_progress"}}"#,
            #"{"type":"response.output_item.added","sequence_number":1,"output_index":0,"item":{"id":"rs_1","type":"reasoning","summary":[]}}"#,
            #"{"type":"response.reasoning_summary_part.added","sequence_number":2,"item_id":"rs_1","output_index":0,"summary_index":0,"part":{"type":"summary_text","text":""}}"#,
            #"{"type":"response.reasoning_summary_text.delta","sequence_number":3,"item_id":"rs_1","output_index":0,"summary_index":0,"delta":"**Planning** the reply"}"#,
            #"{"type":"response.reasoning_summary_part.added","sequence_number":4,"item_id":"rs_1","output_index":0,"summary_index":1,"part":{"type":"summary_text","text":""}}"#,
            #"{"type":"response.reasoning_summary_text.delta","sequence_number":5,"item_id":"rs_1","output_index":0,"summary_index":1,"delta":"Checking"}"#,
            #"{"type":"response.reasoning_summary_text.done","sequence_number":6,"item_id":"rs_1","output_index":0,"summary_index":1,"text":"Checking"}"#,
            #"{"type":"response.output_text.delta","sequence_number":7,"item_id":"msg_1","output_index":1,"content_index":0,"delta":"Hel"}"#,
            #"{"type":"response.output_text.delta","sequence_number":8,"item_id":"msg_1","output_index":1,"content_index":0,"delta":"lo"}"#,
            #"{"type":"response.output_text.done","sequence_number":9,"item_id":"msg_1","output_index":1,"content_index":0,"text":"Hello"}"#,
            #"{"type":"response.completed","sequence_number":10,"response":{"id":"resp_1","status":"completed","usage":{"input_tokens":120,"input_tokens_details":{"cached_tokens":64},"output_tokens":40,"output_tokens_details":{"reasoning_tokens":30},"total_tokens":160}}}"#,
        ] { out += try mapper.handle(SSEEvent(event: nil, data: json)) }
        out += try mapper.finish()
        #expect(out == [
            .thinkingText("**Planning** the reply"), .thinkingText("\n\n"), .thinkingText("Checking"),
            .textDelta("Hel"), .textDelta("lo"),
            .usage(UsageMetadata(promptTokenCount: 120, candidatesTokenCount: 40, totalTokenCount: 160, cacheReadTokens: 64, cacheWriteTokens: nil)),
            .done(finishReason: "stop"),
        ])
    }

    @Test("a streamed tool call arrives whole at the end with its call_id; a cut-off reply says length")
    func mapsToolCallAndIncomplete() throws {
        var mapper = OpenAIResponsesStreamMapper()
        var out: [LLMStreamEvent] = []
        for json in [
            #"{"type":"response.output_item.added","sequence_number":1,"output_index":0,"item":{"id":"fc_1","type":"function_call","call_id":"call_abc","name":"read_file","arguments":""}}"#,
            #"{"type":"response.function_call_arguments.delta","sequence_number":2,"item_id":"fc_1","output_index":0,"delta":"{\"path\":"}"#,
            #"{"type":"response.function_call_arguments.delta","sequence_number":3,"item_id":"fc_1","output_index":0,"delta":"\"/a\"}"}"#,
            #"{"type":"response.function_call_arguments.done","sequence_number":4,"item_id":"fc_1","output_index":0,"arguments":"{\"path\":\"/a\"}"}"#,
            #"{"type":"response.output_item.done","sequence_number":5,"output_index":0,"item":{"id":"fc_1","type":"function_call","status":"completed","call_id":"call_abc","name":"read_file","arguments":"{\"path\":\"/a\"}"}}"#,
        ] { out += try mapper.handle(SSEEvent(event: nil, data: json)) }
        #expect(out.isEmpty, "nothing is dispatched before the response ends")
        out += try mapper.handle(SSEEvent(event: nil, data: #"{"type":"response.completed","sequence_number":6,"response":{"status":"completed"}}"#))
        guard case .functionCall(let call)? = out.first else { Issue.record("no call: \(out)"); return }
        #expect(call.name == "read_file" && call.id == "call_abc" && call.args == ["path": .string("/a")] && call.thought_signature == nil)
        #expect(out.last == .done(finishReason: "tool_calls"))

        var cut = OpenAIResponsesStreamMapper()
        let end = try cut.handle(SSEEvent(event: nil, data: #"{"type":"response.incomplete","response":{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"}}}"#))
        #expect(end == [.done(finishReason: "length")])
        #expect(GeminiResponse.outputLimitReasons.contains("length"))
    }

    @Test("a failed response and a stream error throw with the provider's message")
    func streamErrors() {
        var a = OpenAIResponsesStreamMapper()
        #expect(throws: APIError.self) {
            _ = try a.handle(SSEEvent(event: nil, data: #"{"type":"response.failed","response":{"status":"failed","error":{"code":"server_error","message":"boom"}}}"#))
        }
        var b = OpenAIResponsesStreamMapper()
        do {
            _ = try b.handle(SSEEvent(event: nil, data: #"{"type":"error","code":"rate_limit_exceeded","message":"slow down","param":null}"#))
            Issue.record("must throw")
        } catch { #expect(error.localizedDescription.contains("slow down")) }
    }

    @Test("end to end over HTTP: a tool round, then the stateless follow-up carries function_call_output")
    func toolRoundOverHTTP() async throws {
        let bodies = LockedBox<[[String: Any]]>([])
        let (session, remove) = MockURLProtocol.scopedSession { request in
            let body = Self.body(of: request)
            bodies.withLock { $0.append(body) }
            #expect(request.url?.absoluteString == "https://api.openai.com/v1/responses")
            let input = body["input"] as? [[String: Any]] ?? []
            if input.contains(where: { $0["type"] as? String == "function_call_output" }) {
                return Self.ok(request, Self.sse([
                    #"{"type":"response.reasoning_summary_text.delta","item_id":"rs_2","output_index":0,"summary_index":0,"delta":"Read it"}"#,
                    #"{"type":"response.output_text.delta","item_id":"msg_2","output_index":1,"content_index":0,"delta":"It says A."}"#,
                    #"{"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":50,"output_tokens":5,"total_tokens":55}}}"#,
                ]))
            }
            return Self.ok(request, Self.sse([
                #"{"type":"response.reasoning_summary_text.delta","item_id":"rs_1","output_index":0,"summary_index":0,"delta":"Need the file"}"#,
                #"{"type":"response.output_item.done","output_index":1,"item":{"id":"fc_1","type":"function_call","status":"completed","call_id":"call_xyz","name":"read_file","arguments":"{\"path\":\"/a\"}"}}"#,
                #"{"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":40,"output_tokens":9,"total_tokens":49}}}"#,
            ]))
        }
        defer { remove() }
        var first = hello; first.reasoningEffort = "medium"
        let round1 = try await Self.collect(OpenAIResponsesClient.streamContent(request: first, model: "gpt-5", apiKey: "k", session: session))
        #expect(round1.first == .thinkingText("Need the file"))
        guard let call = round1.compactMap({ if case .functionCall(let c) = $0 { c } else { nil } }).first else {
            Issue.record("no call: \(round1)"); return
        }
        #expect(call.id == "call_xyz")

        var second = first
        second.contents += [
            Content(role: "model", parts: [Part(text: nil, functionCall: call, functionResponse: nil, thought_signature: nil, thoughtSignature: nil)]),
            Content(role: "user", parts: [Part(text: nil, functionCall: nil,
                                               functionResponse: FunctionResponse(name: "read_file", response: ["content": .string("A")], id: call.id),
                                               thought_signature: nil, thoughtSignature: nil)]),
        ]
        let round2 = try await Self.collect(OpenAIResponsesClient.streamContent(request: second, model: "gpt-5", apiKey: "k", session: session))
        #expect(round2.contains(.textDelta("It says A.")) && round2.last == .done(finishReason: "stop"))
        let sent = try #require(bodies.withLock { $0.last }?["input"] as? [[String: Any]])
        #expect(sent.contains { $0["type"] as? String == "function_call" && $0["call_id"] as? String == "call_xyz" })
        #expect(sent.contains { $0["type"] as? String == "function_call_output" && $0["call_id"] as? String == "call_xyz" })
        #expect(bodies.withLock { $0 }.allSatisfy { $0["store"] as? Bool == false })
    }

    // MARK: fallback

    @Test("only a 404 or a reasoning 400 counts as the route refusing; a context-length or schema 400 does not")
    func refusalClassifier() {
        #expect(OpenAIResponsesFallback.isRefusal(Self.http400(param: "reasoning.summary", code: "unsupported_value",
                                                               message: "Your organization must be verified to generate reasoning summaries.")))
        #expect(OpenAIResponsesFallback.isRefusal(Self.http400(param: "reasoning.effort", code: nil)))
        #expect(OpenAIResponsesFallback.isRefusal(Self.http400(param: "include", code: "unsupported_parameter")))
        #expect(OpenAIResponsesFallback.isRefusal(APIError.http(provider: "OpenAI", statusCode: 404, body: Data("{}".utf8))))
        #expect(!OpenAIResponsesFallback.isRefusal(Self.http400(param: "input", code: "context_length_exceeded")))
        #expect(!OpenAIResponsesFallback.isRefusal(Self.http400(param: "tools[0].parameters", code: "invalid_function_parameters")))
        #expect(!OpenAIResponsesFallback.isRefusal(Self.http400(param: nil, code: nil)))
        #expect(!OpenAIResponsesFallback.isRefusal(APIError.http(provider: "OpenAI", statusCode: 400, body: Data("not json".utf8))))
        #expect(!OpenAIResponsesFallback.isRefusal(APIError.http(provider: "OpenAI", statusCode: 429, body: Data("{}".utf8))))
        #expect(!OpenAIResponsesFallback.isRefusal(URLError(.timedOut)))
    }

    @Test("an unverified organization's reasoning.summary 400 falls back to Chat Completions and is remembered")
    func summaryRefusalRemembered() async throws {
        let key = OpenAIResponsesFallback.key(baseURL: "", model: UUID().uuidString)
        let (session, remove) = MockURLProtocol.scopedSession { request in
            Self.status(request, 400, #"{"error":{"message":"Your organization must be verified to generate reasoning summaries.","type":"invalid_request_error","param":"reasoning.summary","code":"unsupported_value"}}"#)
        }
        defer { remove() }
        let responsesCalls = LockedBox(0)
        let out = try await Self.collect(OpenAIResponsesFallback.stream(key: key, responses: {
            responsesCalls.withLock { $0 += 1 }
            return OpenAIResponsesClient.streamContent(request: hello, model: "gpt-5", apiKey: "k", session: session)
        }, chat: { Self.events([.textDelta("from chat"), .done(finishReason: "stop")]) }))
        #expect(out == [.textDelta("from chat"), .done(finishReason: "stop")])
        #expect(OpenAIResponsesFallback.isRefused(key))
        // The next call goes straight to Chat Completions.
        _ = try await Self.collect(OpenAIResponsesFallback.stream(key: key, responses: {
            responsesCalls.withLock { $0 += 1 }
            return Self.failing(URLError(.badURL))
        }, chat: { Self.events([.done(finishReason: "stop")]) }))
        #expect(responsesCalls.withLock { $0 } == 1)
    }

    @Test("a context-length 400 surfaces as it is: no Chat Completions retry, nothing remembered")
    func contextLengthNotRemembered() async {
        let key = OpenAIResponsesFallback.key(baseURL: "", model: UUID().uuidString)
        let chatCalls = LockedBox(0)
        do {
            _ = try await Self.collect(OpenAIResponsesFallback.stream(key: key, responses: {
                Self.failing(Self.http400(param: "input", code: "context_length_exceeded", message: "Your input exceeds the context window"))
            }, chat: { chatCalls.withLock { $0 += 1 }; return Self.events([.done(finishReason: "stop")]) }))
            Issue.record("must throw")
        } catch {
            #expect(error.localizedDescription.contains("context window"))
        }
        #expect(chatCalls.withLock { $0 } == 0)
        #expect(!OpenAIResponsesFallback.isRefused(key))
    }

    @Test("when Chat Completions fails too, the Responses error is thrown and nothing is remembered")
    func bothFail() async {
        let key = OpenAIResponsesFallback.key(baseURL: "", model: UUID().uuidString)
        do {
            _ = try await Self.collect(OpenAIResponsesFallback.stream(key: key, responses: {
                Self.failing(APIError.http(provider: "OpenAI", statusCode: 404, body: Data(#"{"error":{"message":"no such model"}}"#.utf8)))
            }, chat: { Self.failing(APIError(message: "chat down", statusCode: 503)) }))
            Issue.record("must throw")
        } catch {
            #expect(error.localizedDescription.contains("no such model"))
        }
        #expect(!OpenAIResponsesFallback.isRefused(key))
    }

    @Test("a failure after the first event does not fall back")
    func midStreamNoFallback() async {
        let key = OpenAIResponsesFallback.key(baseURL: "", model: UUID().uuidString)
        let chatCalls = LockedBox(0)
        var got: [LLMStreamEvent] = []
        do {
            for try await e in OpenAIResponsesFallback.stream(key: key, responses: {
                AsyncThrowingStream { c in
                    c.yield(.thinkingText("t"))
                    c.finish(throwing: APIError.http(provider: "OpenAI", statusCode: 404, body: Data("{}".utf8)))
                }
            }, chat: { chatCalls.withLock { $0 += 1 }; return Self.events([]) }) { got.append(e) }
            Issue.record("must throw")
        } catch {}
        #expect(got == [.thinkingText("t")] && chatCalls.withLock { $0 } == 0 && !OpenAIResponsesFallback.isRefused(key))
    }

    // MARK: the provider's streamed call

    private static let chatOK = Data("data: {\"choices\":[{\"delta\":{\"content\":\"chat\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n".utf8)
    private static let responsesOK = sse([
        #"{"type":"response.reasoning_summary_text.delta","item_id":"rs_1","output_index":0,"summary_index":0,"delta":"thinking"}"#,
        #"{"type":"response.output_text.delta","item_id":"msg_1","output_index":1,"content_index":0,"delta":"responses"}"#,
        #"{"type":"response.completed","response":{"status":"completed"}}"#,
    ])

    /// Every URL the call asked for, and its events or error.
    private func run(effort: String?, baseURL: String, model: String = "gpt-test-\(UUID().uuidString)", principal: Principal? = .main,
                     responses: @escaping (URLRequest) -> (HTTPURLResponse, Data) = { Self.ok($0, Self.responsesOK) })
        async -> (urls: [String], events: [LLMStreamEvent], error: Error?) {
        let urls = LockedBox<[String]>([])
        let (session, remove) = MockURLProtocol.scopedSession { request in
            urls.withLock { $0.append(request.url?.absoluteString ?? "") }
            return request.url?.path.hasSuffix("/responses") == true ? responses(request) : Self.ok(request, Self.chatOK)
        }
        defer { remove() }
        var request = hello; request.reasoningEffort = effort; request.principal = principal
        do {
            let events = try await Self.collect(LLMClient.openAIStream(request: request, model: model, apiKey: "k", baseURL: baseURL, session: session))
            return (urls.withLock { $0 }, events, nil)
        } catch {
            return (urls.withLock { $0 }, [], error)
        }
    }

    @Test("with an effort on api.openai.com the call streams the summary from Responses")
    func providerUsesResponses() async {
        for base in ["", "https://api.openai.com/v1"] {
            let r = await run(effort: "high", baseURL: base)
            #expect(r.urls == ["https://api.openai.com/v1/responses"], "\(base)")
            #expect(r.events.contains(.thinkingText("thinking")) && r.events.contains(.textDelta("responses")))
        }
    }

    @Test("with no effort, or on DeepSeek, the call is Chat Completions exactly as before")
    func providerStaysOnChat() async {
        let none = await run(effort: nil, baseURL: "")
        #expect(none.urls == ["https://api.openai.com/v1/chat/completions"] && none.events.contains(.textDelta("chat")))
        let deepseek = await run(effort: "high", baseURL: "https://api.deepseek.com")
        #expect(deepseek.urls == ["https://api.deepseek.com/chat/completions"] && deepseek.events.contains(.textDelta("chat")))
    }

    @Test("a reasoning 400 from Responses retries on Chat Completions, and the next call goes there directly")
    func providerFallsBackAndRemembers() async {
        let model = "gpt-test-\(UUID().uuidString)"
        let refuse: (URLRequest) -> (HTTPURLResponse, Data) = {
            Self.status($0, 400, #"{"error":{"message":"Your organization must be verified to generate reasoning summaries.","type":"invalid_request_error","param":"reasoning.summary","code":"unsupported_value"}}"#)
        }
        let first = await run(effort: "high", baseURL: "", model: model, responses: refuse)
        #expect(first.urls == ["https://api.openai.com/v1/responses", "https://api.openai.com/v1/chat/completions"])
        #expect(first.error == nil && first.events.contains(.textDelta("chat")))
        let second = await run(effort: "high", baseURL: "", model: model, responses: refuse)
        #expect(second.urls == ["https://api.openai.com/v1/chat/completions"])
    }

    @Test("an evaluator's or a subagent's round on api.openai.com with an effort is Chat Completions, byte for byte")
    func nonMainStaysOnChatBytes() async throws {
        let raw = LockedBox<[(String, Data)]>([])
        let (session, remove) = MockURLProtocol.scopedSession { request in
            var data = request.httpBody ?? Data()
            if data.isEmpty, let stream = request.httpBodyStream {
                stream.open(); defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: buffer.count); if n <= 0 { break }; data.append(buffer, count: n) }
            }
            raw.withLock { $0.append((request.url?.absoluteString ?? "", data)) }
            return Self.ok(request, Self.chatOK)
        }
        defer { remove() }
        for principal in [Principal.evaluator, .subagent] {
            raw.withLock { $0 = [] }
            var request = GeminiRequest(contents: hello.contents, systemInstruction: nil, tools: [Tool(functionDeclarations: [
                FunctionDeclaration(name: "submit_evaluation", description: "d", parameters: Schema(type: "OBJECT", properties: ["v": Schema(type: "STRING")]))])])
            request.reasoningEffort = "high"; request.principal = principal
            let model = "gpt-test-\(UUID().uuidString)"
            _ = try await Self.collect(LLMClient.openAIStream(request: request, model: model, apiKey: "k", baseURL: "", session: session))
            let sent = try #require(raw.withLock { $0 }.first)
            #expect(raw.withLock { $0 }.count == 1)
            #expect(sent.0 == "https://api.openai.com/v1/chat/completions", "\(principal)")
            let expected = try OpenAIClient.makeURLRequest(request: request, model: model, apiKey: "k", stream: true)
            #expect(sent.1 == expected.httpBody, "the bytes a Chat Completions round has always sent")
            #expect(String(data: sent.1, encoding: .utf8)?.contains(#""reasoning_effort":"high""#) == true)
        }
    }

    @Test("a context-length 400 from Responses is the call's error: one request, no retry")
    func providerSurfacesOtherFour00() async {
        let r = await run(effort: "high", baseURL: "") {
            Self.status($0, 400, #"{"error":{"message":"Your input exceeds the context window of this model.","type":"invalid_request_error","param":"input","code":"context_length_exceeded"}}"#)
        }
        #expect(r.urls == ["https://api.openai.com/v1/responses"])
        #expect((r.error as? APIError)?.statusCode == 400)
    }
}

/// #1043 ruling: the engine stamps its own principal on each streamed round, so only a `.main` turn can
/// reach the Responses route; an evaluator's grading round never does.
@MainActor
@Suite("OpenAI Responses route follows the engine's principal (#1043)", .timeLimit(.minutes(1)))
struct OpenAIResponsesPrincipalTests {
    private final class Recorder: LLMClientProtocol, @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [GeminiRequest] = []
        var supportsStreaming: Bool { true }
        var requests: [GeminiRequest] { lock.withLock { seen } }
        func generateContent(request: GeminiRequest, tier: ModelTier) async throws -> GeminiResponse {
            GeminiResponse(candidates: nil, usageMetadata: nil)
        }
        func streamContent(request: GeminiRequest, tier: ModelTier) -> AsyncThrowingStream<LLMStreamEvent, Error> {
            lock.withLock { seen.append(request) }
            return AsyncThrowingStream { c in c.yield(.textDelta("ok")); c.yield(.done(finishReason: "stop")); c.finish() }
        }
    }

    @Test("an evaluator's streamed round is stamped .evaluator, a main turn's .main, and only .main routes to Responses")
    func stampsPrincipal() async throws {
        for principal in [Principal.main, .evaluator, .subagent] {
            let app = AppState(store: try ConversationStore.inMemory(), createIfEmpty: false, emitLaunchNotices: false)
            let recorder = Recorder()
            let engine = IrisEngine(state: app, tier: .hard, principal: principal, client: recorder)
            let id = app.createNewConversation(select: true)
            let streamer = await engine.makeStreamer(conversationId: id)
            let request = GeminiRequest(contents: [Content(role: "user", parts: [Part(text: "grade")])], systemInstruction: nil, tools: nil)
            _ = try await value(of: Task { () async throws -> Bool in
                _ = try await engine.consumeModelStream(request: request, streamed: true, streamer: streamer, conversationId: id)
                return true
            }, within: 10)
            let sent = try #require(recorder.requests.first)
            #expect(sent.principal == principal)
            let key = OpenAIEffortFallback.key(baseURL: "", model: "gpt-test-\(UUID().uuidString)", effort: "high")
            #expect(LLMClient.usesResponses(baseURL: "", effort: "high", effortKey: key, principal: sent.principal) == (principal == .main),
                    "\(principal)")
        }
    }
}
