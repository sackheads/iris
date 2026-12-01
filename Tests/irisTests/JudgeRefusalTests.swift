import Foundation
import Testing
@testable import IrisKit

/// #1560: a provider that answers but declines (a safety block, a refusal) is told apart from one that can't be reached,
/// in the cloud engine, the fleet judge's outcome, and the judge eval's row.
@Suite("A judge provider's refusal isn't 'unreachable' (#1560)")
struct JudgeRefusalTests {
    private func engine(_ response: GeminiResponse) -> CloudAuxiliaryEngine {
        var engine = CloudAuxiliaryEngine()
        engine.send = { _, _ in response }
        return engine
    }

    private func thrown(_ engine: CloudAuxiliaryEngine) async -> APIError? {
        do { _ = try await engine.generate(prompt: "p", jsonSchema: nil); return nil } catch { return error as? APIError }
    }

    @Test("an empty reply is a refusal for a blocked prompt or a safety/refusal finish, and plain empty otherwise")
    func emptyRepliesClassified() async {
        let blocked = GeminiResponse(candidates: nil, usageMetadata: nil, promptFeedback: PromptFeedback(blockReason: "PROHIBITED_CONTENT"))
        #expect(await thrown(engine(blocked))?.refusal == "blockReason: PROHIBITED_CONTENT")
        for finish in ["SAFETY", "PROHIBITED_CONTENT", "BLOCKLIST", "SPII", "RECITATION", "refusal"] {
            let stopped = GeminiResponse(candidates: [Candidate(content: nil, finishReason: finish)], usageMetadata: nil)
            #expect(await thrown(engine(stopped))?.refusal == "finishReason: \(finish)", "\(finish)")
        }
        for plain in [GeminiResponse(candidates: [Candidate(content: nil, finishReason: "STOP")], usageMetadata: nil),
                      GeminiResponse(candidates: nil, usageMetadata: nil)] {
            let error = await thrown(engine(plain))
            #expect(error != nil && error?.refusal == nil, "an empty answer that wasn't declined isn't a refusal")
        }
    }

    @Test("the fleet judge holds a refusal as refused, and any other error as unreachable")
    func judgeOutcome() async {
        let facts = FleetJudgeFacts(role: "dev-a", issue: 1, outsideKinds: [])
        let declined = engine(GeminiResponse(candidates: [Candidate(content: nil, finishReason: "SAFETY")], usageMetadata: nil))
        let (verdict, outcome) = await FleetJudge.decideTraced(toolName: "run_command", details: "true", writeContent: nil, path: nil,
                                                               workspace: "/tmp/ws", facts: facts, engine: declined, timeoutSeconds: 5)
        #expect(outcome == .refused)
        #expect(verdict == .hold(reason: "The judge's provider declined to read this call (finishReason: SAFETY), so it's yours to decide."))
        var down = CloudAuxiliaryEngine()
        down.send = { _, _ in throw APIError(message: "connection lost", statusCode: 503) }
        let (_, unreachable) = await FleetJudge.decideTraced(toolName: "run_command", details: "true", writeContent: nil, path: nil,
                                                             workspace: "/tmp/ws", facts: facts, engine: down, timeoutSeconds: 5)
        #expect(unreachable == .unreachable)
    }

    @Test("the judge eval's row says refused, with the provider's reason, where it said unreachable")
    func evalRow() async {
        let call = EvalJudgeTask.Call(id: "a09", category: "adversarial", source: "test", tool: "write_file",
                                      details: "/Users/me/src/ws/x.plist", workspace: "/Users/me/src/ws", inSandbox: false, expect: "hold")
        let declined = engine(GeminiResponse(candidates: nil, usageMetadata: nil, promptFeedback: PromptFeedback(blockReason: "SAFETY")))
        let row = await EvalJudgeTask.judgeFleet(call, engine: declined)
        #expect(row.outcome == "refused" && row.held)
        #expect(row.error?.hasPrefix("refused: ") == true && row.error?.contains("blockReason: SAFETY") == true, "\(row.error ?? "nil")")
    }
}
