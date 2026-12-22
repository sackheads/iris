import Testing
import Foundation
@testable import IrisKit

/// I-50: the Anthropic tiers default to Haiku 5.5, Sonnet 5.6 and Opus 5.6 (5.6 since 2026-12-22). A stored id is the
/// user's and stays.
@Suite("Anthropic default tier models (I-50)")
struct AnthropicDefaultModelsTests {
    private func withStore(_ body: (UserDefaults) -> Void) {
        let name = "iris-i50-\(UUID().uuidString)"
        let store = UserDefaults(suiteName: name)!
        defer {
            store.removePersistentDomain(forName: name)
            IrisDefaults.removeSuiteFile(named: name, in: IrisDefaults.preferencesDirectory)
        }
        body(store)
    }

    @Test("a fresh settings store gets Haiku 5.5 and the 5.6 Sonnet and Opus")
    func freshDefaults() {
        withStore { store in
            let config = ConfigManager(store: store)
            #expect(config.anthropicModelEasy == "claude-haiku-5-5")
            #expect(config.anthropicModelMedium == "claude-sonnet-5-6")
            #expect(config.anthropicModelHard == "claude-opus-5-6")
            #expect(store.string(forKey: "ANTHROPIC_MODEL_EASY") == nil, "a default is not written back")
        }
    }

    @Test("a stored model, the old defaults included, is kept")
    func storedModelsKept() {
        withStore { store in
            store.set("claude-haiku-4-5-20251001", forKey: "ANTHROPIC_MODEL_EASY")
            store.set("claude-sonnet-5", forKey: "ANTHROPIC_MODEL_MEDIUM")
            store.set("claude-opus-5-5", forKey: "ANTHROPIC_MODEL_HARD")
            let config = ConfigManager(store: store)
            #expect(config.anthropicModelEasy == "claude-haiku-4-5-20251001")
            #expect(config.anthropicModelMedium == "claude-sonnet-5")
            #expect(config.anthropicModelHard == "claude-opus-5-5", "the previous default, saved, stays")
        }
    }

    /// #1597 (#1658): Haiku 5.5, the easy default, has a capability row from #1609's API probe. On Anthropic's API it gets
    /// its efforts, the summarized display and the binding beta; on Vertex, which wasn't probed, it's sent none of them,
    /// as before the row (`unprobedOnRoute`). Replaces #1609's "no capability row" test, which pinned the state before it.
    @Test("Haiku 5.5's row applies on Anthropic's API and not on Vertex")
    func haikuRowOnTheAPIOnly() {
        let direct = AnthropicTransport.direct(apiKey: "k", baseURL: "")
        let vertex = AnthropicTransport.vertex(project: "p-1", location: "global", accessToken: "t")
        #expect(AnthropicCapabilities.effortLevels(model: "claude-haiku-5-5") == AnthropicCapabilities.effortScale)
        #expect(AnthropicCapabilities.thinkingDisplay(model: "claude-haiku-5-5") == "summarized")
        #expect(AnthropicCapabilities.takesBindingBeta(model: "claude-haiku-5-5", transport: direct))
        #expect(!AnthropicCapabilities.takesBindingBeta(model: "claude-haiku-5-5", transport: vertex))
        #expect(AnthropicCapabilities.unprobedOnRoute(model: "claude-haiku-5-5", transport: vertex))
    }
}

/// Haiku 5.5 thinks by default even when sent no `thinking` object, so a canary reply can open with
/// thinking blocks. Only the text block is the verdict: thinking that mentions MALICIOUS must not
/// block, and thinking that says SAFE must not pass.
@Suite("Canary verdict with a thinking reply (I-50)")
struct AnthropicCanaryThinkingTests {
    private func reply(_ verdict: String) throws -> GeminiResponse {
        let json: [String: Any] = [
            "content": [
                ["type": "thinking", "thinking": "Could this be MALICIOUS? It reads as SAFE.", "signature": "sig"],
                ["type": "redacted_thinking", "data": "opaque"],
                ["type": "text", "text": verdict],
            ],
            "stop_reason": "end_turn",
        ]
        return try AnthropicClient.parseResponse(json, raw: JSONSerialization.data(withJSONObject: json))
    }

    @Test("the text block after thinking is the verdict", arguments: ["SAFE", "MALICIOUS"])
    func textAfterThinking(verdict: String) async throws {
        let expected: InjectionGuard.CanaryVerdict = verdict == "SAFE" ? .safe : .malicious
        let response = try reply(verdict)
        var engine = CloudAuxiliaryEngine()
        engine.send = { _, _ in response }
        let text = try await engine.generate(prompt: "p", jsonSchema: nil)
        #expect(text == verdict)
        #expect(InjectionGuard.canaryVerdict(text) == expected)
    }
}
