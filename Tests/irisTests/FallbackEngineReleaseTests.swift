import Testing
import Foundation
import os
@testable import IrisKit

/// #1708: a fallback engine is let go on a success from its recovered provider, once it has judged nothing for
/// `quietBeforeRelease` and no call on it is in flight. The clock and the release are injected; nothing here touches
/// `FallbackEngineRelease.shared` or `AuxiliaryModelManager.shared`.
@Suite("Fallback engine release (#1708)", .timeLimit(.minutes(1)))
struct FallbackEngineReleaseTests {
    private final class Clock: @unchecked Sendable {
        let time = OSAllocatedUnfairLock(initialState: 0.0)
        var uptime: UptimeClock { UptimeClock { [time] in time.withLock { $0 } } }
        func set(_ t: Double) { time.withLock { $0 = t } }
    }

    private final class Released: @unchecked Sendable {
        let roles = OSAllocatedUnfairLock(initialState: [String]())
        var detach: FallbackEngineRelease.Detach {
            { [roles] role in roles.withLock { $0.append(role) }; return {} }
        }
        var list: [String] { roles.withLock { $0 } }
    }

    private let role = CloudAuxiliaryEngine.vibecopFallbackRole
    private let quiet = FallbackEngineRelease.quietBeforeRelease

    @Test("a stand-in that never judged has nothing to release")
    func nothingUsed() {
        let released = Released()
        let release = FallbackEngineRelease(clock: Clock().uptime, detach: released.detach)
        #expect(release.providerAnswered(role) == nil)
        #expect(released.list.isEmpty)
    }

    @Test("a success releases the stand-in only once it has been quiet for the window, and only once")
    func quietWindow() async throws {
        let clock = Clock(), released = Released()
        let release = FallbackEngineRelease(clock: clock.uptime, detach: released.detach)
        await release.judging(role) {}
        clock.set(quiet - 1)
        #expect(release.providerAnswered(role) == nil, "one second short")
        clock.set(quiet)
        let freeing = try #require(release.providerAnswered(role))
        try await value(of: freeing)
        #expect(released.list == [role])
        clock.set(quiet * 3)
        #expect(release.providerAnswered(role) == nil, "released already: nothing held")
        #expect(released.list == [role])
    }

    @Test("a provider that flaps: success, the stand-in judges again, success; released only after it holds")
    func flappingSequence() async throws {
        let clock = Clock(), released = Released()
        let release = FallbackEngineRelease(clock: clock.uptime, detach: released.detach)
        await release.judging(role) {}                       // t = 0
        clock.set(200); #expect(release.providerAnswered(role) == nil)
        clock.set(250); await release.judging(role) {}       // down again
        clock.set(400); #expect(release.providerAnswered(role) == nil, "150 s after its last call")
        clock.set(250 + quiet)
        try await value(of: try #require(release.providerAnswered(role)))
        #expect(released.list == [role])
    }

    @Test("a success while a call on the stand-in is in flight releases nothing; a later one after the quiet time does")
    func inFlight() async throws {
        let clock = Clock(), released = Released()
        let release = FallbackEngineRelease(clock: clock.uptime, detach: released.detach)
        await release.judging(role) {}                       // an earlier call, long ago
        let gate = TestGate(), started = TestGate()
        let call = Task { await release.judging(role) { started.open(); await gate.wait() } }
        await started.wait()
        clock.set(quiet * 10)
        #expect(release.providerAnswered(role) == nil, "a call is in flight")
        gate.open()
        try await value(of: call)                            // ends at quiet * 10
        clock.set(quiet * 11 - 1); #expect(release.providerAnswered(role) == nil, "its end restarted the quiet time")
        clock.set(quiet * 11)
        try await value(of: try #require(release.providerAnswered(role)))
        #expect(released.list == [role])
    }

    @Test("each role is its own: the guard's stand-in isn't released by Vibecop's provider")
    func rolesApart() async throws {
        let clock = Clock(), released = Released()
        let release = FallbackEngineRelease(clock: clock.uptime, detach: released.detach)
        await release.judging(CloudAuxiliaryEngine.fallbackRole) {}
        clock.set(quiet)
        #expect(release.providerAnswered(role) == nil)
        try await value(of: try #require(release.providerAnswered(CloudAuxiliaryEngine.fallbackRole)))
        #expect(released.list == [CloudAuxiliaryEngine.fallbackRole])
    }

    // MARK: - The manager's side, on a manager of the test's own

    private final class Counting: AuxiliaryInferenceEngine, @unchecked Sendable {
        let unloads = OSAllocatedUnfairLock(initialState: 0)
        func loadModel(config: AuxiliaryModelConfig) async throws {}
        func unloadModel() async { unloads.withLock { $0 += 1 } }
        func generate(prompt: String, jsonSchema: String?) async throws -> String { "SAFE" }
    }

    @Test("a detached engine is gone for its role at once; the release never unloads it under a call still holding it")
    func detachLeavesHolderItsEngine() async throws {
        let manager = AuxiliaryModelManager(), engine = Counting()
        manager.setMockEngine(engine, for: role)
        let task = try #require(manager.detachEngine(for: role))
        #expect(!manager.hasEngine(for: role), "the next call for the role loads afresh")
        await manager.unloadDetached(task, persistent: Counting())
        #expect(engine.unloads.withLock { $0 } == 0, "its model goes with its last reference (LlamaCPPEngine's deinit), not now")
        #expect(manager.detachEngine(for: role) == nil)
    }

    @Test("the persistent shared engine is unloaded when no other role holds it, and kept when one does")
    func persistentEngine() async throws {
        let manager = AuxiliaryModelManager(), shared = Counting()
        manager.setMockEngine(shared, for: CloudAuxiliaryEngine.fallbackRole)
        manager.setMockEngine(shared, for: InjectionGuard.libraryLocalRole)
        await manager.unloadDetached(try #require(manager.detachEngine(for: CloudAuxiliaryEngine.fallbackRole)), persistent: shared)
        #expect(shared.unloads.withLock { $0 } == 0, "a library's local canary still holds it")
        #expect(manager.hasEngine(for: InjectionGuard.libraryLocalRole))
        await manager.unloadDetached(try #require(manager.detachEngine(for: InjectionGuard.libraryLocalRole)), persistent: shared)
        #expect(shared.unloads.withLock { $0 } == 1, "the last role let it go")
    }

}
