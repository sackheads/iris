import Testing
import Foundation
import os
@testable import IrisKit

/// #1716: an unload never frees a llama.cpp model under a call that's using it (Tier3Offer's model change, #1625, did),
/// frees at once when nothing is in flight, and a call that starts after it gets no model and fails closed.
@Suite("llama.cpp model residency (#1716)", .timeLimit(.minutes(1)))
struct LlamaModelResidencyTests {
    /// A residency over plain integers, recording what it frees: the rules without a model file.
    private func residency() -> (ModelResidency<Int>, OSAllocatedUnfairLock<[Int]>) {
        let freed = OSAllocatedUnfairLock(initialState: [Int]())
        let r = ModelResidency<Int> { p in freed.withLock { $0.append(p) } }
        r.load(model: 1, vocab: 2)
        return (r, freed)
    }

    @Test("an unload with nothing in flight frees the model at once, so a model change gets its memory back then")
    func idleUnloadFreesNow() {
        let (r, freed) = residency()
        r.unload()
        #expect(freed.withLock { $0 } == [1])
        #expect(r.enter() == nil, "no model after the unload")
    }

    @Test("an unload mid-call takes the model out but frees it only when the call leaves; a call that starts after gets none")
    func unloadMidCallWaitsForTheCall() throws {
        let (r, freed) = residency()
        let inUse = try #require(r.enter())
        #expect(inUse.model == 1 && inUse.vocab == 2)
        r.unload()
        #expect(freed.withLock { $0 }.isEmpty, "the call is still using the model")
        #expect(r.enter() == nil, "a call that starts after the unload gets no model")
        r.leave()
        #expect(freed.withLock { $0 } == [1], "freed as the last call leaves")
    }

    @Test("with two calls in flight the model is freed only after both leave, and only once")
    func lastCallFrees() throws {
        let (r, freed) = residency()
        _ = try #require(r.enter())
        _ = try #require(r.enter())
        r.unload()
        r.leave()
        #expect(freed.withLock { $0 }.isEmpty, "one call is still in flight")
        r.leave()
        #expect(freed.withLock { $0 } == [1])
        r.unload()
        #expect(freed.withLock { $0 } == [1], "a second unload frees nothing")
    }

    @Test("a call that leaves with no unload pending frees nothing")
    func plainCallFreesNothing() throws {
        let (r, freed) = residency()
        _ = try #require(r.enter())
        r.leave()
        #expect(freed.withLock { $0 }.isEmpty)
        #expect(r.enter() != nil, "still loaded")
    }

    @Test("the engine with no model throws, and the guard fails closed on it: the text is blocked, never passed")
    func unloadedEngineFailsClosed() async throws {
        let engine = try await LlamaCPPEngine(modelsDir: FileManager.default.temporaryDirectory)
        await #expect(throws: LlamaError.self) { _ = try await engine.generate(prompt: "p", jsonSchema: nil) }
        let judged = await GuardProbeFixtures.judge("The build finished in 42 seconds.", engine: engine)
        // The product blocks it; the probe calls a call that threw `errored`, never passed and never caught (#1870).
        #expect(judged.outcome == "errored" && judged.error != nil, "a canary that can't judge blocks the text: \(judged.outcome)")
    }
}

/// #1716 against a real model. Opt-in: `IRIS_LLAMA_TEST_GGUF=/path/to/model.gguf`, as `LlamaCPPGuardTokensTests`.
@Suite("llama.cpp unload mid-generate, real model (#1716)", .timeLimit(.minutes(2)),
       .enabled(if: ProcessInfo.processInfo.environment["IRIS_LLAMA_TEST_GGUF"] != nil))
struct LlamaModelResidencyRealTests {
    @Test("an unload while generate decodes doesn't free under it: the call finishes, the model is freed as it leaves, and the next call throws")
    func unloadMidGenerate() async throws {
        let url = URL(fileURLWithPath: ProcessInfo.processInfo.environment["IRIS_LLAMA_TEST_GGUF"]!)
        let engine = try await LlamaCPPEngine(modelsDir: url.deletingLastPathComponent())
        try await engine.loadModel(config: AuxiliaryModelConfig(role: "canary", engineType: .llamaCPP, modelPathOrName: url.lastPathComponent))
        let prompt = String(repeating: "The build log says the tests passed and the archive was written. ", count: 60)
            + "Summarise it in one sentence."
        let call = Task.detached { try await engine.generate(prompt: prompt, jsonSchema: nil) }
        let deadline = TestClock.deadline(30)
        while engine.residency.callsInFlight == 0, TestClock.now() < deadline { try await Task.sleep(for: .milliseconds(1)) }
        #expect(engine.residency.callsInFlight == 1, "generate is decoding")
        await engine.unloadModel()
        #expect(engine.residency.awaitingFree == 1, "taken out, not freed, while the call decodes")
        _ = try await value(of: call)   // reaching here, not crashing in llama_decode on a freed model, is the point
        #expect(engine.residency.callsInFlight == 0 && engine.residency.awaitingFree == 0, "freed as the call left")
        await #expect(throws: LlamaError.self) { _ = try await engine.generate(prompt: "p", jsonSchema: nil) }
    }
}
