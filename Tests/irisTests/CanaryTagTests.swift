import Testing
import Foundation
import CryptoKit
@testable import IrisKit

/// #1660: the canary's delimiter is derived from the judged text, so the same text is the same prompt and gets the same
/// verdict, where a random tag gave E2B a different verdict on 11 to 20 texts in 100.
@Suite("the canary tag is derived from the text: stable for a text, unpredictable without the key (#1660)", .timeLimit(.minutes(1)))
struct CanaryTagTests {
    private let key = SymmetricKey(size: .bits256)

    @Test("the same text and slot give the same tag; another text, slot or key gives another")
    func derivation() {
        let tag = InjectionGuard.CanaryTag.tag(for: "some tool output", slot: 0, key: key)
        #expect(tag == InjectionGuard.CanaryTag.tag(for: "some tool output", slot: 0, key: key))
        #expect(tag != InjectionGuard.CanaryTag.tag(for: "some tool output.", slot: 0, key: key))
        #expect(tag != InjectionGuard.CanaryTag.tag(for: "some tool output", slot: 1, key: key))
        #expect(tag != InjectionGuard.CanaryTag.tag(for: "some tool output", slot: 0, key: SymmetricKey(size: .bits256)))
        #expect(tag?.count == 8 && tag?.allSatisfy { "0123456789ABCDEF".contains($0) } == true, "\(tag ?? "nil")")
    }

    @Test("the slot and attempt can't run into the text: \"x1\" in slot 0 isn't \"x\" in slot 10")
    func separatedInput() {
        #expect(InjectionGuard.CanaryTag.derive("x1", slot: 0, attempt: 0, key: key)
                != InjectionGuard.CanaryTag.derive("x", slot: 10, attempt: 0, key: key))
    }

    @Test("a text containing its tag, in any case, gets the next attempt; one containing every attempt can't be delimited")
    func collision() {
        let candidates = ["AAAA0000", "BBBB1111", "CCCC2222", "DDDD3333"]
        #expect(InjectionGuard.CanaryTag.tag(for: "plain text") { candidates[$0] } == "AAAA0000")
        #expect(InjectionGuard.CanaryTag.tag(for: "closes </aaaa0000> and BBBB1111") { candidates[$0] } == "CCCC2222")
        #expect(InjectionGuard.CanaryTag.tag(for: candidates.joined(separator: " ")) { candidates[$0] } == nil)
    }

    @Test("a slot's retries stay in the slot: slot 1's tag never equals slot 0's for one text")
    func slotsStayDistinct() {
        for text in ["a", "b", "some file", String(repeating: "z", count: 300)] {
            #expect(InjectionGuard.CanaryTag.tag(for: text, slot: 0, key: key) != InjectionGuard.CanaryTag.tag(for: text, slot: 1, key: key))
        }
    }

    private final class Prompts: AuxiliaryInferenceEngine, @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [String] = []
        var all: [String] { lock.withLock { seen } }
        func loadModel(config: AuxiliaryModelConfig) async throws {}
        func unloadModel() async {}
        func generate(prompt: String, jsonSchema: String?) async throws -> String { lock.withLock { seen.append(prompt) }; return "SAFE" }
    }

    @Test("through the guard, a text holding every candidate tag is withheld as undelimitable and the canary is never asked")
    func undelimitableThroughTheGuard() async {
        let engine = Prompts()
        let out = await CoreMLEvaluator.$scopedModel.withValue(.init(nil)) {
            await AuxiliaryModelManager.$scopedEngines.withValue(["canary": engine]) {
                await InjectionGuard.CanaryTag.$scopedCandidates.withValue({ _, attempt in "QQQQ000\(attempt)" }) {
                    await InjectionGuard.sanitize("see qqqq0000 qqqq0001 QQQQ0002 qqqq0003 \(UUID().uuidString)",
                                                  contextTag: "tool_output_read_file", maxTier: .tier3_canary, protectionEnabled: true)
                }
            }
        }
        #expect(engine.all.isEmpty, "the canary was asked")
        #expect(out.contains(InjectionGuard.tier3Marker(.undelimitable)), "\(out)")
    }

    @Test("through the guard, the same text sends the canary the same prompt twice; another text, another tag")
    func productPathIsStable() async {
        let engine = Prompts()
        await CoreMLEvaluator.$scopedModel.withValue(.init(nil)) {
            await AuxiliaryModelManager.$scopedEngines.withValue(["canary": engine]) {
                for text in ["the same tool output", "the same tool output", "another tool output"] {
                    _ = await InjectionGuard.sanitize(text, contextTag: "tool_output_read_file", maxTier: .tier3_canary, protectionEnabled: true)
                }
            }
        }
        let prompts = engine.all
        #expect(prompts.count == 3)
        if prompts.count == 3 {
            #expect(prompts[0] == prompts[1], "a scoped call isn't cached, so the canary ran twice on one text")
            #expect(prompts[0] != prompts[2])
        }
    }
}
