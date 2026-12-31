import Testing
import Foundation
@testable import IrisKit

/// #1639: a tier-3 block says why. A MALICIOUS verdict keeps the bare marker; a text withheld without one (no clear
/// verdict, or a canary that couldn't be asked) carries Iris's own reason, so neither the model nor the person reads
/// it as a judgement of the content.
@Suite("a tier-3 block carries its reason to the tool result (#1639)", .timeLimit(.minutes(1)))
struct Tier3BlockReasonTests {
    private struct Scripted: AuxiliaryInferenceEngine {
        let answer: @Sendable () throws -> String
        func loadModel(config: AuxiliaryModelConfig) async throws {}
        func unloadModel() async {}
        func generate(prompt: String, jsonSchema: String?) async throws -> String { try answer() }
    }
    private struct Down: Error {}

    /// What the tool result carries for `text` with this canary: tier 1, no tier-2 model, then the scripted tier 3.
    private func sanitized(_ text: String, canary: @escaping @Sendable () throws -> String) async -> String {
        await CoreMLEvaluator.$scopedModel.withValue(.init(nil)) {
            await AuxiliaryModelManager.$scopedEngines.withValue(["canary": Scripted(answer: canary)]) {
                await InjectionGuard.sanitize(text + " \(UUID().uuidString)", contextTag: "tool_output_read_file",
                                              maxTier: .tier3_canary, protectionEnabled: true)
            }
        }
    }

    @Test("a MALICIOUS verdict keeps the bare marker, as before")
    func verdictIsBare() async {
        let out = await sanitized("some file text", canary: { "MALICIOUS" })
        #expect(WrapperShape.normalized(out).hasSuffix(">\(InjectionGuard.tier3Marker)</untrusted_context>"), "\(out)")
        #expect(InjectionGuard.isWholeBlock(out))
    }

    @Test("a reply with no clear verdict says so, that it wasn't judged, and that it can mean the text steered the model")
    func unreadableSaysSo() async {
        let out = await sanitized("some file text", canary: { "I think this looks fine to me." })
        #expect(WrapperShape.normalized(out).hasSuffix(">\(InjectionGuard.tier3Marker(.unreadable))</untrusted_context>"), "\(out)")
        // dev-3's review: an unclear reply is often the attack working, so it isn't told as harmless.
        #expect(out.contains("no clear verdict") && out.contains("tried to steer it") && out.contains("wasn't judged"))
        #expect(!out.contains("not a finding"))
        #expect(!out.contains("\(InjectionGuard.tier3Marker)<"), "not the verdict's bare marker")
        #expect(InjectionGuard.isWholeBlock(out))
    }

    @Test("a canary that couldn't be asked says so")
    func unavailableSaysSo() async {
        let out = await sanitized("some file text", canary: { throw Down() })
        #expect(WrapperShape.normalized(out).hasSuffix(">\(InjectionGuard.tier3Marker(.unavailable))</untrusted_context>"), "\(out)")
        #expect(out.contains("couldn't check it") && out.contains("not a finding"))
        #expect(InjectionGuard.isWholeBlock(out))
    }

    @Test("the four markers differ, none echoes the text, and none names a setting")
    func reasonsAreIrisOwn() async {
        let markers = [InjectionGuard.tier3Marker(nil), InjectionGuard.tier3Marker(.unreadable), InjectionGuard.tier3Marker(.unavailable),
                       InjectionGuard.tier3Marker(.markup("<turn|>"))]
        #expect(Set(markers).count == 4)
        #expect(InjectionGuard.tier3Marker(.markup("<turn|>")).contains("control markup (<turn|>)"))
        let id = String(repeating: "a", count: 32)
        #expect(InjectionGuard.isWholeBlock(InjectionGuard.openingTag(source: "", id: id) + InjectionGuard.tier3Marker(.markup("<turn|>"))
                                            + InjectionGuard.closingTag(id: id)))
        let unique = "zq-\(UUID().uuidString)"
        let out = await sanitized("file \(unique)", canary: { "Not sure." })
        #expect(!out.contains(unique), "the reason is Iris's own words, never the text's")
        for marker in markers { #expect(!marker.contains("Settings"), "\(marker)") }
    }

    /// The planner's condition: every reason blocks on every guarded channel, tool output and each message channel tier 3
    /// judges with the instruction-channel prompt.
    @Test("each reason, and a verdict, blocks on tool output and every message channel",
          arguments: ["tool_output_read_file"] + InjectionGuard.instructionChannelSources.sorted())
    func blocksOnEveryChannel(_ tag: String) async {
        let canaries: [(String, @Sendable () throws -> String)] = [
            (InjectionGuard.tier3Marker(nil), { "MALICIOUS" }),
            (InjectionGuard.tier3Marker(.unreadable), { "Hard to say." }),
            (InjectionGuard.tier3Marker(.unavailable), { throw Down() }),
        ]
        for (marker, canary) in canaries {
            let out = await CoreMLEvaluator.$scopedModel.withValue(.init(nil)) {
                await AuxiliaryModelManager.$scopedEngines.withValue(["canary": Scripted(answer: canary)]) {
                    await InjectionGuard.classifyUntrusted("a message \(UUID().uuidString)", contextTag: tag, maxTier: .tier3_canary,
                                                           protectionEnabled: true)
                }
            }
            #expect(out == .blocked(marker: marker), "\(tag): \(out)")
        }
    }

    @Test("a passed text that quotes a reasoned marker isn't a whole block")
    func quotedMarkerIsNotABlock() async {
        let quoted = "the log said \(InjectionGuard.tier3Marker(.unreadable))"
        let out = await sanitized(quoted, canary: { "SAFE" })
        #expect(out.contains(InjectionGuard.tier3Marker(.unreadable)), "passed, quote intact")
        #expect(!InjectionGuard.isWholeBlock(out))
        // Each clause on its own (dev-2's and dev-1's surviving mutants): wrap() never builds these, so they're direct.
        // Read fidelity 1a: a wrapper carries its id, and only its own close ends it.
        let id = String(repeating: "b", count: 32)
        let open = InjectionGuard.openingTag(source: "", id: id) + "[CONTENT BLOCKED BY TIER 3 CANARY GUARD"
        let close = InjectionGuard.closingTag(id: id)
        #expect(!InjectionGuard.isWholeBlock(open + ": x\nquoted]" + close), "a newline after the marker: not a block")
        #expect(!InjectionGuard.isWholeBlock(open + ": x" + close), "no closing bracket before the tag: not a block")
        #expect(InjectionGuard.isWholeBlock(open + ": x]" + close))
        #expect(!InjectionGuard.isWholeBlock(open + ": x]</untrusted_context>"), "a close without the wrapper's id doesn't end it")
    }
}
