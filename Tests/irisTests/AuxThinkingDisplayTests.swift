import Testing
import Foundation
@testable import IrisKit

/// #1675: an auxiliary call (the guard, Vibecop, the fleet judge) reads only the reply's text, so it asks for
/// `display: "omitted"`, the API's default, instead of the `"summarized"` thinking chat streams. Everything else in the
/// request, the adaptive thinking mode and its fields included, is byte-for-byte what it was.
@Suite("Aux calls ask for no thinking summary (#1675)")
struct AuxThinkingDisplayTests {
    private static let direct = AnthropicTransport.direct(apiKey: "k", baseURL: "")
    private static let vertex = AnthropicTransport.vertex(project: "iris-test-project", location: "global", accessToken: "t")

    private static func request(aux: Bool, binding: Bool = false) -> GeminiRequest {
        var r = GeminiRequest(contents: [Content(role: "user", parts: [Part(text: "judge this")])], systemInstruction: nil, tools: nil)
        r.thinkingSummaryUnread = aux
        if binding { r.prefixMismatchBehavior = .dropBlock; r.forceBindingBeta = true }
        return r
    }

    private static func body(_ r: GeminiRequest, _ model: String, _ t: AnthropicTransport = direct, stream: Bool = false) throws -> [String: Any] {
        let u = try AnthropicClient.makeURLRequest(request: r, model: model, transport: t, stream: stream)
        return try #require(try JSONSerialization.jsonObject(with: u.httpBody ?? Data()) as? [String: Any])
    }

    /// The body with `thinking.display` taken out, serialized with sorted keys, so two bodies compare byte for byte.
    private static func withoutDisplay(_ b: [String: Any]) throws -> String {
        var b = b
        if var thinking = b["thinking"] as? [String: Any] { thinking["display"] = nil; b["thinking"] = thinking }
        return String(decoding: try JSONSerialization.data(withJSONObject: b, options: .sortedKeys), as: UTF8.self)
    }

    @Test("for each model with a display row, the aux request is the chat request with display omitted instead of summarized, and nothing else changed",
          arguments: ["claude-sonnet-5-5", "claude-haiku-5-5", "claude-opus-5-5", "claude-fable-5-1", "claude-fable-5-2", "claude-sonnet-5-6", "claude-opus-5-6"])
    func perModel(model: String) throws {
        let chat = try Self.body(Self.request(aux: false), model)
        let aux = try Self.body(Self.request(aux: true), model)
        #expect((chat["thinking"] as? [String: Any])?["display"] as? String == "summarized")
        let thinking = try #require(aux["thinking"] as? [String: Any], "the aux call keeps its thinking object")
        #expect(thinking["type"] as? String == "adaptive", "the thinking mode is unchanged")
        #expect(thinking["display"] as? String == "omitted")
        #expect(try Self.withoutDisplay(aux) == Self.withoutDisplay(chat), "byte-identical apart from display")
    }

    @Test("Sonnet 5.6 and Opus 5.6 (the fleet judge), Sonnet 5.5 and Haiku 5.5 aux requests, pinned whole", arguments: ["claude-sonnet-5-6", "claude-opus-5-6", "claude-sonnet-5-5", "claude-haiku-5-5"])
    func pinned(model: String) throws {
        let aux = try Self.body(Self.request(aux: true), model)
        let thinking = try #require(aux["thinking"] as? [String: Any])
        #expect(thinking.count == 2 && thinking["type"] as? String == "adaptive" && thinking["display"] as? String == "omitted",
                "\(thinking)")
        #expect(aux["output_config"] == nil, "an aux call sends no effort, as before")
        #expect(aux["model"] as? String == model)
    }

    @Test("with the binding beta, the aux object keeps block_binding and only display changes")
    func withBinding() throws {
        let chat = try Self.body(Self.request(aux: false, binding: true), "claude-opus-5-5")
        let aux = try Self.body(Self.request(aux: true, binding: true), "claude-opus-5-5")
        #expect((aux["thinking"] as? [String: Any])?["block_binding"] != nil)
        #expect((aux["thinking"] as? [String: Any])?["display"] as? String == "omitted")
        #expect(try Self.withoutDisplay(aux) == Self.withoutDisplay(chat))
    }

    @Test("where no display was sent before, none is sent now: the display-rejection retry, a route not probed, a model with no row")
    func noDisplayStaysNone() throws {
        var retry = Self.request(aux: true)
        retry.omitThinkingDisplay = true
        #expect((try Self.body(retry, "claude-sonnet-5-5")["thinking"] as? [String: Any])?["display"] == nil)
        // Haiku 5.5 was probed on Anthropic's API only, so on Vertex it's sent no thinking object, aux or not (#1597).
        #expect(try Self.body(Self.request(aux: true), "claude-haiku-5-5", Self.vertex)["thinking"] == nil)
        #expect(try Self.body(Self.request(aux: true), "claude-made-up-9")["thinking"] == nil)
    }

    @Test("chat keeps summarized, streamed or not")
    func chatUnchanged() throws {
        for stream in [true, false] {
            let b = try Self.body(Self.request(aux: false), "claude-sonnet-5-5", stream: stream)
            #expect((b["thinking"] as? [String: Any])?["display"] as? String == "summarized")
        }
    }

    @Test("CloudAuxiliaryEngine marks its request, so every aux role gets it")
    func engineMarksRequest() async throws {
        let seen = Locked<GeminiRequest?>(nil)
        var engine = CloudAuxiliaryEngine()
        engine.model = { "claude-haiku-5-5" }
        engine.send = { request, _ in
            seen.mutate { $0 = request }
            return try AnthropicClient.parseResponse(["content": [["type": "text", "text": "SAFE"]], "stop_reason": "end_turn"],
                                                     raw: Data())
        }
        _ = try await engine.generate(prompt: "judge this", jsonSchema: nil)
        #expect(seen.value?.thinkingSummaryUnread == true)
    }
}
