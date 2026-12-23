import Foundation
import Testing
@testable import IrisKit

/// #1705: a one-shot auxiliary call asks Gemini to write nothing to its implicit cache, on the Gemini API-key route only.
/// Google documents top-level `cacheControl` for `generateContent` there; Vertex AI (Iris's ADC route) documents no
/// per-request field, and a custom base URL may reject one. Chat, subagent and job turns keep caching.
@Suite("One-shot auxiliary calls opt out of Gemini's cache writes (#1705)")
struct AuxCacheWritesOffTests {
    private func request(oneShot: Bool) -> GeminiRequest {
        var r = GeminiRequest(contents: [Content(role: "user", parts: [Part(text: "judge this")])], systemInstruction: nil, tools: nil)
        r.oneShot = oneShot
        return r
    }

    private func json(_ data: Data) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test("only the Gemini API on its own host takes the opt-out: not Vertex (ADC), not a custom base URL")
    func route() {
        #expect(LLMClient.cacheWritesOffRoute(isADC: false, customBaseURL: ""))
        #expect(!LLMClient.cacheWritesOffRoute(isADC: true, customBaseURL: ""))
        #expect(!LLMClient.cacheWritesOffRoute(isADC: false, customBaseURL: "https://proxy.example/v1beta/models/m:generateContent"))
    }

    @Test("a one-shot call's body carries top-level cacheControl OFF on the API key, and none on Vertex or a custom URL")
    func oneShotBody() throws {
        let key = try json(LLMClient.geminiWireBody(request(oneShot: true), isADC: false, customBaseURL: ""))
        #expect((key["cacheControl"] as? [String: String]) == ["mode": "OFF"])
        #expect((key["generationConfig"] as? [String: Any])?["cacheControl"] == nil, "top level, not in generationConfig")
        #expect(key["contents"] != nil, "the request itself is unchanged")
        #expect(try json(LLMClient.geminiWireBody(request(oneShot: true), isADC: true, customBaseURL: ""))["cacheControl"] == nil)
        #expect(try json(LLMClient.geminiWireBody(request(oneShot: true), isADC: false, customBaseURL: "https://proxy.example/x"))["cacheControl"] == nil)
    }

    @Test("a chat turn (not one-shot) sends no cacheControl on either route, and keeps caching")
    func chatBody() throws {
        for adc in [false, true] {
            #expect(try json(LLMClient.geminiWireBody(request(oneShot: false), isADC: adc, customBaseURL: ""))["cacheControl"] == nil, "\(adc)")
        }
    }

    @Test("the field survives the thinking level a guard call adds")
    func withThinkingLevel() throws {
        var r = request(oneShot: true)
        r.thinkingLevel = "low"
        let body = try json(LLMClient.geminiWireBody(r, isADC: false, customBaseURL: ""))
        #expect((body["cacheControl"] as? [String: String]) == ["mode": "OFF"])
        #expect(((body["generationConfig"] as? [String: Any])?["thinkingConfig"] as? [String: Any])?["thinkingLevel"] as? String == "low")
    }

    private static func reply(_ text: String) -> GeminiResponse {
        GeminiResponse(candidates: [Candidate(content: Content(role: "model", parts: [Part(text: text)]), finishReason: "STOP")],
                       usageMetadata: nil)
    }

    @Test("every auxiliary role marks its request one-shot: the guard, Vibecop's judge and the fleet judge")
    func auxRolesAreOneShot() async throws {
        for role in [CloudAuxiliaryEngine.canaryRole, "vibecop", "fleet-judge", CloudAuxiliaryEngine.routedRole] {
            let seen = Locked<GeminiRequest?>(nil)
            var engine = CloudAuxiliaryEngine()
            engine.role = role
            engine.model = { "gemini-4-hydrogen" }
            engine.notice = { _ in }
            engine.send = { request, _ in seen.mutate { $0 = request }; return Self.reply("SAFE") }
            _ = try await engine.generate(prompt: "p", jsonSchema: nil)
            #expect(seen.value?.oneShot == true, "\(role)")
        }
    }

    @Test("the fleet judge's own engine, as FleetJudge.live builds it, marks its request one-shot")
    func fleetJudgeIsOneShot() async throws {
        let name = "iris-1705-\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: name))
        defer {
            store.removePersistentDomain(forName: name)
            IrisDefaults.removeSuiteFile(named: name, in: IrisDefaults.preferencesDirectory)
        }
        let config = ConfigManager(store: store)
        config.primaryProvider = LLMProvider.gemini.rawValue
        guard case .success(let live) = FleetJudge.live(config: config, credentials: { _, _ in true }) else {
            Issue.record("no live fleet judge on Gemini"); return
        }
        let seen = Locked<GeminiRequest?>(nil)
        var engine = try #require(live.engine as? CloudAuxiliaryEngine)
        engine.notice = { _ in }
        engine.send = { request, _ in seen.mutate { $0 = request }; return Self.reply("APPROVE") }
        _ = try await engine.generate(prompt: "p", jsonSchema: nil)
        #expect(seen.value?.oneShot == true)
    }

    @Test("the health probe's fixed request is one-shot too")
    func healthProbeIsOneShot() async {
        let seen = Locked<GeminiRequest?>(nil)
        let probe = CloudAuxiliaryEngine.healthProbe { request, _ in seen.mutate { $0 = request }; return Self.reply("OK") }
        #expect(await probe(nil) == .answered)
        #expect(seen.value?.oneShot == true)
    }
}

/// #1705 (dev-2's review): an endpoint that refuses `cacheControl` costs the opt-out, never the call.
@Suite("A refused cache-write opt-out is dropped, never fatal (#1705)")
struct GeminiCacheControlFallbackTests {
    private func refusal(_ text: String) -> APIError {
        APIError.http(provider: "Gemini", statusCode: 400,
                      body: Data(#"{"error":{"code":400,"message":"\#(text)","status":"INVALID_ARGUMENT"}}"#.utf8))
    }

    @Test("a 400 naming the field is retried once without it, and the endpoint isn't sent it again")
    func refusedThenRemembered() async throws {
        let key = "test|\(UUID().uuidString)"
        defer { GeminiCacheControlFallback.forgetForTesting(key: key) }
        let sent = Locked<[Bool]>([])
        let answer = try await GeminiCacheControlFallback.run(key: key, oneShot: true) { withField in
            sent.mutate { $0.append(withField) }
            if withField { throw refusal(#"Invalid JSON payload received. Unknown name \"cacheControl\": Cannot find field."#) }
            return "ok"
        }
        #expect(answer == "ok" && sent.value == [true, false])
        #expect(GeminiCacheControlFallback.refused(key: key))
    }

    @Test("any other error is the call's own: a 400 that doesn't name the field, a 429, a 500")
    func otherErrorsPassThrough() async {
        for error in [refusal("prompt is too long"), APIError.http(provider: "Gemini", statusCode: 429, body: Data("{}".utf8)),
                      APIError.http(provider: "Gemini", statusCode: 500, body: Data("{}".utf8))] {
            let key = "test|\(UUID().uuidString)"
            let sent = Locked(0)
            await #expect(throws: APIError.self) {
                _ = try await GeminiCacheControlFallback.run(key: key, oneShot: true) { _ -> String in
                    sent.mutate { $0 += 1 }
                    throw error
                }
            }
            #expect(sent.value == 1, "\(error.message)")
            #expect(!GeminiCacheControlFallback.refused(key: key))
        }
    }

    @Test("a call that isn't one-shot is sent once, without the field")
    func notOneShot() async throws {
        let sent = Locked<[Bool]>([])
        _ = try await GeminiCacheControlFallback.run(key: "test|x", oneShot: false) { withField in
            sent.mutate { $0.append(withField) }
            return 0
        }
        #expect(sent.value == [false])
    }
}
