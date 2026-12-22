import Testing
import Foundation
@testable import IrisKit

/// #1683 (I-313 (c)): `/jobs narrow` takes access away from a job's grant in place, and nothing it does can widen one.
/// The pure rule (`JobGrant.narrowed`, `isSubGrant(of:)`), the parse, and the command against a job in an in-memory
/// store. No test touches the Keychain, the VM or a real mount.
@MainActor
@Suite("Narrowing a job's grant in place (#1683)", .timeLimit(.minutes(1)))
struct JobGrantNarrowingTests {
    private static let rw = ContainerMount(source: "/srv/work")
    private static let ro = ContainerMount(source: "/srv/ref", readOnly: true)
    private static let rw2 = ContainerMount(source: "/srv/cache", target: "/cache")
    private static let grant = JobGrant(mounts: [rw, ro, rw2], network: true)

    // MARK: The rule

    @Test("each of the three moves narrows")
    func eachMoveNarrows() throws {
        let off = try Self.grant.narrowed(.networkOff).get()
        #expect(off == JobGrant(mounts: [Self.rw, Self.ro, Self.rw2], network: false))

        let dropped = try Self.grant.narrowed(.unmount("/srv/cache")).get()
        #expect(dropped == JobGrant(mounts: [Self.rw, Self.ro], network: true))

        let readOnly = try Self.grant.narrowed(.readOnly("/srv/cache")).get()
        #expect(readOnly.mounts.last == ContainerMount(source: "/srv/cache", target: "/cache", readOnly: true),
                "the target is kept")
        for result in [off, dropped, readOnly] { #expect(result.isSubGrant(of: Self.grant)) }
    }

    @Test("a move with nothing to do, or a path the grant doesn't have, is refused and changes nothing")
    func noOpsAreRefused() {
        let quiet = JobGrant(mounts: [Self.rw, Self.ro], network: false)
        for (move, says) in [(JobGrant.Narrowing.networkOff, "already off"), (.readOnly("/srv/ref"), "already read-only"),
                             (.unmount("/srv/elsewhere"), "no mount of /srv/elsewhere"), (.readOnly("/nope"), "no mount of /nope")] {
            guard case .failure(let why) = quiet.narrowed(move) else { Issue.record("\(move) applied"); continue }
            #expect(why.text.contains(says), "\(why.text)")
        }
    }

    @Test("a narrowing that would put a read-only mount first while a later one is read-write is refused with the order")
    func workingDirectoryOrder() throws {
        // Dropping the working directory leaves /srv/ref (read-only) first while /srv/cache is read-write.
        guard case .failure(let why) = Self.grant.narrowed(.unmount("/srv/work")) else {
            Issue.record("the working directory's drop applied"); return
        }
        #expect(why.text.contains("Make /srv/cache read-only or unmount it first"))
        // The order it names works: /srv/cache first, then the working directory.
        let step = try Self.grant.narrowed(.readOnly("/srv/cache")).get()
        let done = try step.narrowed(.unmount("/srv/work")).get()
        let allReadOnly = done.mounts.allSatisfy { $0.readOnly }
        #expect(allReadOnly)
        #expect(done.isSubGrant(of: Self.grant))
    }

    @Test("dropping every mount leaves a grant of no mounts, never no grant")
    func lastMountLeavesAnEmptyGrant() throws {
        let one = JobGrant(mounts: [Self.rw], network: false)
        let empty = try one.narrowed(.unmount("/srv/work")).get()
        #expect(empty.mounts.isEmpty)
        #expect(empty.sentence == "Grant: no mounts · network off.")
    }

    @Test("a nested mount is never unmounted in place, on the Mac or in the container, whatever either mode")
    func nestedIsRefused() {
        let cases: [(JobGrant, String)] = [
            // A read-only mount inside a read-write one: its path would fall to the outer mount.
            (JobGrant(mounts: [ContainerMount(source: "/srv/proj"), ContainerMount(source: "/srv/proj/locked", readOnly: true)],
                      network: false), "/srv/proj/locked"),
            // Read-write inside read-write: the outer's overlays (`.iris`, the git dir) would no longer cover it.
            (JobGrant(mounts: [ContainerMount(source: "/srv/proj"), ContainerMount(source: "/srv/proj/sub")], network: false),
             "/srv/proj/sub"),
            // Read-write inside read-only.
            (JobGrant(mounts: [ContainerMount(source: "/srv/ref", readOnly: true), ContainerMount(source: "/srv/ref/out")],
                      network: false), "/srv/ref/out"),
            // In the container: a target inside another's target, its source elsewhere.
            (JobGrant(mounts: [ContainerMount(source: "/srv/proj", target: "/work"),
                               ContainerMount(source: "/srv/secrets", target: "/work/cfg", readOnly: true)], network: false),
             "/srv/secrets"),
            // Two mounts at one container path (dev-2's tie).
            (JobGrant(mounts: [ContainerMount(source: "/srv/a", target: "/data"),
                               ContainerMount(source: "/srv/b", target: "/data", readOnly: true)], network: false), "/srv/b"),
        ]
        for (grant, path) in cases {
            guard case .failure(let why) = grant.narrowed(.unmount(path)) else { Issue.record("\(path) was unmounted"); continue }
            #expect(why.text.contains("can't be unmounted in place") && why.text.contains("Re-create the job"), "\(why.text)")
        }
    }

    @Test("the outer mount of a nested pair can be unmounted, and the inner made read-only")
    func outerAndReadOnlyStillWork() throws {
        let grant = JobGrant(mounts: [ContainerMount(source: "/srv/proj"), ContainerMount(source: "/srv/proj/sub")], network: false)
        #expect(try grant.narrowed(.unmount("/srv/proj")).get().mounts == [ContainerMount(source: "/srv/proj/sub")])
        #expect(try grant.narrowed(.readOnly("/srv/proj/sub")).get().mounts.last?.readOnly == true)
    }

    @Test("the comparator says no to every widening")
    func comparatorRefusesWidenings() {
        let base = JobGrant(mounts: [Self.rw, Self.ro], network: false)
        let widenings = [
            JobGrant(mounts: [Self.rw, Self.ro], network: true),                                         // network on
            JobGrant(mounts: [Self.rw, ContainerMount(source: "/srv/ref")], network: false),             // ro to rw
            JobGrant(mounts: [Self.rw, Self.ro, Self.rw2], network: false),                              // a new mount
            JobGrant(mounts: [ContainerMount(source: "/srv/work", target: "/elsewhere"), Self.ro], network: false), // a moved target
            JobGrant(mounts: [ContainerMount(source: "/srv/work/../x"), Self.ro], network: false),       // a changed path
        ]
        for wider in widenings { #expect(!wider.isSubGrant(of: base), "\(wider.describe())") }
        // Fewer entries can still widen: with the nested read-only mount gone, its path is read-write (#1838 review).
        let nested = JobGrant(mounts: [ContainerMount(source: "/srv/proj"), ContainerMount(source: "/srv/proj/locked", readOnly: true)],
                              network: false)
        #expect(!JobGrant(mounts: [ContainerMount(source: "/srv/proj")], network: false).isSubGrant(of: nested))
        #expect(base.isSubGrant(of: base))
        #expect(JobGrant(mounts: [Self.ro, Self.rw], network: false).isSubGrant(of: base), "order isn't access")
    }

    /// The core property: over every grant built from a small pool, every in-place operation that applies yields a
    /// sub-grant of what it started from.
    @Test("every in-place operation on every grant in the range is a sub-grant of the original")
    func everyNarrowingIsASubGrant() {
        // Nested on both sides (the planner's #1838 review): a read-only mount inside a read-write one, a read-write
        // one inside a read-only one, and a read-only target inside a read-write target with its source elsewhere.
        let pool = [Self.rw, Self.ro, Self.rw2, ContainerMount(source: "/srv/logs", readOnly: true),
                    ContainerMount(source: "/srv/out", target: "/out"),
                    ContainerMount(source: "/srv/work/locked", readOnly: true),
                    ContainerMount(source: "/srv/ref/build"),
                    ContainerMount(source: "/srv/keys", target: "/srv/work/keys", readOnly: true)]
        var grants: [JobGrant] = []
        for mask in 0..<(1 << pool.count) {
            let mounts = pool.enumerated().filter { mask & (1 << $0.offset) != 0 }.map(\.element)
            for network in [false, true] { grants.append(JobGrant(mounts: mounts, network: network)) }
        }
        var applied = 0
        for grant in grants {
            let paths = grant.mounts.map(\.source) + ["/srv/absent"]
            let moves = [JobGrant.Narrowing.networkOff] + paths.map { .unmount($0) } + paths.map { .readOnly($0) }
            for move in moves {
                guard case .success(let result) = grant.narrowed(move) else { continue }
                applied += 1
                #expect(result.isSubGrant(of: grant), "\(move) on \(grant.describe()) gave \(result.describe())")
                #expect(result != grant, "\(move) applied but changed nothing")
            }
        }
        #expect(applied > 1000, "the range exercised the moves (\(applied) applied)")
    }

    // MARK: The parse

    @Test("narrow reads the move from the left: the name before it, the path after it, quoted or not")
    func parse() {
        #expect(JobsCommand.parse("/jobs narrow nightly sync network off") == .narrow(name: "nightly sync", move: .networkOff))
        #expect(JobsCommand.parse("/jobs narrow nightly unmount /srv/cache") == .narrow(name: "nightly", move: .unmount("/srv/cache")))
        #expect(JobsCommand.parse("/jobs narrow \"Daily digest\" readonly \"/srv/my work\"")
                == .narrow(name: "Daily digest", move: .readOnly("/srv/my work")))
        #expect(JobsCommand.parse("/jobs narrow nightly read-only /srv/cache") == .narrow(name: "nightly", move: .readOnly("/srv/cache")))
        // A path with a space, pasted unquoted as `/jobs` prints it (the minder's review): the move is read from the left.
        #expect(JobsCommand.parse("/jobs narrow nightly unmount /Users/b/Library/Application Support/Iris")
                == .narrow(name: "nightly", move: .unmount("/Users/b/Library/Application Support/Iris")))
        #expect(JobsCommand.parse("/jobs narrow Daily digest readonly /srv/my work/out")
                == .narrow(name: "Daily digest", move: .readOnly("/srv/my work/out")))
        // A path holding a move word: the first move word after the name is the move.
        #expect(JobsCommand.parse("/jobs narrow nightly unmount /srv/my network files")
                == .narrow(name: "nightly", move: .unmount("/srv/my network files")))
        // A name that starts with a move word: only a word after the first counts.
        #expect(JobsCommand.parse("/jobs narrow network watcher network off") == .narrow(name: "network watcher", move: .networkOff))
    }

    @Test("every widening form, and anything else, is refused, never guessed at")
    func parseRefusesWidenings() {
        for line in ["/jobs narrow nightly network on", "/jobs narrow nightly mount /srv/new",
                     "/jobs narrow nightly readwrite /srv/ref", "/jobs narrow nightly rw /srv/ref",
                     "/jobs narrow nightly path /srv/other"] {
            #expect(JobsCommand.parse(line) == .narrowRefused(name: "nightly"), "\(line)")
        }
        #expect(JobsCommand.parse("/jobs narrow nightly network on /srv") == .narrowRefused(name: "nightly"))
        // Nothing that reads as a move: said so, not taken for a widening.
        for line in ["/jobs narrow", "/jobs narrow nightly", "/jobs narrow nightly unmount", "/jobs narrow nightly network",
                     "/jobs narrow unmount /srv/cache", "/jobs narrow nightly please"] {
            #expect(JobsCommand.parse(line) == .narrowUnread, "\(line)")
        }
    }

    // MARK: The command

    private func app(_ jobs: [Job]) throws -> (AppState, UUID) {
        let app = AppState(store: try .inMemory(), tier2Provisioning: .provisioned, tier3Provisioning: .provisioned)
        let id = UUID()
        app.createNewConversation(id: id)
        app.selectedConversationId = id
        for job in jobs { _ = try app.store.ledger.upsert(job) }
        return (app, id)
    }

    private func granted(_ name: String = "nightly", home: UUID? = nil, grant: JobGrant = Self.grant) -> Job {
        Job(name: name, prompt: "p", trigger: .schedule(.interval(seconds: 3600)), profile: .mutating,
            createdInConversationId: home, policy: JobPolicy(grants: grant))
    }

    private func reply(_ app: AppState, _ id: UUID) -> String {
        (app.conversations.first { $0.id == id }?.messages ?? []).filter { $0.role == .command }.map(\.content).joined(separator: "\n")
    }

    /// The stored grant's bytes, keys sorted, so a refusal can be shown to leave it exactly as it was.
    private func storedBytes(_ app: AppState, _ job: Job) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(try #require(try app.store.ledger.job(id: job.id)?.policy.grants))
    }

    @Test("each move is applied in place, persisted, and answered with the new grant")
    func commandPersists() throws {
        for (line, expected) in [("network off", JobGrant(mounts: [Self.rw, Self.ro, Self.rw2], network: false)),
                                 ("unmount /srv/cache", JobGrant(mounts: [Self.rw, Self.ro], network: true)),
                                 ("readonly /srv/cache", JobGrant(mounts: [Self.rw, Self.ro,
                                                                           ContainerMount(source: "/srv/cache", target: "/cache", readOnly: true)],
                                                                  network: true))] {
            let job = granted()
            let (app, id) = try app([job])
            app.sendMessage("/jobs narrow nightly \(line)")
            #expect(try app.store.ledger.job(id: job.id)?.policy.grants == expected, "\(line)")
            #expect(reply(app, id).contains("Narrowed **nightly**"), "\(line): \(reply(app, id))")
            #expect(reply(app, id).contains("Grant: \(expected.describe(hostNote: true))."), "\(line): \(reply(app, id))")
        }
    }

    @Test("every widening form, and every refused narrowing, leaves the stored grant byte-identical")
    func refusalsChangeNothing() throws {
        let job = granted()
        let (app, id) = try app([job])
        let before = try storedBytes(app, job)
        for line in ["network on", "mount /srv/new", "readwrite /srv/ref", "rw /srv/ref", "path /srv/other",
                     "unmount /srv/absent", "readonly /srv/ref", "unmount /srv/work"] {
            app.sendMessage("/jobs narrow nightly \(line)")
            #expect(try storedBytes(app, job) == before, "\(line)")
        }
        #expect(reply(app, id).contains("re-create it with `schedule_job` in its conversation"))
        #expect(reply(app, id).contains("Not changed: **nightly**"))
    }

    @Test("a job with no grant, a read-only one, or none by that name says so")
    func noGrant() throws {
        let plain = Job(name: "reader", prompt: "p", trigger: .schedule(.interval(seconds: 3600)))
        let (app, id) = try app([plain])
        app.sendMessage("/jobs narrow reader network off")
        app.sendMessage("/jobs narrow ghost network off")
        #expect(reply(app, id).contains("**reader** has no grant to narrow: it's a read-only job"))
        #expect(reply(app, id).contains("No job named 'ghost'."))
    }

    @Test("a line it can't read gets its own reply; a network-off reply says the host stays reachable, as /jobs does")
    func unreadAndHostReachable() throws {
        let job = Job(name: "nightly", prompt: "p", trigger: .schedule(.interval(seconds: 3600)), profile: .mutating,
                      policy: JobPolicy(grants: JobGrant(mounts: [Self.rw], network: true)))
        let (app, id) = try app([job])
        app.sendMessage("/jobs narrow nightly")
        #expect(reply(app, id) == JobsCommand.narrowUnreadText)
        app.sendMessage("/jobs narrow nightly network off")
        #expect(reply(app, id).contains("network off (host reachable)"), "\(reply(app, id))")
    }

    @Test("a mutating job made without a grant says so")
    func mutatingWithoutGrant() throws {
        let bare = Job(name: "bare", prompt: "p", trigger: .schedule(.interval(seconds: 3600)), profile: .mutating)
        let (app, id) = try app([bare])
        app.sendMessage("/jobs narrow bare network off")
        #expect(reply(app, id).contains("**bare** has no grant to narrow: it was made without one."))
    }

    @Test("a run in flight keeps the grant it started with; the job's next run gets the narrowed one")
    func midRun() throws {
        let job = granted()
        let (app, id) = try app([job])
        // The live run: its row in flight, and its conversation stamped with the grant it opened with.
        let runConversation = UUID()
        app.createNewConversation(id: runConversation)
        app.selectedConversationId = id
        let index = try #require(app.conversations.firstIndex { $0.id == runConversation })
        app.conversations[index].sandboxGrant = Self.grant
        try app.store.ledger.begin(run: JobRun(jobId: job.id, jobName: job.name, triggerKind: "schedule", startedAt: Date()))

        app.sendMessage("/jobs narrow nightly network off")

        #expect(app.conversations.first { $0.id == runConversation }?.sandboxGrant == Self.grant, "the live run's grant")
        #expect(try app.store.ledger.job(id: job.id)?.effectiveGrant?.network == false, "what the next run opens with")
        #expect(reply(app, id).contains("The run in progress keeps the grant it started with"))
    }

    @Test("the job's own conversation is told what changed")
    func stampedInTheJobsConversation() throws {
        let home = UUID()
        let job = granted(home: home)
        let (app, id) = try app([job])
        app.createNewConversation(id: home)
        app.selectedConversationId = id
        app.sendMessage("/jobs narrow nightly unmount /srv/cache")
        let lines = (app.conversations.first { $0.id == home }?.messages ?? []).filter { $0.role == .system }.map(\.content)
        #expect(lines.contains { $0.contains("narrowed this conversation's job **nightly**: unmounted /srv/cache") }, "\(lines)")
    }

    // MARK: A script job's approval (dev-2's review): re-recorded only for the reviewed script

    private func scriptApp() throws -> (AppState, UUID, KeychainManager, () -> Void) {
        let keychain = KeychainManager(serviceSuffix: ".narrow-\(UUID().uuidString)", inMemory: true)
        let suite = "iris-1683-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let app = AppState(store: try .inMemory(), tier2Provisioning: .provisioned, tier3Provisioning: .provisioned,
                           guardedConfig: ConfigManager(store: defaults, guardedSecrets: keychain))
        let id = UUID()
        app.createNewConversation(id: id)
        app.selectedConversationId = id
        return (app, id, keychain, {
            defaults.removePersistentDomain(forName: suite)
            IrisDefaults.removeSuiteFile(named: suite, in: IrisDefaults.preferencesDirectory)
        })
    }

    private static let spec = ScriptSpec(command: "make check", mounts: [], timeoutSeconds: 60, network: false)

    private func scriptJob() -> Job {
        Job(name: "checker", prompt: "", trigger: .schedule(.interval(seconds: 3600)), profile: .mutating,
            policy: JobPolicy(grants: Self.grant), action: .script(Self.spec))
    }

    @Test("a script job still matching its review is re-recorded for the narrowed grant, so its next run doesn't pause")
    func reviewedScriptIsReRecorded() throws {
        let (app, id, keychain, teardown) = try scriptApp(); defer { teardown() }
        let job = scriptJob()
        _ = try app.store.ledger.upsert(job)
        #expect(ScriptFingerprints.record(jobId: job.id, spec: Self.spec, profile: .mutating, grant: Self.grant, keychain: keychain))

        app.sendMessage("/jobs narrow checker network off")

        let narrowed = try #require(try app.store.ledger.job(id: job.id)?.policy.grants)
        #expect(narrowed.network == false)
        #expect(ScriptFingerprints.check(jobId: job.id, spec: Self.spec, profile: .mutating, grant: narrowed, keychain: keychain) == .matches)
        #expect(!reply(app, id).contains("doesn't re-approve it"))
    }

    @Test("a script job whose script no longer matches its review is narrowed but never re-blessed")
    func changedScriptIsNotReBlessed() throws {
        let (app, id, keychain, teardown) = try scriptApp(); defer { teardown() }
        let job = scriptJob()
        _ = try app.store.ledger.upsert(job)
        // What was reviewed was another script: the stored one has changed since.
        let reviewed = ScriptSpec(command: "make check --safe", mounts: [], timeoutSeconds: 60, network: false)
        #expect(ScriptFingerprints.record(jobId: job.id, spec: reviewed, profile: .mutating, grant: Self.grant, keychain: keychain))

        app.sendMessage("/jobs narrow checker network off")

        let narrowed = try #require(try app.store.ledger.job(id: job.id)?.policy.grants)
        #expect(narrowed.network == false, "the narrowing itself still applies")
        #expect(ScriptFingerprints.check(jobId: job.id, spec: Self.spec, profile: .mutating, grant: narrowed, keychain: keychain) == .changed,
                "still mismatched: its next run pauses as changed")
        #expect(reply(app, id).contains("doesn't re-approve it"))
    }

    @Test("a reviewed script job whose approval record can't be written says its next run will pause")
    func approvalRecordUnwritable() throws {
        let (app, id, keychain, teardown) = try scriptApp(); defer { teardown() }
        let job = scriptJob()
        _ = try app.store.ledger.upsert(job)
        #expect(ScriptFingerprints.record(jobId: job.id, spec: Self.spec, profile: .mutating, grant: Self.grant, keychain: keychain))
        keychain.blockWrites()
        app.sendMessage("/jobs narrow checker network off")
        #expect(try app.store.ledger.job(id: job.id)?.policy.grants?.network == false)
        #expect(reply(app, id).contains("approval record couldn't be updated"), "\(reply(app, id))")
    }

    @Test("a narrowing turns the job's link off and says so, like any policy change")
    func linkTurnsOff() throws {
        let job = granted()
        let (app, _) = try app([job])
        try app.store.ledger.setURLTrigger(jobId: job.id, tokenHash: String(repeating: "a", count: 64))
        app.sendMessage("/jobs narrow nightly network off")
        #expect(try app.store.ledger.job(id: job.id)?.urlTrigger == false)
        let activity = app.conversations.first { $0.id == app.activityConversationId() }?.messages.map(\.content) ?? []
        #expect(activity.contains(AppState.urlTriggerClearedLine("nightly")), "\(activity)")
    }
}
