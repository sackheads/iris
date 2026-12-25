import Testing
import Foundation
@testable import IrisKit

/// `run(workspace:)` takes the working directory as a typed mount (fix round 1: a path with a `:`
/// in it must never be re-parsed into a different directory). A bare string in a test is the
/// identity read-write mount of that path, which is what every test here meant by it.
extension ContainerMount: ExpressibleByStringLiteral {
    public init(stringLiteral value: String) { self.init(source: value) }
}

/// Records calls and lets tests script exec results / failures.
final class MockRuntime: ContainerRuntime, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var created: [String] = []
    private(set) var removed: [String] = []
    private(set) var execCount = 0
    private var mountsPerCreate: [[String]] = []
    private var workdirsPerCreate: [String] = []
    private var execTimeouts: [Int?] = []
    private var execWorkdirs: [String] = []
    var existing: [String] = []                 // returned by list()
    var execResult: (String, String, Int32) = ("ok", "", 0)
    var failNextExec = false                     // throw once, then succeed
    var nextExecError: Error?                    // throw this once, then succeed
    var nextCreateError: Error?                  // throw this once, then succeed
    private var networksPerCreate: [NetworkMode] = []
    private(set) var networksEnsured: [String] = []
    var nextNetworkError: Error?
    var failRemove = false                       // every delete fails, leaving the container

    func createDetached(name: String, image: String, mounts: [String], workdir: String, network: NetworkMode) async throws {
        await Task.yield()
        try? await Task.sleep(nanoseconds: 10_000_000) // 10ms: let all concurrent callers park here before any completes
        if let scripted = lock.withLock({ () -> Error? in let e = nextCreateError; nextCreateError = nil; return e }) {
            throw scripted
        }
        lock.withLock {
            created.append(name); mountsPerCreate.append(mounts); workdirsPerCreate.append(workdir)
            networksPerCreate.append(network)
        }
    }
    func ensureIsolatedNetwork(named name: String) async throws {
        if let scripted = lock.withLock({ () -> Error? in let e = nextNetworkError; nextNetworkError = nil; return e }) {
            throw scripted
        }
        lock.withLock { networksEnsured.append(name) }
    }
    func exec(name: String, workdir: String, command: String, timeoutSeconds: Int?) async throws -> (stdout: String, stderr: String, exitCode: Int32) {
        let (fail, scripted, r) = lock.withLock { () -> (Bool, Error?, (String, String, Int32)) in
            execCount += 1
            execTimeouts.append(timeoutSeconds)
            execWorkdirs.append(workdir)
            let f = failNextExec; failNextExec = false
            let e = nextExecError; nextExecError = nil
            return (f, e, execResult)
        }
        if let scripted { throw scripted }
        if fail { throw ContainerRuntimeError.launchFailed("boom") }
        return r
    }
    /// Refuses on a cancelled task, exactly as `CLIProcessRunner.run` does: it will not launch a
    /// child for a caller that has already given up, so a cleanup that goes down the ordinary path
    /// from a cancelled create spawns neither `stop` nor `delete`.
    /// `failRemove`: the delete exits non-zero, so the container is still there.
    /// The output limit each capped exec asked for (#709).
    private var limits: [Int] = []
    var execLimits: [Int] { lock.withLock { limits } }
    func exec(name: String, workdir: String, command: String, timeoutSeconds: Int?, outputLimit: Int) async throws -> ExecOutput {
        lock.withLock { limits.append(outputLimit) }
        return ExecOutput.capping(try await exec(name: name, workdir: workdir, command: command, timeoutSeconds: timeoutSeconds),
                                  at: outputLimit)
    }
    func remove(name: String) async -> Bool {
        guard !Task.isCancelled else { return false }
        lock.withLock { removed.append(name) }
        return !lock.withLock { failRemove }
    }
    private var listCalls = 0
    func list(prefix: String) async -> [String] {
        lock.withLock { listCalls += 1; return existing.filter { $0.hasPrefix(prefix) } }
    }
    var listCount: Int { lock.withLock { listCalls } }

    var createdCount: Int { lock.withLock { created.count } }
    var removedNames: [String] { lock.withLock { removed } }
    var createdMounts: [[String]] { lock.withLock { mountsPerCreate } }
    var lastExecTimeout: Int? { lock.withLock { execTimeouts.last ?? nil } }
    var createdNetworks: [NetworkMode] { lock.withLock { networksPerCreate } }
    var createdWorkdirs: [String] { lock.withLock { workdirsPerCreate } }
    var execedWorkdirs: [String] { lock.withLock { execWorkdirs } }
}

@Suite("SandboxSessionManager", .timeLimit(.minutes(1)))
struct SandboxSessionManagerTests {
    private func mgr(_ runtime: ContainerRuntime) -> SandboxSessionManager {
        SandboxSessionManager(runtime: runtime, image: { "ubuntu:latest" })
    }

    @Test("runReporting says the command failed from its exit status, and counts a timeout as failed (#1903)")
    func reportsFailure() async {
        let rt = MockRuntime()
        let m = mgr(rt)
        let id = UUID()
        rt.execResult = ("matched: could not resolve host", "", 0)
        #expect(await m.runReporting(command: "grep x", conversationId: id, workspace: "/ws")
                == SandboxRun(output: "matched: could not resolve host", failed: false))
        rt.execResult = ("curl: (6) Could not resolve host: example.com", "", 6)
        #expect(await m.runReporting(command: "curl x", conversationId: id, workspace: "/ws").failed)
        rt.nextExecError = ContainerRuntimeError.timedOut(elapsedSeconds: 1)
        #expect(await m.runReporting(command: "sleep 9", conversationId: id, workspace: "/ws").failed, "no exit status: failed")
        rt.execResult = ("ok", "", 0)
        #expect(await m.run(command: "echo hi", conversationId: id, workspace: "/ws") == "ok", "run is runReporting's output")
    }

    @Test("first command lazily creates exactly one container")
    func lazyCreate() async {
        let rt = MockRuntime()
        let m = mgr(rt)
        let id = UUID()
        _ = await m.run(command: "echo hi", conversationId: id, workspace: "/ws")
        #expect(rt.createdCount == 1)
        #expect(await m.hasSession(id))
    }

    /// A create that failed can still have left a container behind — it has a ceiling now, and a
    /// create killed at it may go on to finish daemon-side. The name is a pure function of the
    /// conversation, so anything left under it would fail every later command in that conversation
    /// with "already exists" until the next launch sweeps it.
    @Test("a failed create is swept up, and the next command can still start a container")
    func failedCreateRemovesWhatItMayHaveLeft() async {
        let rt = MockRuntime()
        let m = mgr(rt)
        let id = UUID()
        rt.nextCreateError = ContainerRuntimeError.timedOut(elapsedSeconds: 1_200.4)

        let first = await m.run(command: "a", conversationId: id, workspace: "/ws")

        #expect(first.hasPrefix("Error:"))
        #expect(rt.removedNames == ["\(SandboxSessionManager.namePrefix)\(id.uuidString.lowercased())"],
                "the name the create was given, removed exactly once")
        #expect(!(await m.hasSession(id)))

        // And the conversation is not poisoned: the next command creates and runs.
        let second = await m.run(command: "b", conversationId: id, workspace: "/ws")
        #expect(second == "ok")
        #expect(rt.createdCount == 1, "one container, built by the second command")
    }

    @Test("concurrent first commands still create exactly one container")
    func concurrentCreateOnce() async {
        let rt = MockRuntime()
        let m = mgr(rt)
        let id = UUID()
        await withTaskGroup(of: Void.self) { g in
            for _ in 0..<8 { g.addTask { _ = await m.run(command: "echo", conversationId: id, workspace: "/ws") } }
            await g.waitForAll()
        }
        #expect(rt.createdCount == 1)
    }

    @Test("second command reuses the container (no new create)")
    func reuse() async {
        let rt = MockRuntime()
        let m = mgr(rt)
        let id = UUID()
        _ = await m.run(command: "a", conversationId: id, workspace: "/ws")
        _ = await m.run(command: "b", conversationId: id, workspace: "/ws")
        #expect(rt.createdCount == 1)
        #expect(rt.execCount == 2)
    }

    @Test("changing workspace removes old container and creates a new one")
    func workspaceChange() async {
        let rt = MockRuntime()
        let m = mgr(rt)
        let id = UUID()
        _ = await m.run(command: "a", conversationId: id, workspace: "/ws1")
        _ = await m.run(command: "b", conversationId: id, workspace: "/ws2")
        #expect(rt.createdCount == 2)
        #expect(rt.removedNames.count == 1)
    }

    @Test("output matches host formatting: stderr labeled, empty -> Success")
    func formatting() async {
        let rt = MockRuntime()
        rt.execResult = ("", "", 0)
        let m = mgr(rt)
        let out = await m.run(command: "x", conversationId: UUID(), workspace: nil)
        #expect(out == "Success")

        let rt2 = MockRuntime()
        rt2.execResult = ("hello", "warn", 0)
        let m2 = mgr(rt2)
        let out2 = await m2.run(command: "x", conversationId: UUID(), workspace: nil)
        #expect(out2 == "hello\nStderr: warn")
    }

    @Test("endSession removes the container; next run recreates")
    func endSession() async {
        let rt = MockRuntime()
        let m = mgr(rt)
        let id = UUID()
        _ = await m.run(command: "a", conversationId: id, workspace: "/ws")
        await m.endSession(id)
        #expect(!(await m.hasSession(id)))
        #expect(rt.removedNames.count == 1)
        _ = await m.run(command: "b", conversationId: id, workspace: "/ws")
        #expect(rt.createdCount == 2)
    }

    @Test("reapOrphans removes every container with this home's prefix")
    func reapOrphans() async {
        let rt = MockRuntime()
        let p = SandboxSessionManager.namePrefix
        rt.existing = ["\(p)aaa", "\(p)bbb", "other-ccc"]
        let m = mgr(rt)
        await m.reapOrphans()
        #expect(rt.removedNames.sorted() == ["\(p)aaa", "\(p)bbb"])
    }

    /// The home's prefix is shared on purpose — a gate's container carries it so that one left by
    /// a crash is swept too — which means the prefix alone does not mean "an orphan". A sweep must
    /// leave alone the sessions this manager is holding and the gates that are mid-evaluation.
    @Test("reapOrphans spares a live session and a gate container that is in flight")
    func reapOrphansSparesLiveWork() async {
        let rt = MockRuntime()
        let m = mgr(rt)
        let id = UUID()
        _ = await m.run(command: "a", conversationId: id, workspace: "/ws")
        let live = "\(SandboxSessionManager.namePrefix)\(id.uuidString.lowercased())"
        let gate = "\(SandboxSessionManager.namePrefix)gate-\(UUID().uuidString.lowercased())"
        let orphan = "\(SandboxSessionManager.namePrefix)orphan"
        rt.existing = [live, gate, orphan]

        await m.reapOrphans(inFlightGates: [gate])

        #expect(rt.removedNames == [orphan], "only what nobody is using")
        #expect(await m.hasSession(id), "the live conversation still has its container")
    }

    /// #364: a sandboxed hook's container carries the home's prefix too, so one in flight is spared
    /// while one a crash left behind (registered by nobody in this process) is still swept.
    @Test("reapOrphans spares an in-flight hook container and sweeps an orphaned one")
    func reapOrphansSparesInFlightHook() async {
        let rt = MockRuntime()
        let m = mgr(rt)
        let live = "\(SandboxSessionManager.namePrefix)hook-\(UUID().uuidString.lowercased())"
        let orphan = "\(SandboxSessionManager.namePrefix)hook-\(UUID().uuidString.lowercased())"
        rt.existing = [live, orphan]

        await m.reapOrphans(inFlightGates: [], inFlightEphemeral: [live])

        #expect(rt.removedNames == [orphan])
    }

    /// #364: a session-less `run_command`'s `iris-run-*` container is the same case as a hook's.
    @Test("reapOrphans spares an in-flight run_command container and sweeps an orphaned one")
    func reapOrphansSparesInFlightRun() async {
        let rt = MockRuntime()
        let m = mgr(rt)
        let live = "\(SandboxSessionManager.namePrefix)run-\(UUID().uuidString.lowercased())"
        let orphan = "\(SandboxSessionManager.namePrefix)run-\(UUID().uuidString.lowercased())"
        rt.existing = [live, orphan]

        await m.reapOrphans(inFlightGates: [], inFlightEphemeral: [live])

        #expect(rt.removedNames == [orphan])
    }

    /// A container registered and created while the listing runs is listed, so the spare set
    /// must be read after the listing. Here the name is in flight only once `list` has been called.
    @Test("reapOrphans reads the in-flight names after listing, not before")
    func reapOrphansSnapshotsAfterListing() async {
        let rt = MockRuntime()
        let m = mgr(rt)
        let late = "\(SandboxSessionManager.namePrefix)run-\(UUID().uuidString.lowercased())"
        let orphan = "\(SandboxSessionManager.namePrefix)orphan"
        rt.existing = [late, orphan]

        await m.reapOrphans(inFlight: { rt.listCount > 0 ? [late] : [] })

        #expect(rt.removedNames == [orphan], "the late registration was swept")
    }

    /// The name stays registered until the delete after a timeout or cancel has run, then is
    /// released. `/usr/bin/true` stands in for the `container` binary. Reads only its own name from
    /// the shared registry, so a concurrent suite cannot change the answer.
    @Test("a run_command container stays registered through its delete, then is released")
    func ephemeralDeleteReleasesName() async {
        let name = "iris-run-\(UUID().uuidString.lowercased())"
        #expect(await EphemeralContainerRegistry.shared.register(name))
        #expect(await EphemeralContainerRegistry.shared.current().contains(name))
        EphemeralContainerRegistry.deleteNow(binary: "/usr/bin/true", name: name)
        let deadline = TestClock.deadline(5)
        while TestClock.now() < deadline, await EphemeralContainerRegistry.shared.current().contains(name) {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(!(await EphemeralContainerRegistry.shared.current().contains(name)))
    }

    @Test("the ephemeral registry holds a name only while it is registered")
    func hookRegistryLifetime() async {
        let registry = EphemeralContainerRegistry()
        let name = "iris-hook-\(UUID().uuidString.lowercased())"
        #expect(await registry.register(name))
        #expect(await registry.current() == [name])
        await registry.unregister(name)
        #expect(await registry.current().isEmpty)
    }

    /// R34: cleanup must survive the caller's cancellation, because that is exactly when a
    /// container is left behind — `CLIProcessRunner` will not launch a child for a task that has
    /// already given up, so `stop` and `delete` never spawn. Asserted on the mechanism itself:
    /// `SandboxSessionManager.create`'s own cleanup is insulated from this today by the create
    /// barrier's unstructured task, and a gate's is not (`GateEvaluatorTests`).
    @Test("a remove issued from a cancelled task still reaches the runtime")
    func removeSurvivesCancellation() async throws {
        let rt = MockRuntime()
        let call = Task {
            while !Task.isCancelled { try? await Task.sleep(nanoseconds: 5_000_000) }
            _ = await rt.remove(name: "iris-plain")
            await rt.removeIgnoringCancellation(name: "iris-cleanup")
        }
        call.cancel()
        try await value(of: call)

        #expect(rt.removedNames == ["iris-cleanup"],
                "the ordinary route launches nothing from a cancelled task; the cleanup route does")
    }

    @Test("reapIdle removes only stale sessions; next run recreates with a reset notice")
    func reapIdleAndNotice() async {
        let rt = MockRuntime()
        let m = mgr(rt)
        let id = UUID()
        _ = await m.run(command: "a", conversationId: id, workspace: "/ws")
        // Everything is stale relative to a far-future 'now'.
        await m.reapIdle(olderThan: 60, now: Date().addingTimeInterval(3600))
        #expect(!(await m.hasSession(id)))
        let out = await m.run(command: "b", conversationId: id, workspace: "/ws")
        #expect(out.hasPrefix("[sandbox]"))
        #expect(out.contains("reclaimed"))
        // The notice itself, whole: the shipped sandbox skill quotes its start (SessionWordingTests).
        #expect(out.hasPrefix(SandboxSessionManager.resetNotice + "\n\n"))
    }

    @Test("first-ever creation emits no reset notice")
    func firstCreateNoNotice() async {
        let rt = MockRuntime()
        let m = mgr(rt)
        let out = await m.run(command: "a", conversationId: UUID(), workspace: "/ws")
        #expect(!out.hasPrefix("[sandbox]"))
    }

    @Test("exec failing once triggers a single recreate+retry and a reset notice")
    func selfHeal() async {
        let rt = MockRuntime()
        rt.failNextExec = true
        let m = mgr(rt)
        let id = UUID()
        let out = await m.run(command: "a", conversationId: id, workspace: "/ws")
        #expect(rt.createdCount == 2)   // initial + recreate
        #expect(out.hasPrefix("[sandbox]"))
    }

    // MARK: - #282: the network and the working directory's mount

    @Test("an isolated session ensures the network before its create, and a changed network recreates")
    func isolatedNetworkIsEnsuredAndPinned() async {
        let rt = MockRuntime()
        let m = mgr(rt)
        let id = UUID()
        _ = await m.run(command: "a", conversationId: id, workspace: "/ws", network: .isolated)
        #expect(rt.networksEnsured == ["iris-isolated"])
        #expect(rt.createdNetworks == [.isolated])
        _ = await m.run(command: "b", conversationId: id, workspace: "/ws", network: .isolated)
        #expect(rt.createdCount == 1 && rt.networksEnsured.count == 1, "the network is ensured per create, not per command")
        _ = await m.run(command: "c", conversationId: id, workspace: "/ws", network: .default)
        #expect(rt.createdCount == 2 && rt.removedNames.count == 1, "a different network is a different container")
        #expect(rt.createdNetworks == [.isolated, .default])
    }

    /// #1630 (the planner's check): a role session switching between the owner's turns (network on) and a guest-steered
    /// one (network off, #1088 S3) never reuses the other's container, either way, so nothing a guest's turn installed
    /// runs with the network on, and nothing runs networked on a guest's turn.
    @Test("an owner's networked container is never reused by an isolated turn, nor the reverse (#1630)")
    func networkSwitchNeverReuses() async {
        let rt = MockRuntime()
        let m = mgr(rt)
        let id = UUID()
        _ = await m.run(command: "owner", conversationId: id, workspace: "/ws", network: .default)
        _ = await m.run(command: "guest", conversationId: id, workspace: "/ws", network: .isolated)
        #expect(rt.createdCount == 2 && rt.removedNames.count == 1, "the owner's container is removed, not lent to the guest's turn")
        _ = await m.run(command: "owner again", conversationId: id, workspace: "/ws", network: .default)
        #expect(rt.createdCount == 3 && rt.removedNames.count == 2, "the guest's container is removed, not lent back")
        #expect(rt.createdNetworks == [.default, .isolated, .default])
    }

    /// #1646: the switch's new container has none of what the other side installed, so the run that got it says so.
    @Test("a network switch, either way, prefixes the switch notice; the same mode twice and a first create don't")
    func networkSwitchCarriesNotice() async {
        let rt = MockRuntime()
        let m = mgr(rt)
        let id = UUID()
        let first = await m.run(command: "owner", conversationId: id, workspace: "/ws", network: .default)
        #expect(!first.hasPrefix("[sandbox]"), "a first create says nothing")
        let same = await m.run(command: "owner again", conversationId: id, workspace: "/ws", network: .default)
        #expect(!same.hasPrefix("[sandbox]"), "an unchanged mode says nothing")
        let toGuest = await m.run(command: "guest", conversationId: id, workspace: "/ws", network: .isolated)
        #expect(toGuest.hasPrefix(SandboxSessionManager.toIsolatedNotice + "\n\n"), "owner to guest: \(toGuest)")
        #expect(toGuest.contains("can't be reinstalled from here") && !toGuest.contains("Re-run any setup"), "no internet: no reinstall advice")
        let guestAgain = await m.run(command: "guest again", conversationId: id, workspace: "/ws", network: .isolated)
        #expect(!guestAgain.hasPrefix("[sandbox]"), "only the run that got the new container carries it")
        let toOwner = await m.run(command: "owner", conversationId: id, workspace: "/ws", network: .default)
        #expect(toOwner.hasPrefix(SandboxSessionManager.toNetworkNotice + "\n\n"), "guest to owner: \(toOwner)")
        #expect(toOwner.contains("Re-run any setup"), "with the network back, reinstalling works")
        #expect(rt.createdCount == 3)
    }

    /// dev-3's review: the switch removes the old container before the create, so a first call that returns before
    /// running anything must leave the notice for the call that does.
    @Test("a switch whose first call runs nothing keeps the notice for the next call that runs")
    func switchNoticeSurvivesFailedCreate() async {
        let rt = MockRuntime()
        let m = mgr(rt)
        let id = UUID()
        _ = await m.run(command: "owner installs", conversationId: id, workspace: "/ws", network: .default)
        // A failed isolated network runs nothing and isn't retried (a failed create is retried once, and runs).
        rt.nextNetworkError = ContainerRuntimeError.networkFailed("permission denied")
        let failed = await m.run(command: "guest", conversationId: id, workspace: "/ws", network: .isolated)
        #expect(failed == SandboxSessionManager.isolatedNetworkError("permission denied"), "nothing ran: \(failed)")
        #expect(rt.createdCount == 1)
        let retry = await m.run(command: "guest again", conversationId: id, workspace: "/ws", network: .isolated)
        #expect(retry.hasPrefix(SandboxSessionManager.toIsolatedNotice + "\n\n"), "\(retry)")
        let after = await m.run(command: "guest once more", conversationId: id, workspace: "/ws", network: .isolated)
        #expect(!after.hasPrefix("[sandbox]"), "written once: \(after)")
    }

    /// #1720: a workspace or mount change replaces the container too, and its first result says so.
    @Test("a changed workspace, and a changed mount list, each prefix the workspace-or-mounts notice once; an unchanged call doesn't")
    func workspaceOrMountChangeCarriesNotice() async {
        let rt = MockRuntime()
        let m = mgr(rt)
        let id = UUID()
        let first = await m.run(command: "a", conversationId: id, workspace: "/ws")
        #expect(!first.hasPrefix("[sandbox]"), "a first create says nothing")
        let same = await m.run(command: "b", conversationId: id, workspace: "/ws")
        #expect(!same.hasPrefix("[sandbox]"), "an unchanged call says nothing: \(same)")
        let moved = await m.run(command: "c", conversationId: id, workspace: "/other")
        #expect(moved.hasPrefix(SandboxSessionManager.mountsChangedNotice + "\n\n"), "workspace moved: \(moved)")
        let again = await m.run(command: "d", conversationId: id, workspace: "/other")
        #expect(!again.hasPrefix("[sandbox]"), "only the run that got the new container carries it")
        let mounted = await m.run(command: "e", conversationId: id, workspace: "/other", extraMounts: ["/data:ro"])
        #expect(mounted.hasPrefix(SandboxSessionManager.mountsChangedNotice + "\n\n"), "a mount added: \(mounted)")
        let unmounted = await m.run(command: "f", conversationId: id, workspace: "/other")
        #expect(unmounted.hasPrefix(SandboxSessionManager.mountsChangedNotice + "\n\n"), "a mount dropped: \(unmounted)")
        #expect(rt.createdCount == 4)
    }

    @Test("a network and a mount change together give one notice, the network's, not two stacked (#1720)")
    func networkAndMountsOneNotice() async {
        let rt = MockRuntime()
        let m = mgr(rt)
        let id = UUID()
        _ = await m.run(command: "owner", conversationId: id, workspace: "/ws", network: .default)
        let out = await m.run(command: "guest", conversationId: id, workspace: "/other", network: .isolated)
        #expect(out.hasPrefix(SandboxSessionManager.toIsolatedNotice + "\n\n"), "\(out)")
        #expect(out.components(separatedBy: "[sandbox]").count == 2, "one notice: \(out)")
    }

    @Test("a lost container after a workspace change gets the reset notice, alone (#1720)")
    func lostAfterMountChangeKeepsResetNotice() async {
        let rt = MockRuntime()
        let m = mgr(rt)
        let id = UUID()
        _ = await m.run(command: "a", conversationId: id, workspace: "/ws")
        await m.reapIdle(olderThan: 60, now: Date().addingTimeInterval(3600))
        let out = await m.run(command: "b", conversationId: id, workspace: "/other")
        #expect(out.hasPrefix(SandboxSessionManager.resetNotice + "\n\n"), "\(out)")
        #expect(out.components(separatedBy: "[sandbox]").count == 2, "one notice: \(out)")
    }

    @Test("a lost container still gets the reset notice, not the switch notice")
    func lostSessionKeepsResetNotice() async {
        let rt = MockRuntime()
        let m = mgr(rt)
        let id = UUID()
        _ = await m.run(command: "a", conversationId: id, workspace: "/ws", network: .isolated)
        await m.reapIdle(olderThan: 60, now: Date().addingTimeInterval(3600))
        let out = await m.run(command: "b", conversationId: id, workspace: "/ws", network: .isolated)
        #expect(out.hasPrefix(SandboxSessionManager.resetNotice + "\n\n"), "\(out)")
    }

    @Test("a network that cannot be created runs nothing and says why")
    func networkFailureRunsNothing() async {
        let rt = MockRuntime()
        rt.nextNetworkError = ContainerRuntimeError.networkFailed("permission denied")
        let m = mgr(rt)
        let out = await m.run(command: "a", conversationId: UUID(), workspace: "/ws", network: .isolated)
        #expect(out == SandboxSessionManager.isolatedNetworkError("permission denied"))
        #expect(rt.execCount == 0 && rt.createdCount == 0)
        #expect(rt.removedNames == [], "nothing was created, so there is nothing to sweep up")
    }

    // MARK: - #293: the isolated-network check self-heals like a failed create does

    /// Counts calls from a `@Sendable` closure without racing.
    private final class CallCount: @unchecked Sendable {
        private let lock = NSLock(); private var n = 0
        func bump() -> Int { lock.withLock { n += 1; return n } }
        var value: Int { lock.withLock { n } }
    }

    /// #293: `ensureIsolatedNetwork` used to fail the run outright on a stopped system, never
    /// reaching the self-start a stopped-system `createFailed` already gets. `MockRuntime.nextNetworkError`
    /// is consumed exactly once, so a second `ensureIsolatedNetwork` call (the post-start retry)
    /// succeeds on its own — the run should go on to create the container and execute.
    @Test("a network: false run with the system stopped self-starts once and then succeeds")
    func networkSelfHealsOnceThenSucceeds() async {
        let rt = MockRuntime()
        rt.nextNetworkError = ContainerRuntimeError.networkFailed("unauthorized request")
        let starts = CallCount()
        let m = SandboxSessionManager(runtime: rt, image: { "ubuntu:latest" },
                                      startContainerSystem: { _ = starts.bump(); return true })
        let out = await m.run(command: "a", conversationId: UUID(), workspace: "/ws", network: .isolated)
        #expect(out == "ok")
        #expect(starts.value == 1)
        #expect(rt.networksEnsured == ["iris-isolated"], "the retry's own ensure succeeded")
        #expect(rt.createdCount == 1)
    }

    /// #293: a failure that does not read like "the system isn't running" fails closed with no
    /// self-start attempted — per spec §0.7 this is not a general retry-on-any-failure.
    /// (`networkFailureRunsNothing` above already pins the "fails closed" half; this adds the
    /// "no start was attempted" assertion the plain mock cannot otherwise make visible.)
    @Test("a different network failure still fails closed, with no self-start attempted")
    func networkOtherFailureNoSelfStart() async {
        let rt = MockRuntime()
        rt.nextNetworkError = ContainerRuntimeError.networkFailed("permission denied")
        let starts = CallCount()
        let m = SandboxSessionManager(runtime: rt, image: { "ubuntu:latest" },
                                      startContainerSystem: { _ = starts.bump(); return true })
        let out = await m.run(command: "a", conversationId: UUID(), workspace: "/ws", network: .isolated)
        #expect(out == SandboxSessionManager.isolatedNetworkError("permission denied"))
        #expect(starts.value == 0)
        #expect(rt.createdCount == 0)
    }

    /// #293: even when the post-start retry fails too, the self-start fires exactly once.
    @Test("the self-start is attempted at most once, even if the retry still fails")
    func networkSelfHealAtMostOnce() async {
        final class AlwaysFailing: ContainerRuntime, @unchecked Sendable {
            func createDetached(name: String, image: String, mounts: [String], workdir: String, network: NetworkMode) async throws {}
            func ensureIsolatedNetwork(named name: String) async throws {
                throw ContainerRuntimeError.networkFailed("unauthorized request")   // never recovers
            }
            func exec(name: String, workdir: String, command: String, timeoutSeconds: Int?) async throws -> (stdout: String, stderr: String, exitCode: Int32) { ("", "", 0) }
            func remove(name: String) async -> Bool { true }
            func list(prefix: String) async -> [String] { [] }
        }
        let rt = AlwaysFailing()
        let starts = CallCount()
        let m = SandboxSessionManager(runtime: rt, image: { "ubuntu:latest" },
                                      startContainerSystem: { _ = starts.bump(); return true })
        let out = await m.run(command: "a", conversationId: UUID(), workspace: "/ws", network: .isolated)
        #expect(out == SandboxSessionManager.isolatedNetworkError("unauthorized request"))
        #expect(starts.value == 1, "one attempt, not a loop")
    }

    /// §0.7 through the manager: `NetworkMode.forGrant` decides, and the decision reaches the
    /// create — on the mock as the recorded mode, and on the real runtime as the argv.
    @Test("NetworkMode.forGrant: no grant and network on keep the default; network off is isolated, ensured, and on the argv")
    func networkFollowsTheGrant() async {
        let rt = MockRuntime()
        let m = mgr(rt)
        let proj = ContainerMount(source: "/ws")
        _ = await m.run(command: "a", conversationId: UUID(), workspace: "/ws", network: NetworkMode.forGrant(nil))
        _ = await m.run(command: "a", conversationId: UUID(), workspace: "/ws",
                        network: NetworkMode.forGrant(JobGrant(mounts: [proj], network: true)))
        #expect(rt.createdNetworks == [.default, .default] && rt.networksEnsured.isEmpty,
                "neither an ungranted run nor a network-on grant touches the isolated network")
        _ = await m.run(command: "a", conversationId: UUID(), workspace: "/ws",
                        network: NetworkMode.forGrant(JobGrant(mounts: [proj], network: false)))
        #expect(rt.createdNetworks == [.default, .default, .isolated])
        #expect(rt.networksEnsured == [NetworkMode.isolatedNetworkName])

        let launcher = RecordingLauncher(result: ("[]", "", 0))   // `network ls`: nothing there yet
        let cli = SandboxSessionManager(runtime: CLIContainerRuntime(launch: launcher.launch), image: { "img" })
        let id = UUID()
        _ = await cli.run(command: "a", conversationId: id, workspace: "/ws",
                          network: NetworkMode.forGrant(JobGrant(mounts: [proj], network: false)))
        #expect(launcher.argv.prefix(3).map { Array($0) } == [
            ["network", "ls", "--format", "json"],
            ["network", "create", "--internal", "iris-isolated"],
            ["run", "-d", "--init", "--name", "\(SandboxSessionManager.namePrefix)\(id.uuidString.lowercased())",
             "--mount", "type=virtiofs,source=/ws,target=/ws",
             "--mount", "type=virtiofs,source=/ws/.iris,target=/ws/.iris,readonly",
             "--network", "iris-isolated", "--no-dns",
             "-w", "/ws", "img", "sleep", "infinity"],
        ])
    }

    /// The working directory is the first read-write mount; the container's `-w` is that mount's
    /// TARGET, and the mount is made once, at the target — never a second time at its source.
    @Test("a working directory with a named target: -w is the target, mounted once at the target")
    func namedTargetIsTheWorkdirAndMountedOnce() async throws {
        let rt = MockRuntime()
        let m = mgr(rt)
        let grant = JobGrant(mounts: [ContainerMount(source: "/host/dir", target: "/work"),
                                      ContainerMount(source: "/ref", readOnly: true)])
        _ = await m.run(command: "a", conversationId: UUID(), workspace: grant.workspaceMount,
                        extraMounts: grant.extraMountEntries())
        #expect(rt.createdMounts == [["/host/dir:/work", "/host/dir/.iris:/work/.iris:ro", "/ref:ro"]],
                "no identity mount of /host/dir beside it; its .iris/ read-only at the target (#617)")
        #expect(try ContainerMount.argument(for: "/host/dir:/work") == "type=virtiofs,source=/host/dir,target=/work")
        #expect(rt.createdWorkdirs == ["/work"])
        #expect(rt.execedWorkdirs == ["/work"])
        #expect(grant.workingDirectory == "/host/dir", "the conversation's workspacePath is still the host side")
    }

    /// The seam is typed so that a `:` inside a host path can never be read as a target. macOS
    /// allows one in a name (Finder writes one for every `/` typed), and an ungranted workspace
    /// bound to such a directory was refused by `ContainerMount.argument(for:)` before this task:
    /// the same entry, the same sentence, and no container.
    @Test("an ungranted workspace path containing ':' is still refused, with the sentence it always got")
    func colonInWorkspacePathStillRefused() async {
        let launcher = RecordingLauncher()
        let m = SandboxSessionManager(runtime: CLIContainerRuntime(launch: launcher.launch), image: { "img" })
        let out = await m.run(command: "a", conversationId: UUID(),
                              workspace: ContainerMount(source: "/Users/me/Documents/Backup:/x"))
        #expect(out == "Error: the mount `/Users/me/Documents/Backup:/x:/Users/me/Documents/Backup:/x` cannot be used — expected source[:target][:ro].")
        #expect(!launcher.argv.contains { $0.first == "run" }, "no container was created")
    }
}
