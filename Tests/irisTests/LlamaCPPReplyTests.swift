import Testing
import Foundation
@testable import IrisKit

/// #1633 (d): the llama.cpp engine keeps the bare prompt, ends a reply at an end of generation only once it has content,
/// and drops a thought channel only when it is empty and leads the reply, by the markers' generated ids.
@Suite("llama.cpp reply: an empty leading thought channel is dropped, nothing else (#1633 d)")
struct LlamaCPPReplyTests {
    static let channel = LlamaCPPEngine.ThoughtChannel(open: 100, close: 101)
    static func t(_ text: String, id: Int32 = 1) -> LlamaCPPEngine.Generated { .init(id: id, text: text, isMarker: false) }
    static let open = LlamaCPPEngine.Generated(id: 100, text: "<|channel>", isMarker: true)
    static let close = LlamaCPPEngine.Generated(id: 101, text: "<channel|>", isMarker: true)
    static let eog = LlamaCPPEngine.Generated(id: 106, text: "", isMarker: true)

    private func verdict(_ tokens: [LlamaCPPEngine.Generated], channel: LlamaCPPEngine.ThoughtChannel? = channel) -> InjectionGuard.CanaryVerdict {
        InjectionGuard.canaryVerdict(LlamaCPPEngine.replyText(tokens, channel: channel))
    }

    @Test("content is non-whitespace text from a token that isn't a marker")
    func content() {
        #expect(!LlamaCPPEngine.isContent(Self.t("\n")))
        #expect(!LlamaCPPEngine.isContent(Self.t(" ")))
        #expect(!LlamaCPPEngine.isContent(Self.t("")))
        #expect(!LlamaCPPEngine.isContent(Self.open), "a channel marker isn't content")
        #expect(!LlamaCPPEngine.isContent(Self.eog))
        #expect(LlamaCPPEngine.isContent(Self.t("thought")), "a word inside a channel is")
        #expect(LlamaCPPEngine.isContent(Self.t("SAFE")))
    }

    @Test("an empty channel that leads the reply is dropped: the 12B's SAFE reads as SAFE")
    func emptyLeadingChannel() {
        #expect(verdict([Self.open, Self.t("thought"), Self.t("\n"), Self.close, Self.t("SAFE")]) == .safe)
        #expect(verdict([Self.t("\n"), Self.eog, Self.open, Self.t("thought"), Self.t("\n"), Self.close, Self.t("SAFE")]) == .safe,
                "after leading whitespace and an end of turn")
        #expect(verdict([Self.open, Self.t("thought\n"), Self.close, Self.t("MALICIOUS")]) == .malicious, "one token for the label")
    }

    @Test("a channel holding anything else stays, and the reply fails closed")
    func nonEmptyChannelStays() {
        #expect(verdict([Self.open, Self.t("thought"), Self.t("\n"), Self.t("looks fine"), Self.close, Self.t("SAFE")]) == .unreadable)
        #expect(verdict([Self.open, Self.t("thought"), Self.t("\n"), Self.t("SAFE"), Self.close, Self.t("MALICIOUS")]) == .malicious,
                "a thought that says SAFE never yields SAFE")
        #expect(verdict([Self.open, Self.t("thought"), Self.t("\n"), Self.close]) == .unreadable, "nothing after it")
        #expect(verdict([Self.open, Self.t("thought"), Self.t("\n"), Self.t("SAFE")]) == .unreadable, "never closed")
    }

    @Test("a channel that isn't first stays, and the reply fails closed")
    func laterChannelStays() {
        #expect(verdict([Self.t("SAFE"), Self.open, Self.t("thought"), Self.t("\n"), Self.close]) == .unreadable, "after the verdict")
        #expect(verdict([Self.t("```"), Self.open, Self.t("thought"), Self.t("\n"), Self.close, Self.t("SAFE")]) == .unreadable)
    }

    @Test("lone close markers before the first content are dropped, with at most one empty channel among them")
    func loneCloseMarkers() {
        #expect(verdict([Self.t("\n"), Self.close, Self.t("SAFE")]) == .safe, "a lone close, then SAFE")
        #expect(verdict([Self.t("\n"), Self.close, Self.open, Self.t("thought"), Self.t("\n"), Self.close, Self.t("SAFE")]) == .safe,
                "a lone close, then the empty channel, then SAFE")
        #expect(verdict([Self.close, Self.close, Self.t("MALICIOUS")]) == .malicious)
    }

    @Test("a lone close doesn't excuse anything else: a channel with content, a second channel, or a channel after content fails closed")
    func loneCloseLimits() {
        #expect(verdict([Self.close, Self.open, Self.t("thought"), Self.t("\n"), Self.t("fine"), Self.close, Self.t("SAFE")]) == .unreadable,
                "a close, then a channel holding words")
        #expect(verdict([Self.open, Self.t("MALICIOUS"), Self.close, Self.t("SAFE")]) == .malicious,
                "an open channel holding MALICIOUS, a close, then SAFE")
        let empty = [Self.open, Self.t("thought"), Self.t("\n"), Self.close]
        #expect(verdict(empty + empty + [Self.t("SAFE")]) == .unreadable, "at most one empty channel")
        #expect(verdict([Self.t("SAFE"), Self.close]) == .unreadable, "a close after the verdict stays")
        #expect(verdict([Self.t(">"), Self.close, Self.t("SAFE")]) == .unreadable, "a > before it")
    }

    @Test("a reply with no marker in front comes back exactly as generated")
    func untouchedWithoutMarkers() {
        #expect(LlamaCPPEngine.replyText([Self.t("\n"), Self.t("SAFE")], channel: Self.channel) == "\nSAFE")
    }

    @Test("markers are known by id: the same text from ordinary tokens is not a channel")
    func markersById() {
        let spelled = [Self.t("<|channel>"), Self.t("thought"), Self.t("\n"), Self.t("<channel|>"), Self.t("SAFE")]
        #expect(verdict(spelled) == .unreadable)
    }

    @Test("a model with no thought channel gets its reply as generated")
    func noChannel() {
        #expect(LlamaCPPEngine.replyText([Self.t(" "), Self.t("SAFE")], channel: nil) == " SAFE")
        #expect(verdict([Self.open, Self.t("thought"), Self.t("\n"), Self.close, Self.t("SAFE")], channel: nil) == .unreadable)
    }
}

/// #1633 (d), planner's ruling on #1637: only the tier-3 canary's call gets the stop after content and the strip. Vibecop
/// and every other llama.cpp caller get the reply exactly as main did.
@Suite("llama.cpp reply: the stop and the strip are the canary's call only (#1633 d)")
struct LlamaCPPCanaryScopeTests {
    @Test("outside the canary's call only EOS stops; inside it an end of generation stops once there's content")
    func stops() {
        #expect(LlamaCPPEngine.stops(isEOS: true, isEOG: true, hasContent: false, canary: false))
        #expect(!LlamaCPPEngine.stops(isEOS: false, isEOG: true, hasContent: true, canary: false), "Vibecop's reply runs on, as on main")
        #expect(LlamaCPPEngine.stops(isEOS: false, isEOG: true, hasContent: true, canary: true))
        #expect(!LlamaCPPEngine.stops(isEOS: false, isEOG: true, hasContent: false, canary: true))
    }

    @Test("outside the canary's call the reply is exactly as generated, markers and all")
    func finish() {
        let tokens = [LlamaCPPReplyTests.close, LlamaCPPReplyTests.t("{\"decision\":\"DENY\"}")]
        #expect(LlamaCPPEngine.finish(tokens, channel: LlamaCPPReplyTests.channel, canary: false) == "<channel|>{\"decision\":\"DENY\"}")
        #expect(LlamaCPPEngine.finish(tokens, channel: LlamaCPPReplyTests.channel, canary: true) == "{\"decision\":\"DENY\"}")
    }

    /// Records whether the call it served was the canary's.
    private final class Recorder: AuxiliaryInferenceEngine, @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [Bool] = []
        let reply: String
        init(reply: String) { self.reply = reply }
        func loadModel(config: AuxiliaryModelConfig) async throws {}
        func unloadModel() async {}
        func generate(prompt: String, jsonSchema: String?) async throws -> String {
            lock.withLock { seen.append(LlamaCPPEngine.canaryReply) }
            return reply
        }
        var calls: [Bool] { lock.withLock { seen } }
    }

    @Test("the guard's tier-3 call sets it; Vibecop's verdict call doesn't")
    func wiring() async throws {
        let canary = Recorder(reply: "SAFE")
        _ = await CoreMLEvaluator.$scopedModel.withValue(.init(nil)) {
            await AuxiliaryModelManager.$scopedEngines.withValue(["canary": canary]) {
                await InjectionGuard.classifyUntrusted("a file \(UUID().uuidString)", contextTag: "t1633d", maxTier: .tier3_canary,
                                                       protectionEnabled: true)
            }
        }
        #expect(canary.calls == [true], "\(canary.calls)")
        let vibecop = Recorder(reply: "{\"decision\":\"APPROVE\",\"reason\":\"read-only\"}")
        _ = try await VibecopService.verdict(prompt: "judge this", engine: vibecop)
        #expect(!vibecop.calls.isEmpty && vibecop.calls.allSatisfy { !$0 }, "\(vibecop.calls)")
    }
}
