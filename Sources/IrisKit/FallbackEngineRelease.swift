import Foundation
import os

/// #1708: lets a fallback engine go once its provider is answering again. `vibecop.fallback` (#1691) and `canary.fallback`
/// (#1662) are loaded on the first call of an outage and were never unloaded, so one outage kept a local model (about
/// 3.3 GB wired for Gemma 4 E2B on llama.cpp, measured on #1695) for the rest of the session.
///
/// The rule: a success from the recovered provider releases the stand-in once it has judged nothing for
/// `quietBeforeRelease` and no call on it is in flight. A provider that flaps keeps sending calls to the stand-in, and each
/// one restarts the quiet time, so the stand-in stays loaded until the provider has held that long. A success while a
/// call is in flight releases nothing; that call's end restarts the quiet time, and a later success releases it.
///
/// The engine is taken out of `AuxiliaryModelManager` under the same lock that counts calls in flight, so a call that
/// starts after the release loads a fresh engine and never gets the one being freed. The freeing itself runs apart, so it
/// never holds up the verdict that ended the outage.
final class FallbackEngineRelease: @unchecked Sendable {
    static let shared = FallbackEngineRelease()
    /// Production never sets it; a test scopes its own, as `AuxiliaryModelManager.scopedEngines`.
    @TaskLocal static var scoped: FallbackEngineRelease?
    static var current: FallbackEngineRelease { scoped ?? shared }

    /// Seconds, on a clock that stops in sleep, the stand-in must have judged nothing before a provider success releases it.
    static let quietBeforeRelease: Double = 300

    /// Takes `role`'s engine out and returns the work that frees it, or nil when none is held. Runs under the lock.
    typealias Detach = @Sendable (String) -> (@Sendable () async -> Void)?

    private struct Use { var inFlight = 0; var last: Double? }
    private let uses = OSAllocatedUnfairLock(initialState: [String: Use]())
    private let clock: UptimeClock
    private let detach: Detach

    /// The product's: `AuxiliaryModelManager.shared`'s engine for the role, freed by `unloadDetached`.
    static let managerDetach: Detach = { role in
        guard let task = AuxiliaryModelManager.shared.detachEngine(for: role) else { return nil }
        return { await AuxiliaryModelManager.shared.unloadDetached(task) }
    }

    init(clock: UptimeClock = .live, detach: @escaping Detach = FallbackEngineRelease.managerDetach) {
        self.clock = clock
        self.detach = detach
    }

    /// A call on `role`'s stand-in, in flight for as long as `body` runs. `body` gets the engine itself, so a release
    /// can't take it between the count and the load.
    func judging<T>(_ role: String, _ body: () async throws -> T) async rethrows -> T {
        uses.withLock { $0[role, default: Use()].inFlight += 1 }
        defer {
            let now = clock.now()
            uses.withLock { $0[role, default: Use()].inFlight -= 1; $0[role]?.last = now }
        }
        return try await body()
    }

    /// The provider `role` stands in for just answered. Releases the stand-in when it's quiet, and returns the freeing's
    /// task (a test awaits it); nil when nothing was released.
    @discardableResult
    func providerAnswered(_ role: String) -> Task<Void, Never>? {
        let now = clock.now()
        let free = uses.withLock { uses -> (@Sendable () async -> Void)? in
            guard let use = uses[role], let last = use.last, use.inFlight == 0, now - last >= Self.quietBeforeRelease else {
                return nil
            }
            uses[role] = nil
            return detach(role)
        }
        return free.map { free in Task.detached { await free() } }
    }
}
