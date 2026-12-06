import Foundation
import os

/// Where a cloud guard call's tokens are charged (#689): Vibecop's cloud engine and the tier-3
/// canary run on the primary provider, and their usage used to be thrown away. The engine or
/// runner whose work caused the call binds a sink for the call's task; `CloudAuxiliaryEngine`
/// reports to it. A task-local, so it reaches `Task {}` children (`withTimeout` keeps them) but
/// not detached work, and a report with no sink bound is logged once per role, never dropped
/// silently, so a path that was missed shows up.
enum GuardUsage {
    struct Sink: Sendable {
        let record: @Sendable (UsageMetadata) async -> Void
    }

    @TaskLocal static var sink: Sink?

    private static let unattributed = OSAllocatedUnfairLock(initialState: Set<String>())

    /// Charges `usage` to the bound sink, or logs once that `role`'s guard usage had nowhere to go.
    static func report(_ usage: UsageMetadata?, role: String) async {
        guard let usage else { return }
        if let sink {
            await sink.record(usage)
        } else if unattributed.withLock({ $0.insert(role).inserted }) {
            print("Unattributed guard usage (\(role)): a cloud guard call ran with no conversation or run to charge (#689).")
        }
    }

    /// The bound sink, wrapped to note in `reported` that a call's usage reached it, or nil when none is bound (#1579).
    /// Bound fresh around one call, so two calls at once each learn only about their own.
    static func noting(into reported: OSAllocatedUnfairLock<Bool>) -> Sink? {
        guard let outer = sink else { return nil }
        return Sink { usage in
            reported.withLock { $0 = true }
            await outer.record(usage)
        }
    }

    /// Whether `role` has had unattributed usage in this process; for tests.
    static func wasUnattributed(_ role: String) -> Bool { unattributed.withLock { $0.contains(role) } }

    /// The sink for a conversation: its tokens, and through them its job run's budget, as any of
    /// the conversation's own model rounds are charged (`AppState.updateTokenUsage`). A guard call
    /// runs on the primary's provider even in a routed subagent's conversation, so it is charged
    /// at the run's weights, never at the subagent's model's price (#705 review).
    @MainActor
    static func charging(_ conversationId: UUID, in state: AppState?) -> Sink {
        Sink { [weak state] usage in
            await MainActor.run { state?.updateTokenUsage(for: conversationId, usage: usage, onPrimary: true) }
        }
    }
}
