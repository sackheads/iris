import Testing
import Foundation
@testable import IrisKit

@Suite("AnthropicCapabilities and the binding beta (#314)")
struct AnthropicCapabilitiesTests {
    static let vertex = AnthropicTransport.vertex(project: "iris-test-project", location: "global", accessToken: "t")
    static let direct = AnthropicTransport.direct(apiKey: "k", baseURL: "")

    private func header(_ model: String, _ transport: AnthropicTransport) throws -> String? {
        let r = GeminiRequest(contents: [Content(role: "user", parts: [Part(text: "hi")])], systemInstruction: nil, tools: nil)
        return try AnthropicClient.makeURLRequest(request: r, model: model, transport: transport, stream: true)
            .value(forHTTPHeaderField: "anthropic-beta")
    }

    @Test("the binding beta is known for exactly three models, under any date spelling",
          arguments: ["claude-opus-5-5", "claude-fable-5-1", "claude-sonnet-5-5",
                      "claude-opus-5-5-20261001", "claude-opus-5-5@20261001"])
    func checkModels(model: String) {
        #expect(AnthropicCapabilities.takesBindingBeta(model: model, transport: Self.direct))
    }

    @Test("everything else is not known to take the beta",
          arguments: ["claude-sonnet-5", "claude-fable-5", "claude-opus-5", "claude-mythos-5-1",
                      "claude-haiku-4-5-20251001", "claude-made-up-9", ""])
    func nonCheckModels(model: String) {
        #expect(!AnthropicCapabilities.takesBindingBeta(model: model, transport: Self.direct))
    }

    @Test("Haiku 5.5 and Fable 5.2 get the header on Anthropic's API only: probed there, not on Vertex (#1597)",
          arguments: ["claude-haiku-5-5", "claude-fable-5-2", "claude-haiku-5-5-20261201", "claude-fable-5-2@20261201"])
    func apiOnlyModels(model: String) throws {
        #expect(try header(model, Self.direct) == AnthropicCapabilities.bindingBeta, Comment(rawValue: model))
        #expect(try header(model, Self.vertex) == nil, Comment(rawValue: model))
        #expect(!AnthropicCapabilities.takesBindingBeta(model: model, transport: .direct(apiKey: "k", baseURL: "https://gateway.example")),
                Comment(rawValue: model))
    }

    @Test("on Vertex an API-probed model is sent no thinking object and no effort, as before its row; on the API it gets both (dev-1's review)",
          arguments: ["claude-haiku-5-5", "claude-fable-5-2@20261201"])
    func apiProbedOnVertex(model: String) throws {
        var request = GeminiRequest(contents: [Content(role: "user", parts: [Part(text: "hi")])], systemInstruction: nil, tools: nil)
        request.reasoningEffort = "high"
        func body(_ transport: AnthropicTransport) throws -> String {
            let req = try AnthropicClient.makeURLRequest(request: request, model: model, transport: transport, stream: false)
            return String(decoding: try #require(req.httpBody), as: UTF8.self)
        }
        let vertex = try body(Self.vertex)
        #expect(!vertex.contains("\"thinking\"") && !vertex.contains("output_config"), "\(vertex)")
        let direct = try body(Self.direct)
        #expect(direct.contains("\"display\":\"summarized\"") && direct.contains("\"effort\":\"high\""), "\(direct)")
        #expect(AnthropicCapabilities.unprobedOnRoute(model: model, transport: Self.vertex))
        #expect(!AnthropicCapabilities.unprobedOnRoute(model: model, transport: Self.direct))
    }

    @Test("a Vertex-probed model keeps its thinking object and effort on Vertex")
    func vertexProbedKeepsThinking() throws {
        var request = GeminiRequest(contents: [Content(role: "user", parts: [Part(text: "hi")])], systemInstruction: nil, tools: nil)
        request.reasoningEffort = "high"
        let req = try AnthropicClient.makeURLRequest(request: request, model: "claude-sonnet-5-5", transport: Self.vertex, stream: false)
        let body = String(decoding: try #require(req.httpBody), as: UTF8.self)
        #expect(body.contains("\"display\":\"summarized\"") && body.contains("\"effort\":\"high\""), "\(body)")
    }

    @Test("Opus 5.5 and Fable 5.1 get the header on both routes")
    func headerWhereProbed() throws {
        for model in ["claude-opus-5-5", "claude-fable-5-1"] {
            #expect(try header(model, Self.direct) == "thinking-binding-controls-2026-08-01", Comment(rawValue: model))
            #expect(try header(model, Self.vertex) == AnthropicCapabilities.bindingBeta, Comment(rawValue: model))
        }
    }

    @Test("Sonnet 5.5 gets the header on both routes (Vertex probe; the API follows it)")
    func sonnet55Header() throws {
        #expect(try header("claude-sonnet-5-5", Self.direct) == AnthropicCapabilities.bindingBeta)
        #expect(try header("claude-sonnet-5-5", Self.vertex) == AnthropicCapabilities.bindingBeta)
    }

    @Test("no beta header reaches an unknown id or a model without the check")
    func noHeaderElsewhere() throws {
        for model in ["claude-made-up-9", "claude-sonnet-5", "claude-haiku-4-5-20251001"] {
            #expect(try header(model, Self.direct) == nil, Comment(rawValue: model))
            #expect(try header(model, Self.vertex) == nil, Comment(rawValue: model))
        }
    }

    @Test("a custom base URL gets no binding beta, even for a probed model: a gateway may 400 on it")
    func noHeaderOnCustomBaseURL() throws {
        let custom = AnthropicTransport.direct(apiKey: "k", baseURL: "https://proxy.example")
        for model in ["claude-opus-5-5", "claude-fable-5-1", "claude-sonnet-5-5"] {
            #expect(try header(model, custom) == nil, Comment(rawValue: model))
            #expect(!AnthropicCapabilities.takesBindingBeta(model: model, transport: custom), Comment(rawValue: model))
        }
    }

    @Test("the default direct route and Vertex are unaffected by the custom-base-URL check")
    func headerStillSentOnDefaultRoutes() throws {
        #expect(try header("claude-opus-5-5", Self.direct) == AnthropicCapabilities.bindingBeta)
        #expect(try header("claude-opus-5-5", Self.vertex) == AnthropicCapabilities.bindingBeta)
    }

    @Test("the header adds no block_binding to the body: the thinking object is the display's alone (#1018)")
    func bodyUnchanged() throws {
        let r = GeminiRequest(contents: [Content(role: "user", parts: [Part(text: "hi")])], systemInstruction: nil, tools: nil)
        let body = String(decoding: try AnthropicClient.makeURLRequest(request: r, model: "claude-opus-5-5",
                                                                       transport: Self.direct, stream: true).httpBody ?? Data(),
                          as: UTF8.self)
        #expect(body.contains("\"display\":\"summarized\""), "the default request asks for the thinking summary")
        #expect(!body.contains("block_binding"))
    }

    @Test("an existing anthropic-beta header is merged into, not replaced")
    func mergesExistingBetaHeader() throws {
        let r = GeminiRequest(contents: [Content(role: "user", parts: [Part(text: "hi")])], systemInstruction: nil, tools: nil)
        var req = try AnthropicClient.makeURLRequest(request: r, model: "claude-sonnet-5", transport: Self.direct, stream: true)
        req.addValue("other-beta-2026-01-01", forHTTPHeaderField: "anthropic-beta")
        req.addValue(AnthropicCapabilities.bindingBeta, forHTTPHeaderField: "anthropic-beta")
        #expect(req.value(forHTTPHeaderField: "anthropic-beta") == "other-beta-2026-01-01,\(AnthropicCapabilities.bindingBeta)")
    }
}

/// Claude Opus 5.6 and Sonnet 5.6 (2026-12-21), probed on Anthropic's API only (2026-12-22, Brian's key): there they get
/// the binding beta, adaptive thinking with the summarized display and any of the five efforts; on Vertex, which wasn't
/// probed, none of the three, as `apiProbedModels` does for Haiku 5.5. The docs answer 400 to `disabled` and to `enabled`
/// on both, so neither is ever sent, on either route.
@Suite("Claude 5.6: its API-probed rows apply on the API, and Vertex gets nothing new")
struct Claude56UnprobedTests {
    @Test("on the API: the beta, adaptive thinking with the summary, and the effort; on Vertex none of them; never disabled",
          arguments: ["claude-opus-5-6", "claude-sonnet-5-6", "claude-opus-5-6@20261221"])
    func apiOnlyRows(model: String) throws {
        var request = GeminiRequest(contents: [Content(role: "user", parts: [Part(text: "hi")])], systemInstruction: nil, tools: nil)
        request.reasoningEffort = "xhigh"
        func sent(_ transport: AnthropicTransport) throws -> (beta: String?, body: String) {
            let req = try AnthropicClient.makeURLRequest(request: request, model: model, transport: transport, stream: true)
            return (req.value(forHTTPHeaderField: "anthropic-beta"), String(decoding: try #require(req.httpBody), as: UTF8.self))
        }
        let api = try sent(AnthropicCapabilitiesTests.direct)
        #expect(api.beta == AnthropicCapabilities.bindingBeta, Comment(rawValue: model))
        #expect(api.body.contains("\"adaptive\"") && api.body.contains("\"display\":\"summarized\"")
                && api.body.contains("\"effort\":\"xhigh\""), "\(model): \(api.body)")
        let vertex = try sent(AnthropicCapabilitiesTests.vertex)
        #expect(vertex.beta == nil, Comment(rawValue: model))
        #expect(!vertex.body.contains("\"thinking\"") && !vertex.body.contains("output_config"), "\(model): \(vertex.body)")
        for body in [api.body, vertex.body] {
            #expect(!body.contains("disabled") && !body.contains("\"enabled\""), "\(model): \(body)")
        }
        #expect(AnthropicCapabilities.effortLevels(model: model) == AnthropicCapabilities.effortScale)
        #expect(AnthropicCapabilities.effortHelp(model: model)?.contains("which is medium on this model") == true)
        #expect(AnthropicClient.maxTokensByModel[AnthropicClient.maxTokensKey(model)] == 32_000)
    }

    @Test("the Claude API's retention 400 says what to do, with the provider's words kept")
    func retention400() {
        let body = Data(#"{"type":"error","error":{"type":"invalid_request_error","message":"In order to access this model, your organization or workspace must have data retention enabled."}}"#.utf8)
        let raw = APIError.http(provider: "Anthropic", statusCode: 400, body: body)
        let plain = AnthropicClient.explained(raw, model: "claude-opus-5-6") as? APIError
        #expect(plain?.message == "Claude Opus 5.6 needs 30-day data retention on this API account; choose another model for this tier (for example claude-opus-5-5) in Settings.")
        #expect(plain?.statusCode == 400)
        let detail: String? = plain?.detail
        #expect(detail?.contains("must have data retention enabled") == true)
    }

    /// The docs give only the status and that "the error message includes `requires data sharing`"; this body is a
    /// stand-in shaped like Google's errors around those words.
    @Test("Google Cloud's data-sharing 403 says what to do")
    func dataSharing403() {
        let body = Data(#"{"error":{"code":403,"message":"Claude Opus 5.6 requires data sharing to be enabled for this project.","status":"PERMISSION_DENIED"}}"#.utf8)
        let raw = APIError.http(provider: "Anthropic (Vertex AI)", statusCode: 403, body: body)
        let plain = AnthropicClient.explained(raw, model: "claude-opus-5-6@20261221") as? APIError
        #expect(plain?.message == "Claude Opus 5.6 on Google Cloud needs data sharing turned on for this project (see Anthropic's Opus 5.6 notes); or choose another model for this tier in Settings.")
        #expect(plain?.statusCode == 403)
    }

    @Test("any other error is left as it was")
    func othersUntouched() {
        let other = APIError.http(provider: "Anthropic", statusCode: 400,
                                  body: Data(#"{"type":"error","error":{"type":"invalid_request_error","message":"max_tokens: too large"}}"#.utf8))
        #expect(AnthropicClient.explained(other, model: "claude-opus-5-6") as? APIError == other)
        let forbidden = APIError.http(provider: "Anthropic (Vertex AI)", statusCode: 403, body: Data(#"{"error":{"message":"Permission denied"}}"#.utf8))
        #expect(AnthropicClient.explained(forbidden, model: "claude-opus-5-6") as? APIError == forbidden)
        // The same retention words at another status aren't this error.
        let wrongStatus = APIError.http(provider: "Anthropic", statusCode: 500,
                                        body: Data(#"{"error":{"message":"must have data retention enabled"}}"#.utf8))
        #expect(AnthropicClient.explained(wrongStatus, model: "claude-opus-5-6") as? APIError == wrongStatus)
    }
}
