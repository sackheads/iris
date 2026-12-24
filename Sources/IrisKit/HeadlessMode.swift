import Foundation

/// Task-scoped switch for headless (`--bench`, fake-lane `--perf run`) execution.
///
/// Deliberately **not** read from the process environment. This flag skips `InjectionGuard`'s
/// model-backed tiers, so an env var would let anything that can set the app's environment —
/// including a shell command the agent itself was talked into running — turn off the very
/// defense that exists to contain injected instructions. The only legitimate setters are
/// `BenchCLI.run` (a fake scenario), `PerfCLI.execute` (a fake-lane suite) and `EvalObedienceTask.turn` (#1904: one
/// eval turn on stubbed tools, which measures the primary with the model tiers out).
///
/// Task-local rather than process-global (#318). A process-global flip is a one-way latch for
/// the rest of that process: the first test that drives a fake-lane suite through
/// `PerfCLI.execute` would turn headless mode on for every suite that happens to run afterward
/// in the same `swift test` process (AGENTS invariant 7) — and `TurnContextTests.agentsMdGuardedOnce`
/// used to gate its own assertions on `!HeadlessMode.isEnabled`, so it would have started silently
/// skipping them the moment that happened, rather than failing.
///
/// `$scoped` is the same seam as `CoreMLEvaluator.$scopedModel` / `AuxiliaryModelManager.$scopedEngines`:
/// visible inside the `withEnabled` body and every task it spawns — including an *unstructured*
/// `Task { ... }`, not only a task group's children or an `async let`. Swift copies the creating
/// task's task-locals into a plain `Task {}` the same way; `SubagentManager` depends on exactly
/// this when it starts a subagent's engine loop from inside a fake-lane run
/// (`Task { await engine.processInput(...) }`, `SubagentManager.swift` ~126), which must see the
/// same `HeadlessMode.isEnabled` its parent does. Only `Task.detached` breaks the chain — see below.
///
/// Because of that inheritance, a fake-lane run through `execute`/`run` leaves the process exactly
/// as it found it the moment `withEnabled`'s body returns — nothing to reset, nothing for a later
/// suite to inherit.
///
/// `withEnabled` is bound at the CLI entry point itself, wrapping everything from there to that
/// call's return. For the real `iris --bench` / `iris --perf run` processes that span is, in
/// practice, the entire remaining process run — `main.swift` exits right after — so this reads
/// identically to the old process-global flag for real CLI behavior. The one thing this scope does
/// NOT cover is a `Task.detached` spawned inside that call tree: it starts an unrelated task tree
/// and does not inherit `$scoped`. None of today's detached tasks in that path (`ToolExecutor`'s
/// file-I/O helpers, `AppState`'s store-write/ledger tasks) read `isEnabled` or re-derive a
/// `KeychainManager`/`ConversationStore` singleton — they operate on an instance already resolved
/// inside the scope — but a new detached task on this path must be checked against the readers
/// below before assuming it sees headless mode.
///
/// Readers, and where each gets its value:
///   - `KeychainManager.usesInMemoryStore` — computed once, at `KeychainManager.shared`'s first
///     touch. In both CLI entry points that touch happens inside the scope (via `ConfigManager.shared`
///     loading secrets from inside the wrapped run), so it sees the scoped value. Under `swift test`
///     the `XCTestCase`-linked check already forces the in-memory store regardless.
///   - `ConversationStore.makeDefault()` — called once, as `AppState`'s default-parameter
///     initializer, evaluated at the `AppState()` call site inside `ScenarioRunner.run`, which
///     only ever runs inside the scope for a fake lane.
///   - `InjectionGuard.classifyDetailed` — read on every call, from inside `IrisEngine`'s
///     `withTaskGroup` tool dispatch (AGENTS invariant 3), which is structured concurrency and so
///     inherits the scope from its parent task.
enum HeadlessMode {
    @TaskLocal private static var scoped: Bool?

    static var isEnabled: Bool {
        scoped ?? false
    }

    /// Runs `operation` with headless mode enabled for its entire structured call tree. Called
    /// only from `BenchCLI.run`, `PerfCLI.execute`'s fake lane and `EvalObedienceTask.turn` — production never sets this
    /// anywhere else, and a test that drives either entry point directly sees the scope end when
    /// `operation` returns, leaving the process as it found it.
    ///
    /// `nonisolated(nonsending)` runs the function, and so `operation`, on the caller's executor (both
    /// call sites are `@MainActor`), so handing an actor-isolated closure in is not an isolation
    /// crossing. It is the same contract `TaskLocal.withValue`'s overload of that name has.
    nonisolated(nonsending) static func withEnabled<T>(
        _ operation: nonisolated(nonsending) () async throws -> T
    ) async rethrows -> T {
        try await $scoped.withValue(true, operation: operation)
    }
}
