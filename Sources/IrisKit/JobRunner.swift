import Foundation

/// A run's prompt and what the untrusted half of it cost (#187 deliverable 4, spec §2).
///
/// Two figures rather than one, because the row and the card have to tell the two apart: a watch
/// fire that delivered 100 of 1,500 changed paths is working as designed, and one that delivered
/// none because the guard blocked the block is a thing a person needs to know happened.
struct PromptBuild: Sendable, Equatable {
    let text: String
    /// Paths that actually reached the prompt — 0 when the guard withheld the block.
    let delivered: Int
    /// The guard blocked the block, so the run got the marker and no paths at all.
    let pathsWithheld: Bool
}

/// One firing of a job, start to finish (#187 §6). Replaces deliverable 1's fire handler, which
/// pushed a system event into whatever conversation the job was created in — so a five-minute
/// cadence wrote into the chat the user was reading, and a run that needed an approval parked on a
/// dialog nobody was there to answer.
///
/// A run now gets a conversation of its own: `isBackground`, so it is out of the sidebar
/// (`SidebarOrdering.visible`) and out of the selection, but a real conversation all the same, so
/// its transcript can be read back from a card afterwards. Around that turn this writes the two
/// durable records the rest of the feature reads: the `job_runs` row (begun before the turn, so a
/// crash mid-run leaves a `running` row for `closeRunningRuns` to find at the next launch) and one
/// `EventCard` delivered when it is over.
///
/// An actor because `JobScheduler` fires handlers from a task group: two jobs coming due in the
/// same tick run concurrently, and each needs its own conversation and its own row without either
/// of them serialising on the main actor for longer than the hops below.
actor JobRunner {
    /// The failure reason on the row an overlap-skip writes. Spelled once: `/jobs` reads it back.
    static let skipReason = "skipped: previous run still in progress"
    /// A turn that ended without the agent saying anything: a hook that blocked it, a cancelled
    /// engine, a conversation deleted mid-run. Not `completed` — "it worked and had nothing to
    /// report" and "it never got as far as a reply" must not look the same on a card.
    static let noReplyReason = "run produced no reply"
    /// The app quit (or `AppState` was otherwise released) with the run still open.
    static let releasedReason = "app state released"
    /// The longest the deadline watchdog waits before reading its clock again
    /// (`RunDeadlineWatchdog`).
    static let defaultWatchdogSlice: TimeInterval = 60

    /// Weak, both of them: `AppState` owns the engine, the engine owns this runner for the life of
    /// the process, and a strong reference back either way is a cycle that keeps a whole app state
    /// — conversations, store, sessions — alive forever. Each hop below re-reads them and bails
    /// (closing the ledger row) rather than keeping one. `state` is held only for the length of a
    /// single main-actor hop; `engine` is held across `processInput`, because that call IS the
    /// run and an engine deallocated halfway through its own turn is not a state worth surviving.
    private weak var state: AppState?
    private weak var engine: IrisEngine?
    private let ledger: JobLedger
    /// The ledger, except where a test needs the usage read itself to fail (`JobUsageReading`).
    private let usageSource: any JobUsageReading
    private let now: @Sendable () -> Date
    /// Whose day "weighted tokens today" is counted in — the user's, so the budget resets at their
    /// midnight. Injectable only so a test can pin the zone.
    private let calendar: Calendar
    private let config: ConfigManager
    private let protectionEnabled: Bool?
    /// How long the deadline watchdog waits between looks at its clock. Injected only so a
    /// test can drive the loop round more than once without waiting a minute to do it.
    private let watchdogSlice: TimeInterval
    /// #463 decision 16: a CLI's stop. nil everywhere but `--run-job`.
    private let stop: RunStop?
    /// The clock the run deadline is set and watched on: uptime, which pauses while the Mac sleeps,
    /// so time asleep does not count toward a run's timeout (#608). Injected only so a test can
    /// hold the deadline off until its turn has reached the point under test, then move it (#335);
    /// a real one-second deadline raced a busy suite to the model call and sometimes won.
    private let deadlineClock: UptimeClock
    /// How a run keeps the Mac awake for its own duration (§4). Injected so a test can watch the
    /// begin/end pair instead of asserting on the machine's real power state.
    private let activity: any ActivityAPI
    /// Whether a `mutating` job has the VM it is promised, asked afresh at every fire (§0.2, R12).
    /// A creation-time check only describes the day the job was made: the user can uninstall the
    /// runtime or turn sandboxing off at any point, and `SandboxPolicy.resolve` would then quietly
    /// downgrade the run's pinned `.sandboxed` to the host. Injected so a test can pin the answer.
    private let sandboxAvailable: @Sendable () -> Bool
    /// What asks a job's gate whether anything changed (§7). Injected so a test can answer for it
    /// without a network, a file or a VM; in the app it is `GateEvaluator` over the real three.
    private let gateEvaluator: @Sendable (Gate, String?) async -> GateResult
    /// A script job's fire in the VM (#330); a test passes its own.
    private let scriptRunner: @Sendable (Job, ScriptSpec) async -> GateEvaluator.VMRun
    /// A writing script job's mount survey and the free space beside it (#688); injectable.
    private let mountSurveyor: @Sendable (String) async -> MountSurvey
    private let freeSpace: @Sendable (String) -> Int64?
    /// Whether a stored script is still the one a person reviewed (#330); a test passes its own.
    /// Job id, spec, and the profile and grant the fingerprint covers: a script job's own (#688),
    /// `.readOnly` and none for a gate, whose fingerprint never took them.
    private let fingerprintCheck: @Sendable (UUID, ScriptSpec, JobProfile, JobGrant?) -> ScriptFingerprints.Check
    /// The tier-3 check a posted script line passes (#330, D): the line to post, and whether
    /// tier 3 could not run. A test passes its own.
    private let scriptLineGuard: @Sendable (String) async -> (line: String, withoutTier3: Bool)
    /// The ledger's own `lastGateSignal`, except where a test needs that one read to fail — the
    /// same reason `usageSource` exists. A gate whose previous signal cannot be read is a gate
    /// error like any other, and there is no other way to make only that read fail.
    private let lastGateSignal: @Sendable (UUID) throws -> String?
    /// Runs an approved call in place of `IrisEngine.executeApprovedCall`, when set. A test seam
    /// only, so a test can hold the call open and look at what is true while it runs.
    private let approvedCallExecutor: (@Sendable (BlockedCall, UUID) async -> String)?
    /// Ends the run's container when the run closes (§2), and closes the conversation's sandbox
    /// for good: a turn the deadline abandoned may still call `run_command`, and must not get a
    /// new container for it (#292). Injected so a test can watch which conversations were ended
    /// without touching `SandboxSessionManager.shared` (invariant 7); `sandboxSessions` instead
    /// keeps the real close and only swaps the manager.
    private let endSandboxSession: @Sendable (UUID) async -> Void
    /// Test seam: runs as a run's close is about to walk its delegates, so a test can let a
    /// delegate the drain stopped exit first (#563). Nil in production.
    private let beforeDelegateWalk: (@Sendable (UUID) async -> Void)?
    /// Makes sure the host-only network a `network: false` grant runs on exists (§0.7), answering
    /// the failure detail or nil. Injected so a test can answer without a runtime; the default
    /// asks the real `CLIContainerRuntime`. Call sites use `checkIsolatedNetwork()`, which wraps
    /// this with the self-heal below (#293) — never this directly.
    private let ensureIsolatedNetwork: @Sendable () async -> String?
    /// Starts the container system once when `ensureIsolatedNetwork`'s failure reads like the
    /// system not running (#293) — the same self-heal `SandboxSessionManager.create` does for a
    /// failed container create. Injected so a test can drive the retry without spawning
    /// `container system start`.
    private let startContainerSystem: @Sendable () async -> Bool
    /// The jobs with a run in flight right now. Every fire goes through `fire`, so one set here is
    /// the whole overlap story, whatever woke the job.
    private var inFlight: Set<UUID> = []
    /// The origin of a held (`policy.overlap == .queue`) fire, by job. In memory on purpose: see
    /// `hold(fire:for:origin:note:)`.
    private var queuedOrigins: [UUID: FireOrigin] = [:]
    /// The catch-up count a held fire was carrying when it was held, by job (R44). A `queue` job
    /// still running from before the sleep is one of the two commonest ways the first slot of a
    /// catch-up burst ends, and the held fire is where that count goes: it is the same fire, taken
    /// later, so it arrives on the row and card that fire eventually writes.
    private var queuedNotes: [UUID: String] = [:]
    /// The jobs whose held fire stands in for at least one URL fire (D6 decision 13). Kept beside
    /// the held origin rather than merged into it, so no merge rule can lose it: whatever origin
    /// the hold keeps, the re-fire records `url` and the URL limit counts it.
    private var queuedURLFires: Set<UUID> = []
    /// Which hold a job's held slot is, by job: taking a held fire moves the job to the next one.
    /// A URL fire answered `.queued` is told the generation it joined, and the held run reports
    /// the generation it was taken from, so the URL handler releases exactly the links that run
    /// stood in for and none held after it was taken.
    private var holdGenerations: [UUID: Int] = [:]
    /// What a watch has seen since the fire that was held, and what it counted seeing it —
    /// `WatchCoordinator.takeHeldPaths` in the app, injected here because the coordinator owns the
    /// runner's fire handler and a reference the other way would be a cycle (and, in a test, a
    /// real event source). Optional: the `--run-job` process and every test that is not about
    /// watches has no coordinator at all, and a held re-fire there is exactly what it was before
    /// this deliverable — its paths, and a null summary column rather than invented arithmetic.
    private var heldPathsSource: (@Sendable (UUID) async -> (paths: [String], summary: WatchSummary?))?

    /// Wires the coordinator's held paths into the re-fire (#187 deliverable 4, §3). Set once at
    /// launch, alongside the fire handler it is the other half of. The summary is optional for the
    /// same reason the column is: the coordinator answers `nil` when it never counted this fire,
    /// and a null column is the honest record of that.
    func setHeldPathsSource(
        _ source: @escaping @Sendable (UUID) async -> (paths: [String], summary: WatchSummary?)
    ) {
        heldPathsSource = source
    }

    init(state: AppState, engine: IrisEngine, ledger: JobLedger,
         endSandboxSession: (@Sendable (UUID) async -> Void)? = nil,
         sandboxSessions: SandboxSessionManager? = nil,
         ensureIsolatedNetwork: (@Sendable () async -> String?)? = nil,
         startContainerSystem: (@Sendable () async -> Bool)? = nil,
         now: @escaping @Sendable () -> Date = Date.init,
         calendar: Calendar = .current,
         config: ConfigManager = .shared,
         protectionEnabled: Bool? = nil,
         activity: any ActivityAPI = ProcessInfoActivity(),
         usageSource: (any JobUsageReading)? = nil,
         sandboxAvailable: (@Sendable () -> Bool)? = nil,
         gateEvaluator: (@Sendable (Gate, String?) async -> GateResult)? = nil,
         scriptRunner: (@Sendable (Job, ScriptSpec) async -> GateEvaluator.VMRun)? = nil,
         fingerprintCheck: (@Sendable (UUID, ScriptSpec, JobProfile, JobGrant?) -> ScriptFingerprints.Check)? = nil,
         mountSurveyor: (@Sendable (String) async -> MountSurvey)? = nil,
         freeSpace: (@Sendable (String) -> Int64?)? = nil,
         scriptLineGuard: (@Sendable (String) async -> (line: String, withoutTier3: Bool))? = nil,
         lastGateSignal: (@Sendable (UUID) throws -> String?)? = nil,
         approvedCallExecutor: (@Sendable (BlockedCall, UUID) async -> String)? = nil,
         watchdogSlice: TimeInterval = JobRunner.defaultWatchdogSlice,
         deadlineClock: UptimeClock = .live,
         stop: RunStop? = nil,
         beforeDelegateWalk: (@Sendable (UUID) async -> Void)? = nil) {
        self.beforeDelegateWalk = beforeDelegateWalk
        self.state = state
        self.engine = engine
        self.ledger = ledger
        self.usageSource = usageSource ?? ledger
        self.now = now
        self.calendar = calendar
        self.config = config
        self.protectionEnabled = protectionEnabled
        self.activity = activity
        let resolvedSandboxAvailable = sandboxAvailable ?? { SandboxPolicy.mutatingJobCanRun(config: config) }
        self.sandboxAvailable = resolvedSandboxAvailable
        self.gateEvaluator = gateEvaluator ?? Self.liveGateEvaluator(
            sandboxAvailable: resolvedSandboxAvailable, image: { config.sandboxImage })
        self.scriptRunner = scriptRunner ?? { job, spec in
            let runtime: (any ContainerRuntime)? = resolvedSandboxAvailable() ? CLIContainerRuntime() : nil
            // #688: a writing script job runs on its grant; a read-only one on its own mounts.
            if let grant = job.effectiveGrant {
                return await GateEvaluator.runWritingScriptJob(spec, grant: grant, runtime: runtime, image: config.sandboxImage)
            }
            return await GateEvaluator.runScriptJob(spec, runtime: runtime, image: config.sandboxImage)
        }
        self.mountSurveyor = mountSurveyor ?? { path in
            // Blocking file I/O, off the cooperative pool; capped by its own entry and time bounds.
            await OffPool.run(cancelled: MountSurvey(entries: 0, bytes: 0, repositories: [], capped: true)) { _ in
                WritingScripts.survey(path)
            }
        }
        self.freeSpace = freeSpace ?? { WritingScripts.freeBytes($0) }
        self.fingerprintCheck = fingerprintCheck ?? { id, spec, profile, grant in
            // A config with no guarded Keychain is #678's legacy mode, which only a test's own
            // `ConfigManager(store:)` is: it keeps nothing in the item, fingerprints included.
            // Production's `ConfigManager.shared` always has one, so it always checks.
            guard let keychain = config.guardedKeychain else { return .matches }
            return ScriptFingerprints.check(jobId: id, spec: spec, profile: profile, grant: grant, keychain: keychain)
        }
        self.scriptLineGuard = scriptLineGuard ?? { line in await ScriptJobs.guardLine(line) }
        self.lastGateSignal = lastGateSignal ?? { [ledger] in try ledger.lastGateSignal(jobId: $0) }
        self.approvedCallExecutor = approvedCallExecutor
        self.endSandboxSession = endSandboxSession ?? { await (sandboxSessions ?? .shared).closeSession($0) }
        self.ensureIsolatedNetwork = ensureIsolatedNetwork ?? {   // Task 4a: the real network check
            do { try await CLIContainerRuntime().ensureIsolatedNetwork(named: NetworkMode.isolatedNetworkName); return nil }
            catch ContainerRuntimeError.networkFailed(let detail) { return detail }
            catch { return "\(error)" }
        }
        self.startContainerSystem = startContainerSystem ?? {
            await SandboxingManager.shared.startContainerSystem().success
        }
        self.watchdogSlice = watchdogSlice
        self.deadlineClock = deadlineClock
        self.stop = stop
    }

    // MARK: Admission (#187 §4)

    /// What a fire is allowed to do. One value per branch of §4's "before a run" order, carrying
    /// the figures the row, the pause reason and the card have to name — a card that says a budget
    /// was reached without saying which number reached it tells nobody anything (§9).
    enum Admission: Equatable, Sendable {
        case run
        case dropPaused
        case dropDisabled
        case skipInFlight
        case queued
        case pauseBreaker(count: Int)
        case pauseBudget(scope: String, used: Int, limit: Int)
        /// The ledger could not say what this job has spent, so admission could not be decided.
        /// Not a pause: see `unavailableReason`.
        case dropUnavailable(reason: String)
        /// The job's gate looked and nothing had moved (§4 step 5). A row, no card, no turn.
        case gateUnchanged
        /// The gate could not answer. `paused` is the third such answer in a row, which stops the
        /// job.
        case gateError(detail: String, paused: Bool)
    }

    /// Why a fire was not started, as a person reads it — `nil` for `.run`. `/jobs run` and a URL
    /// fire (`RunJobURL.admissionLine`) print it: a hand-started fire that admission refused must
    /// say so, or the command looks like it worked.
    static func refusalText(_ admission: Admission) -> String? {
        switch admission {
        case .run: return nil
        case .dropPaused: return "it is paused"
        case .dropDisabled: return "it is disabled"
        case .skipInFlight: return "a run is already in progress"
        case .queued: return "a run is already in progress, so this fire is queued behind it"
        case .pauseBreaker(let count): return breakerReason(count: count)
        case .pauseBudget(let scope, let used, let limit):
            return budgetReason(scope: scope, used: used, limit: limit)
        case .dropUnavailable(let reason): return reason
        case .gateUnchanged: return "its gate found nothing changed"
        case .gateError(let detail, let paused):
            return paused
                ? "\(gateErrorReason(detail)) — \(consecutiveGateErrorsToPause) in a row, so the job is now paused"
                : gateErrorReason(detail)
        }
    }

    /// The whole admission decision, as a pure function of the job and four numbers, so the order
    /// can be tested without a ledger, an engine or a clock.
    ///
    /// The order is load-bearing (§4). A paused job is dropped before anything else, because a
    /// pause is already the answer and re-reporting it as an overlap or a budget would write a row
    /// per tick for a job that is not running. An overlap comes next: a run that never started is
    /// not a run, so it must not be counted against the breaker or a budget. The breaker then
    /// outranks the budgets: a job thrashing its way through its allowance should say it is
    /// thrashing, which is the thing a person can act on.
    ///
    /// A zero limit means "no limit": a job that can never run again is a worse reading of
    /// `maxRunsPerHour: 0` than an unbounded one. Nothing configured produces one — `ConfigManager`
    /// reads 0 back as the default — but a hand-written policy can. A *negative* one never reaches
    /// here at all: `JobLimits.resolve` reads it as the typo it is and takes the default.
    ///
    /// `countsTokens` is false for a run that spends none — a built-in (5b §0.8) — which skips both
    /// budgets: a spent daily budget would otherwise refuse a zero-token run on exactly the day the
    /// digest matters. The pause and overlap checks still apply to it. The breaker is asked too but
    /// cannot trip for one: `runsStarted` counts only rows with a transcript, and a built-in's row
    /// never has one, so its `runsLastHour` is always zero.
    static func admit(job: Job, inFlight: Bool, runsLastHour: Int,
                      tokensTodayJob: Int, tokensTodayAll: Int, countsTokens: Bool,
                      limits: JobLimits) -> Admission {
        if job.pausedReason != nil { return .dropPaused }
        // Same shape as a pause and for the same reason: `enabled == false` is already the answer,
        // and the scheduler's query never selects one — but a watch fire and `/jobs run` do not
        // come through that query, so the decision has to live here too.
        if !job.enabled { return .dropDisabled }
        if inFlight { return job.policy.overlap == .queue ? .queued : .skipInFlight }
        if limits.maxRunsPerHour > 0, runsLastHour >= limits.maxRunsPerHour {
            return .pauseBreaker(count: runsLastHour)
        }
        guard countsTokens else { return .run }
        if limits.dailyTokens > 0, tokensTodayJob >= limits.dailyTokens {
            return .pauseBudget(scope: "job", used: tokensTodayJob, limit: limits.dailyTokens)
        }
        if limits.globalDailyTokens > 0, tokensTodayAll >= limits.globalDailyTokens {
            return .pauseBudget(scope: "global", used: tokensTodayAll, limit: limits.globalDailyTokens)
        }
        return .run
    }

    /// The pause reason a breaker trip writes — on the job, on its row, and on its card.
    static func breakerReason(count: Int) -> String {
        "\(breakerReasonPrefix)\(count) runs in the last hour"
    }

    /// What every breaker reason starts with, for the readers that classify a pause (D6).
    static let breakerReasonPrefix = "breaker: "

    /// The pause reason an exhausted daily budget writes. It names the figure that tripped it
    /// (§9): "reached its budget" without the number leaves a person with nothing to decide on.
    static func budgetReason(scope: String, used: Int, limit: Int) -> String {
        "daily weighted-token budget reached (\(scope)): \(used) / \(limit)"
    }

    /// The prefix the reason above wrote before 5c. Never written now; still matched, because
    /// rows and paused jobs written then keep it.
    static let legacyBudgetReasonPrefix = "daily token budget reached"

    /// What an unreadable ledger writes on the row it skips a fire with. Not a pause: the read
    /// that failed is a transient database error, and pausing the job would turn one bad query
    /// into a stop that only a person typing `/jobs resume` can undo. Fail closed for this fire
    /// only — the next one asks again.
    static func unavailableReason(_ error: any Error) -> String { "admission unavailable: \(error)" }

    /// Whether this run's input was the filesystem's, which is what decides the retry (R7). Three
    /// fires answer yes: a watch fire, the held re-fire standing in for one, and any fire of a
    /// watch job at all — a hand-started one never had paths to begin with, so retrying it minutes
    /// later would re-run the prompt without them, a different run wearing the same name. The next
    /// save is the retry a watch actually has.
    /// Heads the answers a run is handed (#920 slice 1b), so the model reads them as Brian's replies to the
    /// job's earlier items and the job's own prompt, after the rule, as this run's task.
    static let jobInboxAnswersPreamble = "Brian answered inbox items this job raised on an earlier run. His answers are below; act on them where they bear on this run. The job's own prompt follows the rule."

    static func isPathDriven(origin: FireOrigin, job: Job) -> Bool {
        origin.isWatcher || job.trigger.kind == Trigger.fsEventKind
    }

    /// The held fire's origin with more watch paths folded into it (§3): a union, sorted and
    /// deduplicated, **never** a replacement. Two things are held at once while a watch job runs —
    /// the fire the runner kept and whatever the coordinator has accepted since — and each of them
    /// is a save the run is supposed to see. Taking the later lot alone would silently drop the
    /// earlier one, which is how a watch ends up running on half a burst.
    ///
    /// A hold whose root is not a watcher comes back untouched: a scheduled or hand-started fire
    /// has no burst behind it, and stapling a watch's paths to it would tell that run the
    /// filesystem woke it when a person did.
    static func mergedWatcherOrigin(_ held: FireOrigin, taking extra: [String]) -> FireOrigin {
        guard held.isWatcher else { return held }
        // Nothing to fold in: the hold comes back untouched rather than rebuilt. `isWatcher` and
        // `paths` both read `root`, so a `.queued`-rooted hold that *does* get paths folded in
        // comes back unwrapped — which changes nothing, because both callers re-wrap the result in
        // `.queued` and neither `triggerKind` nor `root` counts the layers.
        guard !extra.isEmpty else { return held }
        return .watcher(paths: Set(held.paths).union(extra).sorted())
    }

    /// The single admission point for every fire, scheduled or watcher-driven (§4). Decides, acts
    /// on the decision (a row, a pause, a card), runs the turn when it is allowed, and afterwards
    /// takes the one trigger the `queue` policy held back.
    ///
    /// `JobScheduler` no longer keeps its own `firing` set: a watch fire never went through it, so
    /// two bursts a second apart used to start two runs of the same job (D2-R9). Overlap is a
    /// property of the job, so it lives where every fire passes.
    ///
    /// Every decision is made on the row read back here, not on the `Job` the caller was handed.
    /// A watcher fire carries the copy the coordinator's subscriber was built from at the last
    /// `sync`, which can be minutes or days old: deciding on it would re-admit a job that has
    /// since been paused — writing a pause row and a card per filesystem event — and would run a
    /// prompt the user has edited since. A job deleted out from under a fire drops silently: there
    /// is nothing left to run, record or report on.
    ///
    /// The ledger reads are synchronous, so nothing suspends between reading `inFlight` and
    /// inserting into it: two fires arriving at once cannot both be admitted.
    /// Returns what admission decided about the fire the *caller* asked for — a held `queue` fire
    /// that follows it does not change that answer — so `/jobs run` can say what happened instead
    /// of claiming a run that never started. `nil` means there was no job left to fire: the row was
    /// deleted out from under the trigger, or could not be read.
    ///
    /// `note` is what the scheduler's catch-up arithmetic wants said on this fire's card — "27
    /// earlier occurrences skipped" (§5) — and belongs to the caller's fire alone: a held `queue`
    /// fire taken afterwards stands in for a different one and carries nothing of this one's. It
    /// follows every outcome that ends the fire to whatever that outcome writes (R44): the pause
    /// card, the gate row, the skip row, the stillborn row — and when the outcome is "held", the
    /// note is held with it and arrives when that fire is finally taken.
    ///
    /// `watch` is the arithmetic of the burst that woke this fire (#187 deliverable 4, §6), which
    /// only `WatchCoordinator` can count. It is stamped on the row this fire begins, with
    /// `delivered` and `pathsWithheld` filled in from the prompt build — and, like `note`, it
    /// belongs to the caller's fire alone: a held fire taken afterwards is a different burst.
    ///
    /// `onDecided` hears the caller's own answer as soon as it is final, with any row it writes
    /// already written (a run's row begun), rather than when this returns: a run that keeps a
    /// `queue` job's held slot refilled keeps this loop going for as long as that lasts, and the
    /// URL limit must not count a link as outstanding for all of it (D6 decision 13).
    @discardableResult
    func fire(job: Job, origin: FireOrigin, note: String? = nil, watch: WatchSummary? = nil,
              onDecided: (@Sendable (FireDecision) async -> Void)? = nil) async -> Admission? {
        let state = self.state
        let report = PassReport(jobId: job.id, onDecided: onDecided, onHeldURLDecided: { jobId, generation in
            await MainActor.run { state?.heldURLFireDecided(jobId: jobId, generation: generation) }
        })
        let decided = await fireLoop(job: job, origin: origin, note: note, watch: watch, report: report)
        // Whatever pass the loop ended on, its answer is final now.
        await reportPass(report, decided)
        return decided
    }

    /// Hands a pass's final answer to whoever is waiting for it, once.
    private func reportPass(_ report: PassReport, _ admission: Admission?) async {
        if let call = report.take(admission) { await call() }
    }

    private func fireLoop(job: Job, origin: FireOrigin, note: String?, watch: WatchSummary?,
                          report: PassReport) async -> Admission? {
        var origin = origin
        var note = note
        var watch = watch
        var decided: Admission?
        // The hold generation the current pass was taken from; nil for the caller's own pass.
        var takenGeneration: Int?
        // A loop, not recursion: the `queue` policy can hand this straight back a trigger, and a
        // busy job would otherwise grow one stack frame per held fire.
        while true {
            report.begin(origin: origin, isCaller: decided == nil, generation: takenGeneration)
            let current: Job
            do {
                guard let stored = try ledger.job(id: job.id) else { return decided }
                current = stored
            } catch {
                print("[JobRunner] not firing \(job.name): could not read the job: \(error)")
                return decided
            }

            // `admit`'s first two branches, taken before the two usage queries: a paused or
            // disabled job is the commonest fire there is (a watch on one sees every save), and it
            // must cost nothing and leave nothing behind.
            if current.pausedReason != nil { return decided ?? .dropPaused }
            if !current.enabled { return decided ?? .dropDisabled }

            let at = now()
            let limits = JobLimits.resolve(job: current, config: config)
            let usage: JobUsage
            let tokensAll: Int
            do {
                usage = try usageSource.usage(jobId: current.id, now: at, calendar: calendar)
                tokensAll = try usageSource.weightedTokensToday(jobId: nil, calendar: calendar, now: at)
            } catch {
                // Swallowed, this read used to answer zero — which opens the breaker and both
                // budgets on a job that may be far past either, silently. Skip the fire instead,
                // say so on a row, and leave the job running: see `unavailableReason`.
                let reason = Self.unavailableReason(error)
                print("[JobRunner] not firing \(current.name): \(reason)")
                do {
                    try Self.recordStillborn(job: current, ledger: ledger, reason: reason,
                                             triggerKind: origin.triggerKind, now: at, note: note)
                    await reportRowWritten()
                } catch {
                    print("[JobRunner] could not record the skipped fire for \(current.name): \(error)")
                }
                return decided ?? .dropUnavailable(reason: reason)
            }

            let admission = Self.admit(job: current, inFlight: inFlight.contains(current.id),
                                       runsLastHour: usage.runsLastHour,
                                       tokensTodayJob: usage.weightedTokensToday,
                                       tokensTodayAll: tokensAll,
                                       countsTokens: current.action == .prompt, limits: limits)
            // Whether this pass is the fire the caller asked about — the first one round the loop.
            // A held `queue` fire that follows must not overwrite the answer given for it.
            let isCallersFire = decided == nil
            if isCallersFire { decided = admission }
            switch admission {
            // The two gate answers are not `admit`'s to reach — it is a pure function of four
            // numbers, and a gate is I/O — so they cannot arrive here. Listed rather than
            // defaulted, so adding a branch to `Admission` still has to come past this switch.
            case .dropPaused, .dropDisabled, .dropUnavailable, .gateUnchanged, .gateError:
                // The only two of these `admit` can reach are the pause and the disable, and both
                // are already handled above — so a catch-up note cannot be lost here. Nor would
                // there be anywhere to put one: these are the branches that must cost nothing and
                // leave nothing behind (a watch on a paused job sees every save), and the
                // scheduler does not plan a burst for a row it can see is paused or disabled, so
                // reaching one of them with a note in hand means the job stopped between the plan
                // and the fire — and what the user needs then is the pause reason, which they have.
                return decided
            case .skipInFlight:
                guard !origin.isWatcher else { return decided }
                do {
                    try Self.recordSkip(job: current, ledger: ledger,
                                        triggerKind: origin.triggerKind, now: at, note: note)
                    await reportRowWritten()
                } catch {
                    print("[JobRunner] could not record the skipped run for \(current.name): \(error)")
                }
                return decided
            case .queued:
                hold(fire: at, for: current, origin: origin, note: note)
                // Held again: the URL fires it stood in for are in the new hold, still waiting.
                report.reheld(generation: holdGenerations[current.id, default: 0])
                return decided
            case .pauseBreaker(let count):
                await pause(job: current, origin: origin,
                            reason: Self.breakerReason(count: count), at: at, note: note)
                return decided
            case .pauseBudget(let scope, let used, let limit):
                await pause(job: current, origin: origin,
                            reason: Self.budgetReason(scope: scope, used: used, limit: limit),
                            at: at, note: note)
                return decided
            case .run:
                break
            }

            inFlight.insert(current.id)
            await reportRunning(current, +1)
            // §4 step 5, and the last thing asked before a turn starts: a gated job runs only when
            // its gate says something moved. Asked with the job already marked in flight, because
            // a gate does I/O — a HEAD request, a container — and a fire that arrives while it is
            // thinking is the overlap it is, not a second admitted run.
            let gate: GateContext?
            switch await gateDecision(for: current, origin: origin, at: at, note: note) {
            case .proceed(let context):
                gate = context
            case .refuse(let refusal):
                inFlight.remove(current.id)
                await reportRunning(current, -1)
                if isCallersFire { decided = refusal }
                await reportPass(report, refusal)
                // Recorded by the branch above, on the row it wrote; a held fire taken next is a
                // different fire and must not claim the count again. The burst summary goes with
                // it, for the same reason.
                note = nil
                watch = nil
                // A fire held while the gate was being evaluated is still owed an answer, and the
                // gate is asked again for it: one held fire at a time, so this terminates.
                guard let held = takeQueuedFire(job: current) else { return decided }
                takenGeneration = held.generation
                let merged = await mergedHeldOrigin(held.origin, jobId: current.id)
                origin = FireOrigin.held(merged.origin, byURL: held.byURL)
                watch = merged.watch
                note = held.note
                continue
            }
            await run(job: current, origin: origin, limits: limits, gate: gate, note: note,
                      watch: watch, afterBegin: { await self.reportPass(report, .run) })
            // A run whose row could not be begun ends here too: its answer is final either way.
            await reportPass(report, .run)
            note = nil
            // The summary describes the burst the *caller* handed over, and it is now on that
            // run's row. A held fire taken next is a different burst, whose arithmetic only the
            // coordinator knows; claiming this one's counts for it would report the same changes
            // twice.
            watch = nil
            inFlight.remove(current.id)
            await reportRunning(current, -1)

            guard let held = takeQueuedFire(job: current) else { return decided }
            takenGeneration = held.generation
            // The held fire's own origin, wrapped rather than replaced: what woke the job is what
            // the retry ladder decides on, and re-entering as a bare "queued" erased it (R7). Its
            // own catch-up count comes back with it, for the same reason: this pass *is* that fire.
            let merged = await mergedHeldOrigin(held.origin, jobId: current.id)
            origin = FireOrigin.held(merged.origin, byURL: held.byURL)
            // The burst this fire stands in for, counted by the coordinator and reported by no
            // row until this one: a `.queued` admission writes nothing (R-D4-9).
            watch = merged.watch
            note = held.note
        }
    }

    // MARK: The gate (#187 §7)

    /// What a gate that said "changed" hands the run it let through: the signal to stamp on the
    /// row, and (a script gate only) the output to put in the prompt as untrusted context.
    struct GateContext: Equatable, Sendable {
        let signal: String
        let payload: String?
    }

    /// The gate's answer, as a fire needs it. `.refuse` has already written whatever the ledger
    /// and the user are owed — a row for "nothing changed", a row for an error, and on the third
    /// consecutive error the pause and its card.
    private enum GateDecision {
        case proceed(GateContext?)
        case refuse(Admission)
    }

    /// The outcome recorded on the row a gate's "nothing changed" leaves (§0.4 step 5).
    static let gateUnchangedOutcome = "gate: no change"
    /// The pause a gate nobody can evaluate earns, spelled exactly as the spec does.
    static let gateFailingReason = "gate failing"
    /// How a gate error reads on the row it writes. The prefix is load bearing: it is how the
    /// streak below recognises its own rows, and the pause row deliberately does not carry it, so
    /// a resumed job starts counting from zero again rather than being paused by its own history.
    static let gateErrorPrefix = "gate error"
    static func gateErrorReason(_ detail: String) -> String {
        "\(gateErrorPrefix): \(firstLine(of: detail) ?? "the gate could not be evaluated")"
    }
    /// Three, per spec §7.
    static let consecutiveGateErrorsToPause = 3

    /// What a gate whose last signal could not be read says. The one gate error that is Iris's own
    /// fault rather than the world's, and the reason it is worded as the gate's failure anyway is
    /// that the consequence is identical: nothing can be decided, and after three of them a person
    /// has to look.
    static func gateUnreadableDetail(_ error: any Error) -> String {
        "the last gate signal could not be read: \(error)"
    }

    /// The real evaluator, over the real three gates. The runtime is handed over only when the
    /// sandbox is resolvable *at this evaluation* (R28) — installed and switched on — so a script
    /// gate on a machine that has lost either is a gate error rather than a command on the host.
    /// Asked afresh every time for the same reason the fire asks about the profile: a check made
    /// when the job was created only describes the day it was made.
    static func liveGateEvaluator(sandboxAvailable: @escaping @Sendable () -> Bool,
                                  image: @escaping @Sendable () -> String)
        -> @Sendable (Gate, String?) async -> GateResult {
        { gate, previous in
            let runtime: (any ContainerRuntime)? = sandboxAvailable() ? CLIContainerRuntime() : nil
            return await GateEvaluator.evaluate(gate, previous: previous, runtime: runtime,
                                                image: image())
        }
    }

    /// Whether this fire is one the gate gets a say in (R29). A **cadence** fire that is not a
    /// retry — including one the `queue` policy held.
    ///
    /// The three that skip it have already had the question answered for them. A retry re-runs work
    /// the gate authorised a minute ago, and asking again would get "nothing has changed since the
    /// run that failed" — the work would be dropped, the row would read `completed`, and the ladder
    /// would sit at attempt 1 for ever, which is the retry silently disabled for exactly the jobs
    /// that were gated to avoid wasted turns. And `/jobs run` is a person saying "run it now",
    /// which a gate does not get a vote on; `--dry-run` is where someone asks what the gate thinks.
    /// A URL fire (`.url`, D6 decision 12) is the same person, through a link they made.
    ///
    /// A held `queue` re-fire is not one of them: it is a cadence fire whose gate was never asked,
    /// held before the question could be put — or held *because* the gate had just said nothing
    /// had changed. Running it unasked spends the full model turn the gate exists to avoid. So the
    /// root of the origin decides, not its wrapper.
    ///
    /// Pure, so the table of origins can be read and tested without a fire.
    static func gateApplies(origin: FireOrigin, job: Job) -> Bool {
        guard case .cadence = origin.root else { return false }
        return job.retryAttempt == 0
    }

    /// Asks this job's gate, if it has one and this fire is one it decides, and records what it
    /// said.
    private func gateDecision(for job: Job, origin: FireOrigin, at: Date,
                              note: String? = nil) async -> GateDecision {
        guard let gate = job.trigger.gate, Self.gateApplies(origin: origin, job: job) else {
            return .proceed(nil)
        }
        let previous: String?
        do {
            previous = try lastGateSignal(job.id)
        } catch {
            // A gate error, not a quiet drop. Without the last signal the gate cannot be decided,
            // so nothing runs either way — but a ledger that stays unreadable is not a passing
            // flake, and anything quieter than this leaves the job writing a row every tick for
            // ever: never running, never pausing, never carded. Carrying `gateErrorPrefix` is what
            // makes it count towards the three-error pause like any other gate that cannot answer.
            let detail = Self.gateUnreadableDetail(error)
            print("[JobRunner] not firing \(job.name): \(detail)")
            return .refuse(await noteGateError(detail, job: job, origin: origin, at: at, note: note))
        }

        // #330: a gate script runs only as it was reviewed. Changed or never reviewed pauses the job
        // once, with a card; an unreadable Keychain is a gate error, which fails closed.
        if let spec = gate.scriptSpec {
            let check = fingerprintCheck(job.id, spec, .readOnly, nil)
            switch check {
            case .matches: break
            case .changed, .missing:
                let reason = ScriptJobs.pauseReason(for: check)
                await pause(job: job, origin: origin, reason: reason, at: at, note: note)
                return .refuse(.gateError(detail: reason, paused: true))
            case .unreadable:
                return .refuse(await noteGateError(ScriptJobs.keychainUnreadable, job: job, origin: origin, at: at, note: note))
            }
        }

        switch await gateEvaluator(gate, previous) {
        case .changed(let signal, let payload):
            return .proceed(GateContext(signal: signal, payload: payload))
        case .unchanged(let signal):
            await recordGateSkip(job: job, origin: origin, signal: signal, at: at, note: note)
            return .refuse(.gateUnchanged)
        case .error(let detail):
            return .refuse(await noteGateError(detail, job: job, origin: origin, at: at, note: note))
        }
    }

    /// The row a gate's "nothing changed" leaves: a run that correctly did not happen. `completed`
    /// rather than `interrupted` — the job did exactly what it was asked to — carrying the signal
    /// it saw, with no transcript (so the breaker counts it as the non-event it is) and no card:
    /// cards are for things that happened, and a quiet job checked every five minutes would
    /// otherwise bury Iris, the pinned conversation (§11 ruling 4).
    private func recordGateSkip(job: Job, origin: FireOrigin, signal: String, at: Date,
                                note: String? = nil) async {
        await recordGateRow(job: job, origin: origin, at: at, status: .completed,
                            outcome: Self.gateUnchangedOutcome, reason: nil, signal: signal,
                            note: note)
    }

    /// Every row the gate path writes goes through here, and every one of them then goes through
    /// `apply` (R29). The rows are stillborn — begun and finished at the same instant, with no
    /// transcript, so `runsStarted` and the breaker read them as the non-events they are — but a
    /// gated job's ladder bookkeeping has to be identical to an ungated one's, and the way to
    /// guarantee that is for no gate-path row to be written anywhere else. Today `apply` is a
    /// no-op on all of them (the gate is only consulted at attempt 0, and neither `completed` nor
    /// `interrupted` starts a ladder); it is here so that stays true when `gateApplies` changes.
    ///
    /// The pause on the third error is the exception, and deliberately so: it goes through
    /// `pause`, which is the one writer of a pause row, the same as the breaker's and the budget's.
    ///
    /// `note` is the scheduler's catch-up count (§5). A gate row carries no card, so a replay
    /// burst whose first occurrence the gate refused has nowhere else to say that 27 occurrences
    /// were dropped — it rides on whichever line this row already has, rather than being lost.
    private func recordGateRow(job: Job, origin: FireOrigin, at: Date, status: JobRun.Status,
                               outcome: String?, reason: String?, signal: String?,
                               note: String? = nil) async {
        var outcome = outcome
        var reason = reason
        if note != nil {
            if reason != nil { reason = Self.withNote(reason, note) }
            else { outcome = Self.withNote(outcome, note) }
        }
        do {
            let run = JobRun(jobId: job.id, jobName: job.name, triggerKind: origin.triggerKind,
                             startedAt: at, status: status)
            try ledger.begin(run: run)
            if let signal { try ledger.setGateSignal(runId: run.id, signal) }
            try ledger.finish(runId: run.id, status: status, outcome: outcome,
                              failureReason: reason, blockedTool: nil, tokens: TokenUsage(),
                              finishedAt: at)
            // After `finish`: a reload between the two would read the row half-written.
            await reportRowWritten()
        } catch {
            print("[JobRunner] could not record the gate's answer for \(job.name): \(error)")
        }
        await apply(Self.retryDecision(status: status, attempt: job.retryAttempt,
                                       retryEnabled: job.policy.retry,
                                       watcherFire: Self.isPathDriven(origin: origin, job: job),
                                       now: at),
                    job: job, status: status)
    }

    /// The prefix of what an unregistered built-in name writes on its failed row and its pause:
    /// `"unknown built-in: <name>"`.
    static let unknownBuiltinReason = "unknown built-in"

    static func unknownBuiltinReason(_ name: String) -> String { "\(unknownBuiltinReason): \(name)" }

    /// A built-in fire (5b §0.8): a row with no transcript, the built-in awaited in place of a
    /// turn, and a card only if it asks for one. Modelled on `recordGateRow` — begin, finish, then
    /// the retry ladder — so a built-in sits on the same ladder as every other job. Tokens are
    /// zero by construction, which is why admission did not ask about the budgets.
    private func runBuiltin(_ name: String, job: Job, origin: FireOrigin, note: String?,
                            afterBegin: (() async -> Void)? = nil) async {
        let startedAt = now()
        let run = JobRun(jobId: job.id, jobName: job.name, triggerKind: origin.triggerKind,
                         startedAt: startedAt)
        do {
            try ledger.begin(run: run)
        } catch {
            print("[JobRunner] not running \(job.name): could not record the run: \(error)")
            return
        }
        await afterBegin?()
        await reportRowWritten()
        do { try ledger.setLastRun(jobId: job.id, at: startedAt) }
        catch { print("[JobRunner] could not stamp the last run of \(job.name): \(error)") }

        let status: JobRun.Status
        let outcome: String?
        let failureReason: String?
        let card: Bool
        let builtin = BuiltinJobs.named(name)
        if let builtin {
            let result = await builtin.run(ledger: ledger, now: startedAt, calendar: calendar, config: config)
            switch result.status {
            case .completed:
                (status, outcome, failureReason, card) = (.completed, result.outcome, nil, result.card)
            case .failed(let reason):
                (status, outcome, failureReason, card) = (.failed, result.outcome, reason, result.card)
            }
        } else {
            // Always carded: a scheduled job that silently does nothing is the failure the ledger
            // and the cards exist to surface.
            (status, outcome, failureReason, card) = (.failed, nil, Self.unknownBuiltinReason(name), true)
        }
        let finishedAt = now()
        do {
            try ledger.finish(runId: run.id, status: status, outcome: outcome,
                              failureReason: failureReason, blockedTool: nil, tokens: TokenUsage(),
                              finishedAt: finishedAt)
        } catch {
            print("[JobRunner] could not close the run for \(job.name): \(error)")
        }
        // A failed built-in with `card: false` reaches no `deliverEvent`, which is the refresh
        // every other run gets (D6 decision 16).
        await refreshAttention()
        // An unknown name pauses on the first failure: retrying cannot register it, so the
        // ladder would only post three more identical cards before pausing anyway.
        let retry: RetryDecision = builtin == nil
            ? .pause(reason: Self.unknownBuiltinReason(name))
            : Self.retryDecision(status: status, attempt: job.retryAttempt,
                                 retryEnabled: job.policy.retry,
                                 watcherFire: Self.isPathDriven(origin: origin, job: job),
                                 now: finishedAt)
        await apply(retry, job: job, status: status)
        guard card else { return }
        await deliver(EventCard(kind: "job_run", runId: run.id, jobId: job.id, jobName: job.name,
                                status: status,
                                // The unknown-name pause reason already says what failed.
                                outcome: Self.cardOutcome(builtin == nil ? "paused" : outcome,
                                                          retry: retry, now: finishedAt),
                                startedAt: startedAt, finishedAt: finishedAt,
                                catchUpNote: note, builtin: true), for: job)
    }

    /// A script's VM result as a run's status, outcome and failure reason, plus its output.
    static func scriptResult(_ run: GateEvaluator.VMRun)
        -> (status: JobRun.Status, outcome: String, failureReason: String?, stdout: String?, stderr: String?) {
        switch run {
        case .ran(let out, let err, let exitCode):
            let outcome = ScriptJobs.outcome(stdout: out, exitCode: exitCode)
            return exitCode == 0 ? (.completed, outcome, nil, out, err) : (.failed, outcome, "exit \(exitCode)", out, err)
        case .timedOut(let seconds):
            return (.failed, "script timed out after \(seconds) s", "script timed out after \(seconds) s", nil, nil)
        case .failed(let detail):
            // No runtime at fire time is the VM-only rule (F): interrupted, never the host.
            return (detail.hasPrefix("no container runtime") ? .interrupted : .failed, detail, detail, nil, nil)
        case .outputTooLong:
            // #699: past the in-VM cap, so the script wrote round it; its output isn't kept.
            let why = "the script printed more than \(GateEvaluator.outputLimitBytes / 1_024) KB on standard output"
            return (.failed, why, why, nil, nil)
        }
    }

    /// A script job's fire (#330), shaped like `runBuiltin`: a row with no transcript and zero
    /// tokens, the script in the VM in place of a turn, the retry ladder, and a card only on the
    /// first run, a failure, or a change in status or outcome. The fingerprint is checked first: a
    /// script that isn't the reviewed one never runs (changed or missing pauses with one card; an
    /// unreadable Keychain refuses, fails closed, and is said once by the change rule).
    private func runScript(_ spec: ScriptSpec, job: Job, origin: FireOrigin, note: String?,
                           afterBegin: (() async -> Void)? = nil) async {
        let check = fingerprintCheck(job.id, spec, job.profile, job.effectiveGrant)
        switch check {
        case .matches: break
        case .changed, .missing:
            await pause(job: job, origin: origin, reason: ScriptJobs.pauseReason(for: check), at: now(), note: note)
            return
        case .unreadable:
            break   // recorded below as a refused run
        }
        let previous = (try? ledger.runs(jobId: job.id, limit: 1))?.first
        let startedAt = now()
        let run = JobRun(jobId: job.id, jobName: job.name, triggerKind: origin.triggerKind, startedAt: startedAt)
        do { try ledger.begin(run: run) } catch {
            print("[JobRunner] not running \(job.name): could not record the run: \(error)")
            return
        }
        await afterBegin?()
        await reportRowWritten()
        do { try ledger.setLastRun(jobId: job.id, at: startedAt) }
        catch { print("[JobRunner] could not stamp the last run of \(job.name): \(error)") }

        var status: JobRun.Status
        var outcome: String
        var failureReason: String?
        var stdout: String?, stderr: String?
        // #688: a writing script job's mounts, surveyed before and after; what pauses the job.
        var figures: [MountFigures] = []
        var pauseWhy: String?
        if check == .unreadable {
            (status, outcome, failureReason) = (.interrupted, ScriptJobs.keychainUnreadable, ScriptJobs.keychainUnreadable)
        } else if let grant = job.effectiveGrant {
            let sources = SandboxSessionManager.readWriteMounts(workspace: grant.workspaceMount, extra: grant.extraMountEntries()).map(\.source)
            var before: [(source: String, survey: MountSurvey)] = []
            for source in sources { before.append((source, await mountSurveyor(source))) }
            if let refused = WritingScripts.refusal(before) {
                // A repository in a read-write mount, or one too large to check: not run (planner).
                (status, outcome, failureReason) = (.failed, refused, refused)
            } else if let low = WritingScripts.floorRefusal(sources, freeBytes: freeSpace) {
                (status, outcome, failureReason) = (.interrupted, low, low)
            } else {
                (status, outcome, failureReason, stdout, stderr) = Self.scriptResult(await scriptRunner(job, spec))
                for (source, survey) in before {
                    figures.append(MountFigures(source: source, before: survey, after: await mountSurveyor(source)))
                }
                pauseWhy = WritingScripts.pauseReason(figures)
                // A repository the run made, or a mount it left uncheckable, fails the run as well
                // as pausing the job (planner, #739 review).
                if let why = pauseWhy, WritingScripts.failsRun(figures) {
                    (status, outcome, failureReason) = (.failed, why, why)
                }
            }
        } else {
            (status, outcome, failureReason, stdout, stderr) = Self.scriptResult(await scriptRunner(job, spec))
        }
        // Compared on the raw line (dev-3): one the guard always withholds still posts a change.
        let posts = ScriptJobs.posts(status: status, outcome: outcome, previous: previous)
        // D: only a line that will be posted is guarded, since tier 3 can be a model call.
        var shown = outcome
        // #689: the canary's call on the line is the run's spend, collected before the row is
        // closed so `finish` writes the true total in its one write.
        let guardSpend = GuardSpend()
        if posts, stdout != nil {
            let checked = await GuardUsage.$sink.withValue(guardSpend.sink) {
                await scriptLineGuard(outcome)
            }
            shown = checked.withoutTier3 ? checked.line + " " + ScriptJobs.withoutTier3Marker : checked.line
        }
        let finishedAt = now()
        do {
            try ledger.finish(runId: run.id, status: status, outcome: shown, failureReason: failureReason,
                              blockedTool: nil, tokens: guardSpend.total, finishedAt: finishedAt)
            try ledger.recordScript(runId: run.id, stdout: stdout, stderr: stderr, posted: posts)
            if !figures.isEmpty { try ledger.recordMountFigures(runId: run.id, figures) }
        } catch {
            print("[JobRunner] could not close the run for \(job.name): \(error)")
        }
        await refreshAttention()
        let retry = Self.retryDecision(status: status, attempt: job.retryAttempt, retryEnabled: job.policy.retry,
                                       watcherFire: Self.isPathDriven(origin: origin, job: job), now: finishedAt)
        await apply(retry, job: job, status: status)
        // #688: after the retry decision, which a pause then overrides; the pause has its own card.
        if let pauseWhy { await pause(job: job, origin: origin, reason: pauseWhy, at: finishedAt, note: note) }
        guard posts else { return }
        await deliver(EventCard(kind: "job_run", runId: run.id, jobId: job.id, jobName: job.name,
                                status: status,
                                outcome: Self.cardOutcome(shown, retry: retry, now: finishedAt),
                                startedAt: startedAt, finishedAt: finishedAt,
                                catchUpNote: note, builtin: true), for: job)
    }

    /// Records a gate that could not answer, and pauses the job on the third in a row (§7).
    ///
    /// The first two are quiet rows — a flaky server or a machine off the network is not worth a
    /// card apiece — and the third is the pause, which gets one, because at that point the job has
    /// stopped and only a person can start it again.
    private func noteGateError(_ detail: String, job: Job, origin: FireOrigin, at: Date,
                               note: String? = nil) async -> Admission {
        var previousErrors = 0
        do {
            previousErrors = Self.gateErrorStreak(
                in: try ledger.runs(jobId: job.id, limit: Self.consecutiveGateErrorsToPause))
        } catch {
            // Counting is what decides the pause, and a failed count must not be read as "this is
            // the third": leave the streak at zero and let the next tick ask again.
            print("[JobRunner] could not count \(job.name)'s gate errors: \(error)")
        }
        guard previousErrors + 1 < Self.consecutiveGateErrorsToPause else {
            await pause(job: job, origin: origin, reason: Self.gateFailingReason, at: at, note: note)
            return .gateError(detail: detail, paused: true)
        }
        await recordGateRow(job: job, origin: origin, at: at, status: .interrupted, outcome: nil,
                            reason: Self.gateErrorReason(detail), signal: nil, note: note)
        return .gateError(detail: detail, paused: false)
    }

    /// How many of the newest rows, in a row, are gate errors. Newest first, stopping at the first
    /// row that is anything else: a run that happened, a quiet tick, or the pause row itself.
    ///
    /// The rows come from `decodeRuns`, which drops one it cannot read — so an unreadable row
    /// between two errors collapses the streak and the pause takes an extra tick. That is the fail
    /// direction to have: it narrows towards pausing late rather than pausing a job nothing is
    /// wrong with.
    static func gateErrorStreak(in runs: [JobRun]) -> Int {
        runs.prefix { ($0.failureReason ?? "").hasPrefix(gateErrorPrefix) }.count
    }

    /// Forgets everything held in memory for a job that is gone. `/jobs delete` calls it: the
    /// `queuedFire` column goes with the row, but this actor's copy of the origin would outlive it
    /// and be handed to a job created later under the same id.
    func forget(jobId: UUID) {
        queuedOrigins.removeValue(forKey: jobId)
        queuedNotes.removeValue(forKey: jobId)
        queuedURLFires.remove(jobId)
    }

    /// D6 decision 16: re-reads `AppState.ledgerAttention` after a write that moved it, in one
    /// hop (the actor-helper rule).
    private func refreshAttention() async {
        guard let state else { return }
        await MainActor.run { _ = state.refreshLedgerAttention() }
    }

    /// D6 decision 15: a ledger row was just begun, told to the Run Log in one hop.
    private func reportRowWritten() async {
        guard let state else { return }
        await MainActor.run { state.bumpRunLogRevision() }
    }

    /// The blocked run's banner, if one is up: the claim acknowledged the run (D6 decision 7).
    private func withdrawCardBanner(_ runId: UUID) async {
        guard let state else { return }
        await MainActor.run { state.withdrawCardBanner(runId: runId) }
    }

    /// D6 decision 5: one activity of `job` began (`+1`) or ended (`-1`), told to
    /// `AppState.runningJobs` in one hop (the actor-helper rule). Keyed by the job id, so a gate, a
    /// built-in and an approved call all count, which `engineTurnCounts` never sees.
    private func reportRunning(_ job: Job, _ delta: Int) async {
        guard let state else { return }
        let id = job.id, name = job.name
        await MainActor.run { state.adjustRunningJob(id: id, name: name, by: delta) }
    }

    /// A held fire's origin plus everything the coordinator has been holding for the same job, and
    /// the burst arithmetic that came with it (§3, R-D4-9). Asked only of `.watcher`-rooted holds:
    /// see `mergedWatcherOrigin`. The origin is re-wrapped in `.queued` by both callers, so the row
    /// still records `queued` and the gate still reads the root.
    ///
    /// The summary is `nil` for a non-watcher root and when no source is wired: a null column is
    /// the honest answer when nobody counted, and `run` fills in `delivered`/`pathsWithheld` from
    /// the prompt build for the summaries that do arrive.
    private func mergedHeldOrigin(_ held: FireOrigin,
                                  jobId: UUID) async -> (origin: FireOrigin, watch: WatchSummary?) {
        guard held.isWatcher, let heldPathsSource else { return (held, nil) }
        let taken = await heldPathsSource(jobId)
        return (Self.mergedWatcherOrigin(held, taking: taken.paths), taken.summary)
    }

    /// Remembers the one trigger held back while this job is busy. One, never a queue of them: a
    /// job that fell far behind should run once when it is free, not N times in a row.
    private func hold(fire at: Date, for job: Job, origin: FireOrigin, note: String? = nil) {
        // The origin is the runner's own, not a column: the paths in it are what a watch saw
        // seconds ago, so they are worth carrying into the held fire but not worth surviving a
        // restart — and a second column would be a second thing to keep in step with `queuedFire`.
        //
        // Watch paths accumulate rather than replace (§3): the latest burst used to win, which
        // meant a second save while the run was going threw away the first one's paths and the
        // held fire ran on less than it was given. A fire with no paths (a scheduled one) still
        // leaves whatever a watch left rather than overwriting it with nothing, and a watch fire
        // held on top of a hand-started one takes over, because that one has no burst to lose.
        // Unbounded growth is not a risk: the coordinator offers no further fire once it has been
        // answered `.queued`, so what lands *here* is bounded by `maxTrackedPaths`. The re-fire's
        // own list is the union of two such sets — this hold and what `takeHeldPaths` returns — so
        // up to twice that; the 100-path cap in `buildPrompt` is what bounds what a run sees.
        if let existing = queuedOrigins[job.id] {
            if existing.isWatcher {
                queuedOrigins[job.id] = Self.mergedWatcherOrigin(existing, taking: origin.paths)
            } else if !origin.paths.isEmpty {
                queuedOrigins[job.id] = origin
            }
        } else {
            queuedOrigins[job.id] = origin
        }
        // The catch-up count travels with the held fire (R44). One burst per job, so there is
        // never a second count to argue with; a later ordinary fire held on top of this one
        // carries no note and must not wipe the one already waiting, or the occurrences a sleep
        // dropped are recorded nowhere at all.
        if let note { queuedNotes[job.id] = note }
        if origin.carriesURL { queuedURLFires.insert(job.id) }
        do {
            guard job.queuedFire == nil else { return }
            try ledger.setQueuedFire(jobId: job.id, at: at)
        } catch {
            // Nothing will take a fire that was never recorded, so the origin must not be left
            // behind either: it would be handed to the *next* held fire as if it were its own.
            queuedOrigins.removeValue(forKey: job.id)
            queuedNotes.removeValue(forKey: job.id)
            queuedURLFires.remove(job.id)
            print("[JobRunner] could not queue a fire for \(job.name): \(error)")
        }
    }

    /// The trigger held back while this job ran, cleared as it is taken — so a trigger arriving
    /// during the *next* run is what refills the slot rather than this one firing forever. `nil`
    /// when nothing was held.
    private func takeQueuedFire(job: Job) -> (origin: FireOrigin, note: String?, byURL: Bool, generation: Int)? {
        let stored: Job?
        do { stored = try ledger.job(id: job.id) } catch {
            print("[JobRunner] could not take the queued fire for \(job.name): \(error)")
            return nil
        }
        guard let stored else {
            // Deleted mid-run: there is no column left to clear, but this actor's copy would
            // outlive the row it belonged to.
            queuedOrigins.removeValue(forKey: job.id)
            queuedNotes.removeValue(forKey: job.id)
            queuedURLFires.remove(job.id)
            return nil
        }
        // The freshly read row's policy, not the snapshot's: a job switched to `skip` mid-run must
        // not take a fire its policy no longer keeps, and one switched to `queue` must. Switched
        // away, the held fire is not deferred, it is abandoned — so both halves of it go, or
        // `/jobs` keeps showing a queued fire nothing will ever take and a later switch back to
        // `queue` inherits a trigger from another era.
        guard stored.policy.overlap == .queue else {
            discardQueuedFire(job: stored)
            return nil
        }
        guard stored.queuedFire != nil else {
            queuedOrigins.removeValue(forKey: job.id)
            queuedNotes.removeValue(forKey: job.id)
            queuedURLFires.remove(job.id)
            return nil
        }
        do {
            try ledger.setQueuedFire(jobId: job.id, at: nil)
        } catch {
            print("[JobRunner] could not clear the queued fire for \(job.name): \(error)")
            return nil
        }
        let generation = holdGenerations[job.id, default: 0]
        holdGenerations[job.id] = generation + 1
        return (queuedOrigins.removeValue(forKey: job.id) ?? .schedule,
                queuedNotes.removeValue(forKey: job.id),
                queuedURLFires.remove(job.id) != nil, generation)
    }

    /// One line with the catch-up count folded in, for the paths that have no card to put it on.
    private static func withNote(_ text: String?, _ note: String?) -> String? {
        guard let note else { return text }
        guard let text, !text.isEmpty else { return note }
        return "\(text) (\(note))"
    }

    /// Drops a held fire that nothing is going to take, column and origin together.
    private func discardQueuedFire(job: Job) {
        queuedOrigins.removeValue(forKey: job.id)
        queuedNotes.removeValue(forKey: job.id)
        queuedURLFires.remove(job.id)
        guard job.queuedFire != nil else { return }
        do {
            try ledger.setQueuedFire(jobId: job.id, at: nil)
        } catch {
            print("[JobRunner] could not drop the queued fire for \(job.name): \(error)")
        }
    }

    /// Stops a job, says why on the job itself, and tells the user once: the reason on a
    /// zero-length `interrupted` row and on a card. Both, because they answer different questions
    /// — `/jobs` shows the row, and the card is the only thing that reaches someone who is not
    /// looking for it.
    ///
    /// `note` is the scheduler's catch-up count (§5), which goes on the card and not into
    /// `pausedReason`: the reason is what `/jobs` prints and `/jobs resume` clears, and it has to
    /// keep saying why the job stopped rather than how far behind it happened to be.
    private func pause(job: Job, origin: FireOrigin, reason: String, at: Date,
                       note: String? = nil) async {
        do {
            // An owner's pause stands: it is what keeps a model's re-schedule from making a URL
            // link live again, and the job is stopped either way. Nothing to record or tell.
            guard try ledger.pauseUnlessOwnerPaused(jobId: job.id, reason: reason) else { return }
        } catch {
            print("[JobRunner] could not pause \(job.name): \(error)")
        }
        do {
            let run = try Self.recordStillborn(job: job, ledger: ledger, reason: reason,
                                               triggerKind: origin.triggerKind, now: at)
            await reportRowWritten()
            // `network` as the three run sites say it (L1): the card line reads the same
            // whichever site wrote it.
            await deliver(EventCard(runId: run.id, jobId: job.id, jobName: job.name,
                                    status: .interrupted, outcome: reason, startedAt: at,
                                    finishedAt: at, weightedTokens: 0, catchUpNote: note,
                                    network: job.effectiveGrant?.network == true), for: job)
        } catch {
            print("[JobRunner] could not record the pause for \(job.name): \(error)")
        }
    }

    /// Stops a watch whose folder is gone (§7): deleted, renamed or unmounted, so the stream is
    /// dead and no save will ever wake this job again. A pause, not a silent stop, because a watch
    /// that looks live in `/jobs` and never fires is the failure nobody notices — and `reason` is
    /// the caller's to word, since only the stream knows which path vanished.
    ///
    /// The origin is a watcher with no paths: nothing changed, the watch itself did.
    ///
    /// Idempotent on the row, not on the argument: the manager can report one vanished root twice
    /// — the hook its first pause fires re-enters `sync`, which pauses the next vanished job before
    /// the report loop that woke it gets there — and a second card for one deletion is a second
    /// thing to explain. A row that is gone is nothing to pause either.
    func pauseUnavailable(job: Job, reason: String) async {
        guard let current = try? ledger.job(id: job.id), current.pausedReason == nil else { return }
        await pause(job: current, origin: .watcher(paths: []), reason: reason, at: now())
    }

    /// Creates the background conversation, records the run, runs the turn, closes the row and
    /// delivers the card. Never throws: a fire is unattended, so every failure here is logged and
    /// the run is still accounted for in the ledger rather than surfacing to a caller with no one
    /// to tell.
    ///
    /// Private: `fire` is the only way in, so nothing can start a run that skipped admission.
    private func run(job: Job, origin: FireOrigin, limits: JobLimits, gate: GateContext? = nil,
                     note: String? = nil, watch: WatchSummary? = nil,
                     afterBegin: (() async -> Void)? = nil) async {
        // #463: a stop that arrived before this run means it never starts: no row, no
        // conversation (decision 16, "before admission").
        if let stop, let reason = stop.arm() {
            print("[JobRunner] not running \(job.name): \(reason)")
            return
        }
        defer { stop?.disarm() }
        // Before anything that opens a conversation: a built-in has no turn and no transcript.
        if case .builtin(let name) = job.action {
            await runBuiltin(name, job: job, origin: origin, note: note, afterBegin: afterBegin)
            return
        }
        // #330: a script job runs in the VM with no conversation and no model.
        if case .script(let spec) = job.action {
            await runScript(spec, job: job, origin: origin, note: note, afterBegin: afterBegin)
            return
        }
        // L1: a grant on a read-only row is inert — never stamped, never checked.
        let grant = job.effectiveGrant
        let startedAt = now()
        let title = "\(job.name) · \(ISO8601DateFormatter().string(from: startedAt))"
        guard let conversationId = await openConversation(for: job, titled: title,
                                                          sandboxed: job.profile == .mutating,
                                                          grant: grant) else {
            print("[JobRunner] not running \(job.name): \(Self.releasedReason)")
            return
        }

        // Before the row, not after it: two of the eight figures a watch summary carries are the
        // build's — how many paths got past the cap, and whether the guard withheld the block —
        // and a row inserted first would have to be updated with them a moment later. One write,
        // so a crash between the two cannot leave a run row whose summary contradicts its prompt.
        // #689: the tier-3 canary on the gate's output is this run's spend, through its conversation.
        let guardSink = await MainActor.run { [state] in GuardUsage.charging(conversationId, in: state) }
        let promptBuild = await GuardUsage.$sink.withValue(guardSink) {
            await Self.buildPrompt(job: job, changedPaths: origin.paths, gateOutput: gate?.payload,
                                   protectionEnabled: protectionEnabled)
        }
        var summary = watch
        summary?.delivered = promptBuild.delivered
        summary?.pathsWithheld = promptBuild.pathsWithheld

        var run = JobRun(jobId: job.id, jobName: job.name, triggerKind: origin.triggerKind,
                         startedAt: startedAt, transcriptConversationId: conversationId)
        // Nil for every fire no burst started, which is what leaves the column null on the rows
        // §6 says it should be null on.
        run.watchSummary = summary
        // 5c §0.6: whose prices this run's spend is weighed at, for as long as the row exists.
        // Only here: every other row (gate, built-in, stillborn, approved call) spends nothing.
        run.provider = config.primaryProvider
        let tier = engine?.modelTier   // a job run has no /model or profile tier: the engine's own
        run.tier = tier?.rawValue
        // #370: the id the client resolves for this tier, through the same config, so cache reads
        // price at this model's ratio rather than the provider's.
        run.model = tier.map { config.getModel(for: $0) }
        do {
            try ledger.begin(run: run)
        } catch {
            // The row is what makes a run visible — without it the turn would burn tokens and a
            // model call with nothing to show for it, and `finish` below would throw anyway.
            // Deleting the job out from under a due tick is the way this happens.
            print("[JobRunner] not running \(job.name): could not record the run: \(error)")
            await closeSession(conversationId, status: "not recorded")
            return
        }
        await afterBegin?()
        await reportRowWritten()
        do {
            // Here, not in the scheduler: this is the moment a turn actually starts, and the
            // scheduler hands triggers over before admission has decided anything (§4).
            try ledger.setLastRun(jobId: job.id, at: startedAt)
        } catch {
            print("[JobRunner] could not stamp the last run of \(job.name): \(error)")
        }
        if let gate {
            // What the gate saw, on the row of the run it let through: this is what the next
            // evaluation compares against (`JobLedger.lastGateSignal`), so a run that happens
            // without it would ask the same question again next tick and get the same answer.
            do { try ledger.setGateSignal(runId: run.id, gate.signal) }
            catch { print("[JobRunner] could not record the gate signal for \(job.name): \(error)") }
        }

        // R12: a mutating job runs in the container or not at all. The conversation is pinned
        // `.sandboxed`, but a pin is an intent — with the runtime gone or sandboxing switched off
        // since the job was created, `SandboxPolicy.resolve` downgrades it to the host silently,
        // and an unattended run with the full tool surface on the host is the one outcome this
        // profile exists to prevent. Refused like any other failure, so the card and the retry
        // ladder say so.
        // #463: a stop that came while the row was being written starts nothing more, and in
        // particular not the network check below, which can take seconds.
        if await closedForStop(run: run, job: job, conversationId: conversationId, note: note) { return }
        if job.profile == .mutating, !sandboxAvailable() {
            await closeFailed(run: run, job: job, origin: origin, conversationId: conversationId,
                              reason: Self.sandboxUnavailableReason, at: now(), note: note)
            return
        }
        // §0.8: the grant is a claim about the disk made once, and the disk moves. Asked before
        // the container exists; a miss is a failed row on the ordinary ladder.
        if let grant {
            if let drift = JobGrant.drift(grant) {
                await closeFailed(run: run, job: job, origin: origin, conversationId: conversationId,
                                  reason: drift, at: now(), note: note)
                return
            }
            // §0.7: "network off" is a network that has to exist. This is the check that puts the
            // reason on the row; the session manager asks again at create so a container rebuilt
            // mid-turn is isolated too.
            if !grant.network {
                if await closedForStop(run: run, job: job, conversationId: conversationId, note: note) { return }
                if let detail = await checkIsolatedNetwork() {
                    // A check a stop cut short (no self-start, below) is the stop's, not a failure.
                    if await closedForStop(run: run, job: job, conversationId: conversationId, note: note) { return }
                    await closeFailed(run: run, job: job, origin: origin, conversationId: conversationId,
                                      reason: Self.isolatedNetworkUnavailableReason(detail), at: now(), note: note)
                    return
                }
            }
        }

        guard let engine else {
            await closeInterrupted(run: run, conversationId: conversationId, at: now())
            return
        }
        // #920 slice 1b: Brian's answers to items this job raised, ahead of the job's own prompt. Each is
        // framed as his decision (`inboxAnswerFrame`); the run's tools stay what its profile allows.
        let answers = await engine.takeJobInboxAnswers(jobId: job.id, for: conversationId)
        let prompt = answers.map { Self.jobInboxAnswersPreamble + "\n\n" + $0 + "\n\n---\n\n" + promptBuild.text } ?? promptBuild.text

        // `deadlineClock`, not the injected `now`: this deadline bounds a turn that is happening
        // right now, so a test (or a replayed occurrence) that pins the ledger's clock to another
        // instant must not make every run time out before its first model call. Uptime, not the
        // wall clock (#608): a lid close mid-run does not spend the run's time, so the run carries
        // on with what it had left on wake. The round check (`TurnBudget`) reads the same clock.
        let deadlineClock = self.deadlineClock
        let deadline = deadlineClock.now() + TimeInterval(limits.runTimeoutSeconds)
        let budget = TurnBudget(maxTokens: limits.perRunTokens, deadline: deadline, clock: deadlineClock,
                                provider: run.provider, model: run.model)
        // Stay awake for this run, and no longer: the watchdog gives the assertion back at the
        // deadline even when the turn overruns it, so a wedged run cannot hold the Mac awake for
        // the rest of the session. `ActivityHolder` ends once, whichever gets there first.
        // #463: a stop that came before here starts no turn. A stop after this check claims the
        // ending from the signal queue (`attachEnding`, below).
        if await closedForStop(run: run, job: job, conversationId: conversationId, note: note) { return }
        let holder = ActivityHolder(api: activity, reason: "Iris job \(job.name)")
        // One claim, taken by whichever of the two gets there first, because "the turn came back"
        // and "the deadline arrived" are a race and the run has exactly one ending. The watchdog
        // used to set a flag unconditionally, so a turn that returned microseconds before the
        // deadline was still written `failed` / "budget: time exceeded" — a completed run reported
        // as a timeout.
        let ending = DeadlineFlag()
        // The turn is a task of its own so the deadline can actually end it. The budget check at
        // the top of each model round cannot: a turn parked inside a model call that never returns
        // never reaches another round, which is exactly the run a timeout exists for.
        // The turn's claim on the thinking indicator and this conversation's engine-turn count,
        // held here so the deadline can give it back for a turn that will not. `thinkingCount` is
        // one global count: an abandoned turn that kept it would leave the spectrum lit and
        // Escape appending "Interrupted." to whatever the user is reading, for the rest of the
        // session.
        let lifetime = TurnLifetime()
        let usageSink = LedgerUsageSink(ledger: ledger, runId: run.id, jobName: job.name)
        // The same budget and sink for every engine working for this run (#313): a subagent or
        // evaluator it delegates to is refused its next round once the run is over budget, and
        // its rounds reach the row. Dropped at the drain in `readTurn`.
        if let state {
            await MainActor.run { state.registerRun(conversationId, budget: budget, sink: usageSink) }
        }
        let turnTask = Task { [weak engine, weak orphanState = state, stop] in
            await engine?.processInput(prompt, source: "job:\(job.name)",
                                       conversationId: conversationId, turnBudget: budget,
                                       usageSink: usageSink, lifetime: lifetime)
            // Claimed the instant the turn is back, before anything else can suspend: having won,
            // this run ended on its own terms and is never an overrun, whatever the watchdog does
            // next. A turn that lost — one the deadline already gave up on — claims nothing and
            // writes nothing: the row it would have written was closed at the deadline.
            // A stop cancels the turn from the signal queue before its watcher can claim (#463),
            // so a turn back after a stop was asked for claims it as the stop's: it came back
            // because it was cancelled.
            let mine: DeadlineFlag.Ending = stop?.requestedReason.map { .signal($0) } ?? .turn
            if ending.claim(mine) { return true }
            // Except this, which is not a record of the run but a bucket in `AppState`: a denial
            // the orphan collected after `readTurn` drained would sit against a conversation
            // nothing will ever read again. Same drain `closeInterrupted` does, same reason.
            if let orphanState {
                await MainActor.run { _ = orphanState.takeBackgroundDenials(for: conversationId) }
            }
            return false
        }
        // So a CLI exiting at once can cancel this turn from its signal queue before it reads the
        // registries (#463): the clean stop below goes through the claim, that path cannot wait.
        // The stop's claim on the ending, then the turn, both on the signal queue (#615), as the
        // deadline's are on its own: a stop is never left waiting for a pool thread to say so.
        stop?.attachEnding { reason in
            if ending.claim(.signal(reason)) { holder.end() }
        }
        stop?.attachTurn { turnTask.cancel() }
        // On a dispatch queue, not the cooperative pool (invariant 4, #603): a pool held by
        // blocking work used to hold this deadline with it, so the run, its sleep assertion and
        // whatever its commands were doing outlived the timeout for as long as the pool was held.
        // Everything the deadline does is synchronous here: the claim, giving the assertion back,
        // and `cancel()`, whose cancellation handlers (the commands' kill ladders) run on this
        // thread.
        let watchdog = RunDeadlineWatchdog(deadline: deadline, slice: watchdogSlice, clock: deadlineClock) {
            // Lost the claim: the turn is already over, so ending its assertion and cancelling it
            // are not the deadline's to do.
            guard ending.claim(.deadline) else { return }
            holder.end()
            // Cooperative, and that is the whole reason this does not wait for it: a turn parked
            // where nothing checks cancellation never comes back, and `run()` returning on the
            // claim is what stops that wedging the job forever. The orphaned task leaks — a
            // bounded cost, against a job that would otherwise never run again.
            turnTask.cancel()
        }
        // Whichever of them claimed the ending, not `turnTask.value`: awaiting the turn here gave
        // a non-cooperative one the power to hold `fire` open — and with it the job's `inFlight`
        // slot, its `running` row, and a skip row per cadence tick — for as long as it liked.
        let how = await ending.wait()
        watchdog.cancel()
        holder.end()
        let overran = how == .deadline
        var stoppedBy: String?
        if case .signal(let reason) = how { stoppedBy = reason }
        // The indicator is the run's while the run is running, and this run is over. A turn that
        // came back released it on its own way out, so this is a no-op then; a turn the deadline
        // or the stop's grace abandoned never will, so this is the only release it gets.
        var abandoned = overran
        if stoppedBy != nil, let stop {
            let by = stop.graceDeadline ?? .now() + stop.grace
            abandoned = !(await Self.returns(by: by) { _ = await turnTask.value })
        }
        if abandoned { await lifetime.release() }
        // The soft stop leaves a line saying why the turn ended; a turn the deadline abandoned
        // never gets to, so without this its transcript just stops (#263). A job run's engine is
        // always the main agent.
        // A turn whose own soft stop wrote the line just before the deadline claimed the run is
        // not told twice.
        if overran, let state {
            let line = IrisEngine.budgetStopLine(origin: "Main agent", reason: TurnBudget.timeExceeded)
            await MainActor.run {
                let last = state.conversations.first { $0.id == conversationId }?.messages.last { $0.role == .system }
                if last?.content != line { state.appendMessage(role: .system, content: line, to: conversationId) }
            }
        }
        let finishedAt = now()

        guard let turn = await readTurn(conversationId: conversationId) else {
            await closeInterrupted(run: run, conversationId: conversationId, at: finishedAt,
                                   reason: stoppedBy ?? Self.releasedReason)
            return
        }

        // A cancelled turn leaves a transcript that looks like silence, and `noReplyReason` would
        // be a true sentence about the wrong thing. The deadline or the stop is why this run
        // ended, so the row says so — this is the only place that knows.
        let status: JobRun.Status = overran ? .failed : stoppedBy != nil ? .interrupted
            : Self.status(messages: turn.messages, denials: turn.denials,
                          softStopped: Self.softStopped(in: turn.messages))
        let outcome = Self.outcome(from: turn.messages)
        // The whole call, not just its name: the card renders every argument and "Approve and
        // run" re-dispatches exactly this (§6). Only the first — a run has one ending.
        let blockedCall = (overran || stoppedBy != nil) ? nil : turn.denials.first
        let blockedTool = blockedCall?.toolName
        let failureReason = overran ? TurnBudget.timeExceeded
            : stoppedBy ?? Self.failureReason(status: status, messages: turn.messages, blockedTool: blockedTool,
                                              blockedReason: blockedCall?.reason ?? .approval,
                                              blockedNearest: blockedCall?.grantNearest)
        do {
            // The conversation is fresh, so its accumulated `tokenUsage`, plus what its subagents
            // spent while the run was active (#313), IS this run's cost.
            try ledger.finish(runId: run.id, status: status, outcome: outcome,
                              failureReason: failureReason, blockedTool: blockedTool,
                              tokens: turn.tokens, finishedAt: finishedAt)
        } catch {
            print("[JobRunner] could not close the run for \(job.name): \(error)")
        }
        if let blockedCall {
            // After `finish`, and separately from it: the row has to exist, and a blocked call
            // that fails to store still leaves a correctly-closed `blockedOnApproval` row behind.
            do { try ledger.setBlockedCall(runId: run.id, blockedCall) }
            catch { print("[JobRunner] could not store the blocked call for \(job.name): \(error)") }
        }
        // #1921 part 2: what the run proposed goes to the Inbox, one item for the run, whatever ended it: a proposal made
        // before a deadline or a stop is still the owner's to answer.
        let proposals = turn.proposals
        let proposingState = state
        await MainActor.run {
            _ = proposingState?.raiseJobProposalsItem(runConversationId: conversationId, runId: run.id, jobId: job.id,
                                             jobName: job.name, proposals: proposals)
        }

        // Decided before the card is built, because what happens to the schedule next is part of
        // what the card has to say: "failed" and "failed, trying again in a minute" are different
        // news to someone who has to decide whether to go and look.
        let retry = Self.retryDecision(status: status, attempt: job.retryAttempt,
                                       retryEnabled: job.policy.retry,
                                       watcherFire: Self.isPathDriven(origin: origin, job: job),
                                       now: finishedAt)
        await apply(retry, job: job, status: status)

        // What the card can offer a person to do about the blocked call (§6). The refusals are
        // decided here, without a model. Vibecop's verdict is not: a local engine can take seconds,
        // and a CLI exit-now in that wait left the `blockedOnApproval` row above with no card ever
        // offering it (#521). So the card is saved without the verdict, and the verdict is written
        // onto it once it comes, unless the run has been approved or dismissed by then.
        let decided = await offerWithoutVerdict(for: blockedCall)
        let makeCard = { (approval: ApprovalOffer) in EventCard(runId: run.id, jobId: job.id, jobName: job.name, status: status,
                             // A card shows one line. With no reply to show, that line is why
                             // there is none (§6.2) — a blank failed card tells nobody anything.
                             outcome: Self.cardOutcome(outcome ?? failureReason, retry: retry,
                                                       now: finishedAt),
                             blockedTool: blockedTool,
                             startedAt: startedAt, finishedAt: finishedAt,
                             totalTokens: turn.tokens.totalTokenCount,
                             weightedTokens: turn.tokens.weighted(provider: run.provider, model: run.model),
                             costNote: DelegatedCharge.estimatedNote(turn.tokens.delegatedCharges),
                             transcriptConversationId: conversationId,
                             // The card keeps a display copy: the ledger holds the call that
                             // gets re-dispatched, and a long body belongs in one place only.
                             blockedCall: blockedCall.map(EventCard.displayCopy),
                             vibecopVerdict: approval.verdict,
                             vibecopReason: approval.reason,
                             approvalBlockedReason: approval.refusal,
                             catchUpNote: note,
                             network: grant?.network == true,
                             watchSummary: run.watchSummary) }
        let card = makeCard(decided ?? .nothing)
        let destination = await deliverAndSave(card, for: job)
        if decided == nil, let blockedCall {
            // #689: the row is closed by now, so Vibecop's cloud call is added to it directly.
            let ledger = self.ledger
            let runId = run.id
            // #1676: a routed call is priced at its route's rate on the row, as #1667 prices a conversation's.
            let verdict = await GuardUsage.$sink.withValue(GuardUsage.Sink(record: { usage, pricing in
                do { try ledger.addUsage(runId: runId, usage: usage, pricing: pricing) }
                catch { print("[JobRunner] could not charge a guard call to the run: \(error)") }
            })) { await verdictOffer(for: blockedCall) }
            await attachVerdict(to: card, as: makeCard(verdict), in: destination)
        }
        await close(conversationId, status: card.statusText, forStop: true)
    }

    // MARK: The blocked call, on the card (#187 §6)

    /// What a card can offer a person to do about the call a run failed closed on: the reason no
    /// click can authorise it, when there is one, and otherwise what Vibecop makes of it.
    struct ApprovalOffer: Equatable, Sendable {
        /// Non-nil means "Approve and run" is not offered, and this is what the card says instead.
        let refusal: String?
        let verdict: String?
        let reason: String?
        static let nothing = ApprovalOffer(refusal: nil, verdict: nil, reason: nil)
    }

    /// Decided as the card is WRITTEN: the refusals before it is saved, the verdict straight after
    /// and written onto it (#521). The refusals because a card is a snapshot — it has to read
    /// correctly months later, after the job has been renamed or deleted, without re-deriving
    /// anything. The verdict because it is there to inform the person before they click, which is
    /// too late if it is only taken when they do: **Vibecop still runs
    /// on the persisted call, and a human click overrides a `DENY` rather than skipping the
    /// evaluation** (§6). Nothing is asked about a call no click can authorise — a refusal is
    /// already the answer, and a local model call to decorate it would be spent for nothing.
    /// Takes the job rather than the blocked run's conversation, because the job is what decides
    /// how the call would run if it were approved. Internal so a test can ask for the offer
    /// without driving a whole turn.
    func approvalOffer(for call: BlockedCall?, job: Job) async -> ApprovalOffer {
        if let decided = await offerWithoutVerdict(for: call) { return decided }
        guard let call else { return .nothing }
        return await verdictOffer(for: call)
    }

    /// The offer when no model has to be asked: nothing to offer, or a refusal. `nil` means the
    /// click is offered and Vibecop's verdict is what is left to take.
    func offerWithoutVerdict(for call: BlockedCall?) async -> ApprovalOffer? {
        guard let call, let state else { return .nothing }
        // R13 is not stored: the card decides it from the call's own reason, so a card written by
        // a build that stored nothing still cannot offer a button for a read-only job's call.
        guard call.reason != .profile else { return .nothing }
        let protectedTarget = await MainActor.run { state.permissions.isProtectedWrite(call) }
        if protectedTarget {
            return ApprovalOffer(refusal: EventCard.protectedNotApprovable, verdict: nil, reason: nil)
        }
        // The third class no click can authorise (#282 §0.13): a file-tool call refused outside
        // the grant. `grantNearest` is set for exactly that case (5b), and `executeApprovedCall`
        // would decide a nil mount for it — the click could only fail after spending the one-shot.
        if call.grantNearest != nil {
            return ApprovalOffer(refusal: EventCard.outsideGrantNotApprovable, verdict: nil, reason: nil)
        }
        return nil
    }

    /// Vibecop's verdict on a call the card offers to approve.
    func verdictOffer(for call: BlockedCall) async -> ApprovalOffer {
        guard let state else { return .nothing }
        // The verdict is taken about the path the tool actually takes (#282 §3). A `write_file`
        // (or `read_file`) runs on the host at the granted path whatever the profile — a mutating
        // job's host write is not sandboxed — so it is judged as a host call; only a `run_command`
        // is the container's or nobody's (R20), so only a command is judged as sandboxed.
        let sandboxed = call.toolName == "run_command"
        let verdict = await state.vibecopVerdict(for: call, inSandbox: sandboxed,
                                                 vibecopEnabled: config.enableVibecop)
        return ApprovalOffer(refusal: nil, verdict: verdict?.decision, reason: verdict?.reason)
    }

    // MARK: Approve and run (#187 §6)

    /// What a click on "Approve and run" did. A refusal carries the sentence the user is shown:
    /// silence after a click reads as a broken button rather than a refused one.
    enum ApprovalOutcome: Equatable, Sendable {
        case dispatched(runId: UUID)
        case refused(String)
    }

    /// Why a set of proposals wasn't run (#1921 part 2).
    struct ApprovalRefusal: Error, Equatable, Sendable {
        let reason: String
        init(_ reason: String) { self.reason = reason }
    }

    /// The `triggerKind` an approved call's row records. Queried, so it is spelled once.
    static let approvalTriggerKind = "approval"

    static let missingRunRefusal = "that run is no longer in the ledger"
    static let noBlockedCallRefusal = "that run recorded no call to approve"
    /// R13: a `readOnly` job's call was not refused for want of a human, so no human can grant it.
    static let profileNotApprovableRefusal = "a read-only job's call cannot be approved; the job would have to be mutating"
    static let missingJobRefusal = "that job has been deleted"
    /// R10: `IrisPaths.protectedWriteDirs` (`config/`, `plugins/`, `exchange/`, `profiles/`) are where permission is granted.
    static let protectedWriteRefusal = "it would write into a protected directory, which an approval cannot authorise"
    static let outsideGrantRefusal = "it was refused outside the job's grant, which an approval cannot widen; re-schedule the job with a grant that covers it"
    static let alreadyApprovedRefusal = "it has already been approved once"
    static let runnerUnavailableRefusal = "jobs are not available right now"
    static func ledgerRefusal(_ error: any Error) -> String { "the ledger could not be read: \(error)" }

    /// The sentence a refused click puts in the conversation the card is in. Spelled once: the
    /// runner writes it for every refusal it decides, and `AppState` writes it for the one case
    /// there is no runner to decide anything.
    static func refusalNotice(_ reason: String) -> String { "Not run: \(reason)." }

    /// Dispatches the call a person approved on an event card: exactly that call, exactly once, as
    /// a tracked run of its own (§6).
    ///
    /// Deliberately not "resume the job". The original turn is over and the model's plan after the
    /// blocked call is unknowable, so re-entering it would be guessing on the user's behalf with
    /// their approval in hand. What the call did is reported on a follow-up card; if the job needs
    /// to go further, its next fire takes it there.
    ///
    /// The one-shot lives in the ledger, not in this actor: `markApproved` stamps `approvedAt` in
    /// the same `UPDATE` that checks it is unset, and it is stamped BEFORE the call runs. A second
    /// click, a second process, and a crash between the click and the execution therefore all land
    /// on the same refusal instead of running the call twice.
    ///
    /// The row this writes is an ordinary `job_runs` row, so the approved call counts towards the
    /// breaker and the daily budgets the next fire is judged against. Admission is deliberately
    /// NOT re-run over it: a person clicking a button is not an unattended fire, and refusing them
    /// because the job is paused (it usually is, after a failure) would make the button a lie.
    func runApproved(runId: UUID) async -> ApprovalOutcome {
        // Every refusal is said out loud, and the ones decided before the job is known have
        // nowhere but Activity to say it — a pruned row is exactly the click that most needs an
        // answer, because the card it came from is still on screen.
        let blocked: JobRun?
        do { blocked = try ledger.run(id: runId) } catch {
            return await refuse(Self.ledgerRefusal(error), for: nil)
        }
        guard let blocked else { return await refuse(Self.missingRunRefusal, for: nil) }
        guard let call = blocked.blockedCall else {
            return await refuse(Self.noBlockedCallRefusal, for: nil)
        }
        let stored: Job?
        do { stored = try ledger.job(id: blocked.jobId) } catch {
            return await refuse(Self.ledgerRefusal(error), for: nil)
        }
        // Read before R13 rather than after, only so the refusal can be said where the card is.
        guard let job = stored else { return await refuse(Self.missingJobRefusal, for: nil) }
        // D6 decision 5: the click is running work for this job for as long as the call lasts.
        await reportRunning(job, +1)
        let outcome = await runApproved(job: job, blocked: blocked, call: call, runId: runId)
        await reportRunning(job, -1)
        return outcome
    }

    /// `runApproved(runId:)` once the run and its job are known. Split out only so the running
    /// count brackets every exit below.
    private func runApproved(job: Job, blocked: JobRun, call: BlockedCall, runId: UUID) async -> ApprovalOutcome {
        if let refusal = await approvalRefusal(job: job, call: call, proposal: false) { return await refuse(refusal, for: job) }
        // The claim, before anything runs. Every refusal above is a decision about the call rather
        // than a dispatch of it, so none of them burns it.
        do {
            guard try ledger.markApproved(runId: runId, at: now()) else {
                return await refuse(Self.alreadyApprovedRefusal, for: job)
            }
        } catch {
            return await refuse(Self.ledgerRefusal(error), for: job)
        }
        // The claim stamped `acknowledgedAt`, so the run is no longer blocked: say so now, not
        // after a call that can take an hour, and not never on a refusal below (D6 decision 16).
        await refreshAttention()
        await withdrawCardBanner(runId)
        return await dispatchApproved(job: job, call: call, parentRunId: blocked.id).outcome
    }

    static let proposalsChangedRefusal = "the proposals changed after the item was shown, so this approval covers none of them"
    static let notProposalsItemRefusal = "that item holds no job's proposals"

    /// #1921 part 2: the owner approved a run's proposals in the Inbox. Each still pending runs, in the order proposed,
    /// as its own child run of the run that proposed it, with its frozen call: never anything read from the item's text,
    /// and never a model. A proposal declined before the tap stays unrun; one the checks refuse now is recorded as not
    /// run. Refused whole when the set differs from the one the item showed (`JobProposals.version`).
    func runProposals(itemId: String) async -> Result<[JobProposal], ApprovalRefusal> {
        guard let state else { return .failure(ApprovalRefusal(Self.runnerUnavailableRefusal)) }
        let store = await MainActor.run { state.store }
        let job: Job, all: [JobProposal], runId: UUID
        switch await proposalsPrecheck(itemId: itemId) {
        case .failure(let refusal):
            // Iris's dogfood review: a refusal found after the answer was recorded leaves no row "waiting for you" under
            // an answered item; each says why it didn't run.
            if let binding = (try? store.proposals.binding(itemId: itemId)) ?? nil {
                for p in (try? store.proposals.proposals(runId: binding.runId)) ?? [] where p.state == .pending
                    && (try? store.proposals.claim(id: p.id, at: now())) == true {
                    try? store.proposals.finish(id: p.id, ran: false, outcome: "Not run: \(refusal.reason).")
                }
                await MainActor.run { state.bumpInboxRevision() }
            }
            return .failure(refusal)
        case .success(let checked): (job, all, runId) = checked
        }
        await reportRunning(job, +1)
        for proposal in all where proposal.state == .pending {
            if let refusal = await approvalRefusal(job: job, call: proposal.call, proposal: true) {
                if (try? store.proposals.claim(id: proposal.id, at: now())) == true {
                    try? store.proposals.finish(id: proposal.id, ran: false, outcome: "Not run: \(refusal).")
                }
                continue
            }
            guard (try? store.proposals.claim(id: proposal.id, at: now())) == true else { continue }
            await MainActor.run { state.recordProposalDecision(proposal, approved: true) }
            // The owner's act: an `ask_peer` sends from this child run only (`IrisEngine.askPeer`).
            let result = await AskPeerTool.$ownerApprovedProposal.withValue(true) {
                await dispatchApproved(job: job, call: proposal.call, parentRunId: proposal.runId)
            }
            let ran: Bool
            if case .dispatched = result.outcome { ran = !result.failed } else { ran = false }
            try? store.proposals.finish(id: proposal.id, ran: ran, outcome: result.line ?? (ran ? "Done." : "Not run."))
        }
        await reportRunning(job, -1)
        await MainActor.run { state.bumpInboxRevision() }
        return .success((try? store.proposals.proposals(runId: runId)) ?? [])
    }

    /// Why a tap on `itemId`'s approve can't run its proposals, before anything is recorded, or its job, its set and its
    /// run when it can: the item holds a run's set, the set is the one it showed, and the job still exists (Iris's
    /// dogfood review: an approve on a deleted job's item said nothing and closed the item).
    func proposalsPrecheck(itemId: String) async -> Result<(Job, [JobProposal], UUID), ApprovalRefusal> {
        guard let state else { return .failure(ApprovalRefusal(Self.runnerUnavailableRefusal)) }
        let store = await MainActor.run { state.store }
        guard let binding = (try? store.proposals.binding(itemId: itemId)) ?? nil else {
            return .failure(ApprovalRefusal(Self.notProposalsItemRefusal))
        }
        let all = (try? store.proposals.proposals(runId: binding.runId)) ?? []
        guard !all.isEmpty, JobProposals.version(all) == binding.version else {
            return .failure(ApprovalRefusal(Self.proposalsChangedRefusal))
        }
        guard let job = (try? ledger.job(id: all[0].jobId)) ?? nil else {
            return .failure(ApprovalRefusal(Self.missingJobRefusal))
        }
        return .success((job, all, binding.runId))
    }

    /// #1921 part 2: declines every proposal still pending on the item, for "Decline all" or any answer but approve.
    func declineProposals(itemId: String) async {
        guard let state else { return }
        let store = await MainActor.run { state.store }
        guard let binding = (try? store.proposals.binding(itemId: itemId)) ?? nil else { return }
        for proposal in (try? store.proposals.proposals(runId: binding.runId)) ?? [] where proposal.state == .pending {
            if (try? store.proposals.decline(id: proposal.id, at: now())) == true {
                await MainActor.run { state.recordProposalDecision(proposal, approved: false) }
            }
        }
        await MainActor.run { state.bumpInboxRevision() }
    }

    /// Why an approved call may not run now, decided before its claim is spent, or nil when it may. A card's
    /// click and a proposal's approval (#1921 part 2) ask the same questions; only a proposal's outbound call is
    /// let through a read-only job's profile: no click widens what a read-only job's run can do, and the owner's
    /// yes runs one outbound call it proposed, as his own act.
    private func approvalRefusal(job: Job, call: BlockedCall, proposal: Bool) async -> String? {
        guard call.reason != .profile else { return Self.profileNotApprovableRefusal }
        guard let state, engine != nil else { return Self.runnerUnavailableRefusal }
        // R10, again — the card does not offer this one, and a stale card in an old transcript
        // still has a button that would try.
        let protectedTarget = await MainActor.run { state.permissions.isProtectedWrite(call) }
        if protectedTarget { return Self.protectedWriteRefusal }
        // Outside the grant (#282 §0.13), the same shape as R10: the card does not offer it, and
        // the claim below must not be spent on a call the executor can only refuse.
        if call.grantNearest != nil { return Self.outsideGrantRefusal }
        // R20: the profile is re-asked HERE, at click time, not inherited from the fire. Between
        // the run that was blocked and this click the user can have uninstalled the runtime or
        // turned sandboxing off, and the answer to "may this job do this?" changes with it. The
        // click authorises the command; it does not authorise dropping the isolation, and nothing
        // on the card would say the isolation had gone.
        let sandboxed = sandboxAvailable()
        // A `run_command` that came out of a background run is the container's or nobody's,
        // whatever the profile. `readOnly` says so because the host is where its containment ends;
        // `mutating` says so because the VM is what pays for its wider surface (R12).
        if call.toolName == "run_command", !sandboxed { return Self.sandboxUnavailableReason }
        if job.profile == .mutating, !sandboxed { return Self.sandboxUnavailableReason }
        if job.profile == .readOnly {
            // The same predicate the fire's dispatcher uses, asked again with today's answers: a
            // tool this build has since taken off the allowlist, or an MCP server that no longer
            // claims a tool is read-only, is refused now even though it was only an approval
            // denial then.
            let readOnlyMCP = JobProfile.isMCPTool(call.toolName)
                ? await MCPManager.shared.readOnlyToolNames() : []
            if JobProfile.readOnlyDenies(call.toolName, sandboxedRunCommand: sandboxed,
                                         readOnlyMCPTools: readOnlyMCP),
               !(proposal && JobProposals.isProposable(call.toolName, readOnlyMCPTools: readOnlyMCP)) {
                return Self.profileNotApprovableRefusal
            }
        }
        // §0.8 again, at click time: the grant is re-checked before the approval is spent.
        if let grant = job.effectiveGrant {
            if let drift = JobGrant.drift(grant) { return drift }
            if !grant.network, let detail = await checkIsolatedNetwork() {
                return Self.isolatedNetworkUnavailableReason(detail)
            }
        }
        return nil
    }

    /// Runs an approved call, its claim already won, as a child run of `parentRunId`: its own conversation and row,
    /// and a follow-up card. Returns the outcome, the result's first line, and whether it failed.
    private func dispatchApproved(job: Job, call: BlockedCall, parentRunId: UUID) async
        -> (outcome: ApprovalOutcome, line: String?, failed: Bool) {
        guard let state, let engine else { return (await refuse(Self.runnerUnavailableRefusal, for: job), nil, true) }
        let grant = job.effectiveGrant
        let startedAt = now()
        // Pinned to the container whenever the call could run a command: `openConversation`'s
        // profile rule alone would leave a `readOnly` job's approved `run_command` to fall through
        // to whatever the per-workspace default says, which is the host fallback R20 forbids.
        guard let conversationId = await openConversation(
            for: job, titled: "\(job.name) · approved \(call.toolName)",
            sandboxed: job.profile == .mutating || call.toolName == "run_command",
            grant: grant)
        else { return (await refuse(Self.runnerUnavailableRefusal, for: job), nil, true) }

        var approved = JobRun(jobId: job.id, jobName: job.name,
                              triggerKind: Self.approvalTriggerKind, startedAt: startedAt,
                              transcriptConversationId: conversationId)
        approved.parentRunId = parentRunId
        do {
            try ledger.begin(run: approved)
        } catch {
            print("[JobRunner] could not record the approved run for \(job.name): \(error)")
            await closeSession(conversationId, status: "not recorded")
            return (await refuse(Self.ledgerRefusal(error), for: job), nil, true)
        }
        await reportRowWritten()

        // Straight into the executor: `executeApprovedCall` runs the tool through the hook layer
        // and never enters `AppState.requestApproval`, so the approval is given by construction
        // rather than by a grant anyone has to remember to take back (#187 R21). The checks the
        // gate would have made are made instead by this function above and by the executor's own
        // R10/R13/R20 backstops.
        let result = if let approvedCallExecutor {
            await approvedCallExecutor(call, conversationId)
        } else {
            await engine.executeApprovedCall(call, conversationId: conversationId)
        }
        let finishedAt = now()
        await MainActor.run {
            // The transcript "View run" opens: what was run, and what came back.
            state.appendMessage(role: .system, content: Self.approvedCallLine(call), to: conversationId)
            state.appendMessage(role: .system, content: result, to: conversationId)
            // Anything the call was refused on the way (a nested ask, fail-closed like any other)
            // belongs to nothing once this run is over.
            _ = state.takeBackgroundDenials(for: conversationId)
        }

        let failed = Self.approvedCallFailed(result)
        let outcome = Self.firstLine(of: result)
        do {
            try ledger.finish(runId: approved.id, status: failed ? .failed : .completed,
                              outcome: outcome, failureReason: failed ? outcome : nil,
                              blockedTool: nil, tokens: TokenUsage(), finishedAt: finishedAt)
        } catch {
            print("[JobRunner] could not close the approved run for \(job.name): \(error)")
        }
        // No retry ladder: a person asked for this call once. If it failed, the answer is another
        // decision by them, not a schedule.
        let card = EventCard(runId: approved.id, jobId: job.id, jobName: job.name,
                             status: failed ? .failed : .completed, outcome: outcome,
                             blockedTool: nil, startedAt: startedAt, finishedAt: finishedAt,
                             totalTokens: 0, weightedTokens: 0, transcriptConversationId: conversationId,
                             network: grant?.network == true)
        await deliverThenClose(card, for: job, conversationId: conversationId, forStop: false)
        return (.dispatched(runId: approved.id), outcome, failed)
    }

    /// Says why a click did nothing, where the card the person clicked actually is — the job's
    /// destination conversation, or Activity when it has none (or when there is no job left to
    /// ask). Silence after a click reads as a broken button rather than a refused one, and a
    /// sentence in a conversation the user does not have open is the same silence.
    private func refuse(_ reason: String, for job: Job?) async -> ApprovalOutcome {
        guard let state else { return .refused(reason) }
        let destination = await destination(for: job)
        await MainActor.run {
            state.appendMessage(role: .system, content: Self.refusalNotice(reason), to: destination)
        }
        return .refused(reason)
    }

    /// The transcript line naming the call that was approved, so the hidden conversation reads as
    /// a record of an action rather than an unattributed result.
    static func approvedCallLine(_ call: BlockedCall) -> String {
        let detail = call.details
        let head = "Approved by you: `\(call.toolName)`"
        return detail.isEmpty ? head : "\(head) — \(detail)"
    }

    /// The first line of some text, trimmed and capped at 200 characters, or `nil` when there is
    /// nothing to show. The one spelling of "what a row and a card display", shared by the turn
    /// path (`outcome(from:)`, over the agent's last message) and the approved-call path (over the
    /// tool result) so the two cannot drift into different truncations.
    static func firstLine(of result: String) -> String? {
        let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let line = trimmed.split(separator: "\n", omittingEmptySubsequences: false).first.map(String.init)
            ?? trimmed
        return String(line.trimmingCharacters(in: .whitespaces).prefix(200))
    }

    /// Whether a tool result reads as a failure. There is no status channel out of the executor —
    /// every tool returns a string — so this matches the shapes the tools, the hook layer and the
    /// approval backstops actually produce, and anything unrecognised counts as a success.
    ///
    /// Deliberately NOT covered: a `run_command` that exited non-zero. `ToolExecutor.runCommand`
    /// discards `terminationStatus` and returns stdout plus a `Stderr:` block, so no caller in this
    /// harness can see an exit code — a failed `git push` therefore writes a `completed` row with
    /// its stderr as the outcome. That is a harness-wide blind spot rather than one this path
    /// invents, and the stderr is verbatim on the card and in the transcript, so what is wrong is
    /// the dot's colour and the row's status word, not what the person is told happened.
    static func approvedCallFailed(_ result: String) -> Bool {
        let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
        return ["Error", "Not run:", "System Hook blocked"].contains { trimmed.hasPrefix($0) }
    }

    // MARK: Retry and pause (#187 §4, "after a run")

    /// The ladder a failing job climbs: one minute, five, twenty-five. Long enough that a provider
    /// outage or a rate limit has a chance to clear between attempts, short enough that a job
    /// whose next scheduled fire is hours away still gets a second chance today.
    static let backoff: [TimeInterval] = [60, 300, 1_500]

    /// The pause reason the run after the last rung writes. Three failures in a row is not a
    /// transient failure any more, and a job that keeps failing keeps spending.
    static let retriesExhaustedReason = "failed 3 times; paused"

    /// What a finished run does to the job's schedule.
    enum RetryDecision: Equatable, Sendable {
        case none
        case retry(at: Date)
        case pause(reason: String)
    }

    /// Pure, so the whole ladder can be read at once. Only `failed` retries: `blockedOnApproval`
    /// needs a person (running it again would block again), `interrupted` was not the job's doing,
    /// and `completed` has nothing to try again — it is the caller that clears the ladder, because
    /// "no change" and "reset to zero" are the same decision here.
    ///
    /// A watch fire does not retry either, whatever its policy says. Its input is the paths the
    /// filesystem handed it, and a retry minutes later would re-run the prompt without them — a
    /// different run wearing the same name. The next save re-runs it with real paths, which is the
    /// retry a watch actually has.
    static func retryDecision(status: JobRun.Status, attempt: Int, retryEnabled: Bool,
                              watcherFire: Bool, now: Date) -> RetryDecision {
        guard status == .failed, retryEnabled, !watcherFire else { return .none }
        guard attempt < backoff.count else { return .pause(reason: retriesExhaustedReason) }
        return .retry(at: now.addingTimeInterval(backoff[attempt]))
    }

    /// Writes the decision to the job row. The next fire is moved to the retry instant rather than
    /// left on the cadence: a job on a daily schedule that failed at 09:00 should try again at
    /// 09:01, and the scheduler recomputes the ordinary cadence from the run after it.
    private func apply(_ decision: RetryDecision, job: Job, status: JobRun.Status) async {
        do {
            switch decision {
            case .none:
                // A run that finally worked is off the ladder. Read back rather than reusing the
                // snapshot's `nextFireAt`: the scheduler advanced the cadence before this fire.
                guard status == .completed, job.retryAttempt > 0 else { return }
                let stored = try ledger.job(id: job.id)
                try ledger.setRetry(jobId: job.id, attempt: 0, nextFireAt: stored?.nextFireAt)
            case .retry(let at):
                try ledger.setRetry(jobId: job.id, attempt: job.retryAttempt + 1, nextFireAt: at)
            case .pause(let reason):
                // The attempt count is left where it is: `/jobs resume` clears both, and until
                // then the table can say how the job got here. An owner's pause set mid-run
                // stands (`pauseUnlessOwnerPaused`).
                try ledger.pauseUnlessOwnerPaused(jobId: job.id, reason: reason)
            }
        } catch {
            print("[JobRunner] could not record the retry state of \(job.name): \(error)")
        }
    }

    /// The card's one line, with what happens next on the end of it. A run that is going to be
    /// tried again and one that has given up look identical otherwise, and the difference is the
    /// whole question a person reading the card is asking.
    static func cardOutcome(_ base: String?, retry: RetryDecision, now: Date) -> String? {
        switch retry {
        case .none:
            return base
        case .retry(let at):
            return join(base, "retrying in \(retryDelayText(at.timeIntervalSince(now)))")
        case .pause(let reason):
            return join(base, reason)
        }
    }

    private static func join(_ base: String?, _ tail: String) -> String {
        guard let base, !base.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return tail }
        return base + " — " + tail
    }

    /// One unit, the way the next-fire column reads: "1 m", "25 m", "2 h".
    static func retryDelayText(_ seconds: TimeInterval) -> String {
        if seconds < 60 { return "\(max(0, Int(seconds.rounded()))) s" }
        if seconds < 3_600 { return "\(Int((seconds / 60).rounded())) m" }
        return "\(Int((seconds / 3_600).rounded())) h"
    }

    /// The run's own hidden conversation, registered in the activity strip. Titled by the caller: an
    /// ordinary fire is named for when it started, an approved call for what it runs. `nil` when
    /// the app state has been released — there is nothing to run a turn against, and no row has been
    /// written yet, so the fire is simply dropped.
    private func openConversation(for job: Job, titled title: String,
                                  sandboxed: Bool, grant: JobGrant?) async -> UUID? {
        guard let state else { return nil }
        return await MainActor.run { () -> UUID in
            let id = state.createNewConversation(isBackground: true, title: title)
            // What the turn is allowed to do: the tool-list builder narrows a `readOnly` run's
            // declarations by this, and the dispatcher fails closed on what it still gets asked
            // for (§4). Stamped for both profiles — nil means "not a job run at all", which is
            // the unnarrowed surface.
            state.setJobProfile(for: id, job.profile)
            // #920 slice 1b: which job this run is, so an inbox item it raises belongs to the job
            // (`job:<id>`) and a scheduled or polled run is offered the inbox tools.
            state.setJobRunStamp(for: id, .init(jobId: job.id, isWatch: job.trigger.kind == Trigger.fsEventKind))
            // #974 Task 12 (C8): the run keeps the binding its job was created under, so the turn
            // is confined the way the creating session was and never reset to the owner.
            if let idx = state.conversations.firstIndex(where: { $0.id == id }) {
                state.conversations[idx].accessProfileId = job.accessProfileId
            }
            // §0.6, §2: the first read-write mount is the run's working directory — it feeds `-w`,
            // relative paths in `write_file`, the AGENTS.md loader and the per-workspace sandbox
            // file — and the grant itself is what the approval gate and the executor read.
            if let grant {
                if let workingDirectory = grant.workingDirectory { state.setWorkspace(for: id, path: workingDirectory) }
                state.setSandboxGrant(for: id, grant)
            }
            // #812: the person's exemptions for this job, which the outbound gate reads here (and
            // from a subagent the run delegates to, through its parent link).
            if !job.policy.outboundExemptions.isEmpty {
                state.setJobOutboundExemptions(for: id, job.policy.outboundExemptions)
            }
            // An ordinary `.mutating` fire asks for a container, and so does any approved call
            // that could run a command (R20). `.readOnly` otherwise leaves the field nil
            // deliberately: nil means "fall through to the per-workspace/global default", which is
            // not the same as pinning this run to the host (§9).
            if sandboxed, let idx = state.conversations.firstIndex(where: { $0.id == id }) {
                state.conversations[idx].mainAgentSandbox = .sandboxed
            }
            // The strip is the only place a run in flight is visible at all, since the
            // conversation itself is hidden. owner stays nil (#986): a job has no interactive
            // parent, so it is scoped out of every focused session's strip by design — it
            // surfaces only in the global #988 view.
            state.registerSubagent(id: id, role: "job:\(job.name)", kind: .job, owner: nil)
            return id
        }
    }

    /// What the finished turn left behind. `nil` when the app state went away while it ran.
    private struct TurnResult {
        let messages: [ChatMessage]
        let denials: [BlockedCall]
        let tokens: TokenUsage
        /// What the run proposed instead of sending (#1921 part 2): taken before the denials' drain, which drops it.
        var proposals = RunProposals()
    }

    private func readTurn(conversationId: UUID) async -> TurnResult? {
        guard let state else { return nil }
        return await MainActor.run { () -> TurnResult in
            let conversation = state.conversations.first(where: { $0.id == conversationId })
            // Read before the drain below, which is where the run stops being charged for its
            // subagents (#313): what they spent up to here is the run's; anything after is not.
            let tokens = state.runUsage(for: conversationId)
            // Taken, not read: the denials belong to this run, and leaving them behind would mark
            // the next run in the same conversation blocked too (there is no next run in the same
            // conversation today, but the drain is what guarantees that).
            let proposals = state.takeBackgroundProposals(for: conversationId)
            return TurnResult(messages: conversation?.messages ?? [],
                              denials: state.takeBackgroundDenials(for: conversationId),
                              tokens: tokens, proposals: proposals)
        }
    }

    /// The failure reason a `mutating` fire with nowhere to run writes. Read back by `/jobs`.
    static let sandboxUnavailableReason = "sandbox unavailable"
    /// A granted fire whose source moved, or is no longer a directory (§0.8). Read back by `/jobs`.
    static func grantSourceUnavailableReason(_ path: String) -> String { JobGrant.sourceUnavailableReason(path) }
    /// A `network: false` fire whose host-only network could not be created (§0.7).
    static func isolatedNetworkUnavailableReason(_ detail: String) -> String { "isolated network unavailable: \(detail)" }

    /// §0.7's network check, self-healing once (#293). A granted `network: false` run with the
    /// container system stopped used to fail here, at the listing, never reaching the self-start
    /// a stopped-system `createFailed` already gets — so the first fire after a reboot always
    /// failed. A failure whose detail reads like the system not running gets exactly one
    /// `container system start` and a retry; any other failure (permissions, a malformed network
    /// name, …) fails closed with no start attempted, per spec §0.7.
    private func checkIsolatedNetwork() async -> String? {
        guard let detail = await ensureIsolatedNetwork() else { return nil }
        // No `container system start` for a run a CLI stop is ending (#463): it can take seconds.
        guard stop?.requestedReason == nil else { return detail }
        guard ToolExecutor.sandboxSetupHint(for: detail) != nil, await startContainerSystem() else { return detail }
        return await ensureIsolatedNetwork()
    }

    /// Closes a run that never started its turn, as a failure: the row, the retry ladder and the
    /// card, exactly as the tail of `run` would have written them, minus everything that only a
    /// finished turn has (an outcome, a token count, a blocked call). Separate from
    /// `closeInterrupted`, which is not a failure and never retries.
    private func closeFailed(run: JobRun, job: Job, origin: FireOrigin, conversationId: UUID,
                             reason: String, at finishedAt: Date, note: String? = nil) async {
        if let state {
            await MainActor.run { _ = state.takeBackgroundDenials(for: conversationId) }
        }
        do {
            try ledger.finish(runId: run.id, status: .failed, outcome: nil, failureReason: reason,
                              blockedTool: nil, tokens: TokenUsage(), finishedAt: finishedAt)
        } catch {
            print("[JobRunner] could not close the refused run for \(job.name): \(error)")
        }
        let retry = Self.retryDecision(status: .failed, attempt: job.retryAttempt,
                                       retryEnabled: job.policy.retry,
                                       watcherFire: Self.isPathDriven(origin: origin, job: job),
                                       now: finishedAt)
        await apply(retry, job: job, status: .failed)
        // L1, same rule as `run` and `runApproved`: a grant on a read-only row is inert.
        let grant = job.effectiveGrant
        let card = EventCard(runId: run.id, jobId: job.id, jobName: job.name, status: .failed,
                             outcome: Self.cardOutcome(reason, retry: retry, now: finishedAt),
                             blockedTool: nil,
                             startedAt: run.startedAt, finishedAt: finishedAt, totalTokens: 0,
                             weightedTokens: 0,
                             transcriptConversationId: conversationId, catchUpNote: note,
                             network: grant?.network == true,
                             watchSummary: run.watchSummary)
        await deliverThenClose(card, for: job, conversationId: conversationId, forStop: false)
    }

    /// #463: closes a run a CLI stop ended before its turn started, and says whether it did. The
    /// row is `interrupted` with the stop's reason and the card is delivered, as for a stop
    /// mid-turn. Never retried: a stop is not a failure.
    private func closedForStop(run: JobRun, job: Job, conversationId: UUID, note: String?) async -> Bool {
        guard let reason = stop?.requestedReason else { return false }
        let finishedAt = now()
        if let state {
            await MainActor.run { _ = state.takeBackgroundDenials(for: conversationId) }
        }
        do {
            try ledger.finish(runId: run.id, status: .interrupted, outcome: nil, failureReason: reason,
                              blockedTool: nil, tokens: TokenUsage(), finishedAt: finishedAt)
        } catch {
            print("[JobRunner] could not close the stopped run for \(job.name): \(error)")
        }
        let grant = job.effectiveGrant
        let card = EventCard(runId: run.id, jobId: job.id, jobName: job.name, status: .interrupted,
                             outcome: reason, blockedTool: nil,
                             startedAt: run.startedAt, finishedAt: finishedAt, totalTokens: 0,
                             weightedTokens: 0,
                             transcriptConversationId: conversationId, catchUpNote: note,
                             network: grant?.network == true,
                             watchSummary: run.watchSummary)
        await deliverThenClose(card, for: job, conversationId: conversationId, forStop: true)
        return true
    }

    /// Closes a run whose app state disappeared under it: the same shape as the sweep at the next
    /// launch, because it is the same situation — nothing will ever finish this turn. No card:
    /// there is nowhere to deliver one to.
    private func closeInterrupted(run: JobRun, conversationId: UUID, at: Date,
                                  reason: String = JobRunner.releasedReason) async {
        // The normal path drains through `readTurn`; this one has to drain too, or a denial (and
        // the descendant links behind it) outlives the run that caused it in `AppState`.
        if let state {
            await MainActor.run { _ = state.takeBackgroundDenials(for: conversationId) }
        }
        do {
            try ledger.finish(runId: run.id, status: .interrupted, outcome: nil,
                              failureReason: reason, blockedTool: nil,
                              tokens: TokenUsage(), finishedAt: at)
        } catch {
            print("[JobRunner] could not close the released run for \(run.jobName): \(error)")
        }
        await closeSessionForStop(conversationId, status: "interrupted")
    }

    /// `closeSession`, bounded by `stop.teardown` once a stop is asked for, whoever won the run's
    /// ending and whenever the stop lands: a SIGINT after the turn or the deadline claimed it
    /// still answers `.runWillStop`, and the CLI waits on this. A container stop and delete can
    /// each take 60 s; what this leaves, the CLI's settle deletes by name (Task 14).
    private func closeSessionForStop(_ conversationId: UUID, status: String) async {
        guard let stop else { return await closeSession(conversationId, status: status) }
        let close = Task { await self.closeSession(conversationId, status: status) }
        // The close races the stop. A stop already asked for (`stoppedBy`, or one that lost the
        // claim) wins at once; one that lands mid-close bounds the rest of it. This is the only
        // waiter: the stop claims the run's ending without one (#615).
        let stopWait = Task { await stop.wait() }
        let first = FirstBool()
        let closedFirst = await withCheckedContinuation { continuation in
            first.install(continuation)
            Task { await close.value; first.resolve(true) }
            Task { if await stopWait.value != nil { first.resolve(false) } }
        }
        stopWait.cancel()
        if !closedFirst { _ = await Self.returnsWithin(stop.teardown) { await close.value } }
    }

    private func closeSession(_ conversationId: UUID, status: String) async {
        // The strip and the card flip first: a slow `container rm` must not hold up either one
        // just because the two happen to be closing together.
        if let state {
            await MainActor.run { state.finishRun(id: conversationId, status: status) }
        }
        // The run's container goes with the run (§2): before this, a job's container stood until
        // the idle reaper or the next launch's sweep, holding its mounts open the whole time. A
        // close, not an end: the run's conversation never gets another container (#292).
        // Its delegates' containers hold the same grant mounts, so they go too (#291): every
        // subagent and evaluator under the run, grandchildren included, stopped first so none is
        // left mid-turn against a closed session.
        var delegates: [UUID] = []
        await beforeDelegateWalk?(conversationId)
        if let state {
            delegates = await MainActor.run {
                state.stopDelegates(under: conversationId, reason: SubagentManager.runEndedReason)
            }
        }
        for id in [conversationId] + delegates { await endSandboxSession(id) }
    }

    /// The card, then the session's teardown (#511). A teardown is a container stop and delete,
    /// up to the stop's bound, and a CLI's exit-now can land during it: delivered after, the card
    /// was lost while the row already said how the run ended. In a CLI run (the only one with a
    /// `stop`) the card is saved here too, since the CLI's own flush comes after the teardown.
    private func deliverThenClose(_ card: EventCard, for job: Job, conversationId: UUID, forStop: Bool) async {
        _ = await deliverAndSave(card, for: job)
        await close(conversationId, status: card.statusText, forStop: forStop)
    }

    /// Delivers the card and, in a CLI run, saves it now. Returns where it went.
    private func deliverAndSave(_ card: EventCard, for job: Job) async -> UUID {
        let destination = await deliver(card, for: job)
        if stop != nil, let state { await MainActor.run { state.flushSave() } }
        return destination
    }

    private func close(_ conversationId: UUID, status: String, forStop: Bool) async {
        if forStop {
            await closeSessionForStop(conversationId, status: status)
        } else {
            await closeSession(conversationId, status: status)
        }
    }

    @discardableResult
    private func deliver(_ card: EventCard, for job: Job) async -> UUID {
        let destination = await destination(for: job)
        guard let state else { return destination }
        // #650: every card of a job that runs a reviewed script says who approved it, here once
        // rather than at each of the sites that build one.
        var card = card
        if card.scriptApproval == nil { card.scriptApproval = ScriptJobs.approvalLine(for: job) }
        await state.deliverEvent(card, to: destination)
        return destination
    }

    /// Rewrites a delivered card as `updated`, the same card with Vibecop's verdict on it (#521).
    /// Skipped when the run was approved or dismissed while the verdict was taken: the card the
    /// person acted on stays the card they saw. A click is recorded on the main actor as it lands
    /// (`runsActedOn`), before its ledger write, which is the runner's or a detached task's and can
    /// come later; `acknowledgedAt` covers `/jobs ack` and another process. Skipped too when the
    /// card is no longer in the transcript exactly as delivered. The check and the write are one
    /// main-actor step, so no click can land between them. Only the transcript holds the
    /// card: the model's history got `historyLine`, which carries no verdict.
    private func attachVerdict(to delivered: EventCard, as updated: EventCard, in destination: UUID) async {
        guard let state, updated.vibecopVerdict != nil else { return }
        let before = delivered.encodedContent()
        let after = updated.encodedContent()
        let ledger = self.ledger
        let runId = delivered.runId
        let written = await MainActor.run { () -> Bool in
            guard let message = state.conversations.first(where: { $0.id == destination })?
                    .messages.last(where: { $0.role == .event && $0.content == before }),
                  !state.runsActedOn.contains(runId),
                  let run = try? ledger.run(id: runId), run.acknowledgedAt == nil else { return false }
            state.updateMessageContent(id: message.id, content: after, in: destination, persist: true)
            return true
        }
        if written, stop != nil { await MainActor.run { state.flushSave() } }
    }

    /// Where a job's news goes: `AppState.cardDestination(for:)`, the rule the status item's
    /// `revealCard` looks by too. Shared by the card and by a refused "Approve and run", because
    /// the sentence explaining a click has to land where the card the person clicked is — anywhere
    /// else is silence with extra steps. Nothing sets a destination today (every job is created
    /// with nil), so the rule guards the field rather than a live path.
    private func destination(for job: Job?) async -> UUID {
        guard let state else { return UUID() }
        return await MainActor.run { state.cardDestination(for: job) }
    }

    /// The job's prompt, plus the paths that woke it when a watch did — and what became of them.
    ///
    /// The job's own prompt is trusted — the user (or the agent on their behalf) wrote it. The
    /// paths are not: a filename is chosen by whoever can write into the watched directory, and
    /// D1 put every fire through `handleSystemEvent`, which sanitized it. So each path goes
    /// through the structural pass and the whole block through the tiered guard, arriving wrapped
    /// in `<untrusted_context>` after the instructions rather than concatenated into them.
    ///
    /// The cap is applied **before** the guard (#187 deliverable 4, §2): at most
    /// `WatchCoordinator.maxDeliveredPaths` paths plus one line of arithmetic, so a build dropping
    /// ten thousand files into a watched directory costs the classifier a bounded block rather
    /// than an unbounded one. `delivered` and `pathsWithheld` are what the run row and the card
    /// report — a guard that blocked the block used to be silent, which left a run that got no
    /// paths looking exactly like a run whose burst had none.
    static func buildPrompt(job: Job, changedPaths: [String], gateOutput: String? = nil,
                            protectionEnabled: Bool? = nil) async -> PromptBuild {
        var prompt = job.prompt
        var delivered = 0
        var pathsWithheld = false
        if !changedPaths.isEmpty {
            let sorted = changedPaths.sorted()
            let shown = sorted.prefix(WatchCoordinator.maxDeliveredPaths)
            var block = "Changed paths:\n" + shown
                .map { "- " + $0 }
                .joined(separator: "\n")
            let withheld = sorted.count - shown.count
            if withheld > 0 { block += "\nand \(withheld) more changed paths" }
            let outcome = await InjectionGuard.classifyUntrusted(block, contextTag: "fs_event_paths",
                                                        maxTier: .tier3_canary,
                                                        protectionEnabled: protectionEnabled)
            if case .passed = outcome { delivered = shown.count } else { pathsWithheld = true }
            prompt += "\n\n" + InjectionGuard.wrapped(outcome, contextTag: "fs_event_paths")
        }
        // A gate script's output is the least trusted thing in a run: model-written code read
        // whatever it was pointed at and printed it. Same treatment as the paths, under its own
        // tag (§7).
        if let gateOutput, !gateOutput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            prompt += "\n\n" + (await InjectionGuard.sanitize(gateOutput,
                                                              contextTag: "gate_output",
                                                              maxTier: .tier3_canary,
                                                              protectionEnabled: protectionEnabled))
        }
        return PromptBuild(text: prompt, delivered: delivered, pathsWithheld: pathsWithheld)
    }

    /// The text alone. Test-only since deliverable 4: `run` takes the whole build, because it has
    /// a summary to fill in, so the four remaining call sites are all in `Tests/`. Kept because
    /// the tests that assert on the prompt's shape have no use for the figures, and pinned against
    /// the build it wraps by `JobRunnerTests.promptCapsAtAHundredPaths`.
    static func prompt(job: Job, changedPaths: [String], gateOutput: String? = nil,
                       protectionEnabled: Bool? = nil) async -> String {
        await buildPrompt(job: job, changedPaths: changedPaths, gateOutput: gateOutput,
                          protectionEnabled: protectionEnabled).text
    }

    /// The first line of the last thing the agent said, capped at 200 characters — the one line a
    /// card and `/jobs` show. `nil` when the run said nothing at all, which `status` treats as a
    /// failure: an empty bubble is no more of a reply than no bubble, so both land here.
    static func outcome(from messages: [ChatMessage]) -> String? {
        guard let last = messages.last(where: { $0.role == .agent }) else { return nil }
        return firstLine(of: last.content)
    }

    /// Fail-closed precedence (§6.2). A denial outranks everything: it is the one outcome a person
    /// can do something about, and it is the reason the run stopped short even if the turn also
    /// errored on its way out. An `[LLM_ERROR]` outranks a soft stop for the same reason — it says
    /// what actually broke, where a soft stop only says the loop was cut off. Last, a turn that
    /// reached the end with nothing said is a failure too: a hook that blocked the turn, a
    /// cancelled engine or a conversation deleted mid-run all land here, and reporting any of them
    /// as `completed` would put a green card on a run that did nothing.
    static func status(messages: [ChatMessage], denials: [BlockedCall], softStopped: Bool) -> JobRun.Status {
        if !denials.isEmpty { return .blockedOnApproval }
        if llmErrorHeadline(in: messages) != nil { return .failed }
        if softStopped { return .failed }
        if outcome(from: messages) == nil { return .failed }
        return .completed
    }

    /// The headline of the last failed model call in the transcript. An `[LLM_ERROR]` is a
    /// `.system` message holding encoded JSON, NOT something the agent said — scanning `.agent`
    /// text for it would find nothing.
    ///
    /// A cut reply's pill counts only when nothing was said after it: a goal job whose early turn
    /// was cut and whose later turn finished is decided by its final round, not its first.
    static func llmErrorHeadline(in messages: [ChatMessage]) -> String? {
        let lastAgent = messages.lastIndex { $0.role == .agent }
        for index in messages.indices.reversed() where messages[index].role == .system {
            guard let display = LLMErrorMessage.parse(messages[index].content) else { continue }
            let cut = display.headline.contains(IrisEngine.truncationMarker)
            if cut, let lastAgent, lastAgent > index { continue }
            return display.headline
        }
        return nil
    }

    /// Whether the turn was cut short rather than ending on its own: the loop detector, a
    /// blocked-result run, or an exhausted per-run budget. The signal is the `.system` line the
    /// engine posts, matched on its shared marker rather than on a copy of the sentence — and on
    /// either marker, because the budget stop deliberately does not claim to be summarizing
    /// (`IrisEngine.budgetStopMarker`).
    static func softStopped(in messages: [ChatMessage]) -> Bool {
        softStopLine(in: messages) != nil
    }

    private static func softStopLine(in messages: [ChatMessage]) -> String? {
        messages.last {
            $0.role == .system
                && ($0.content.contains(IrisEngine.softStopMarker)
                    || $0.content.contains(IrisEngine.budgetStopMarker))
        }?.content
    }

    /// The budget a stop line names, if that is what stopped the turn. The reason on its own, not
    /// the whole line: the row and the card say "budget: weighted tokens exceeded — retrying in 1 m", and
    /// the origin prefix and the marker sentence are for the person reading the transcript.
    static func budgetStopReason(in messages: [ChatMessage]) -> String? {
        guard let line = softStopLine(in: messages), line.contains(IrisEngine.budgetStopMarker)
        else { return nil }
        return [TurnBudget.weightedTokensExceeded, TurnBudget.legacyTokensExceeded, TurnBudget.timeExceeded]
            .first { line.contains($0) }
    }

    /// What the row records about why a run did not simply complete — and, when the run left no
    /// reply to show, what the card prints in its place.
    static func failureReason(status: JobRun.Status, messages: [ChatMessage],
                              blockedTool: String?,
                              blockedReason: BlockedCall.Reason = .approval,
                              blockedNearest: String? = nil) -> String? {
        switch status {
        case .blockedOnApproval:
            let tool = blockedTool ?? "a gated tool"
            // The two reasons read differently on purpose: one is waiting for a person, the other
            // is waiting for a job that was never created to be able to do this at all. A denial
            // inside a granted run also says where the grant is (#282 §5).
            return blockedReason == .profile
                ? "not available to a read-only job: \(tool)"
                : "needs approval: \(tool)" + (blockedNearest.map { " outside the grant (nearest: \($0))" } ?? "")
        case .failed:
            return llmErrorHeadline(in: messages) ?? budgetStopReason(in: messages)
                ?? softStopLine(in: messages) ?? noReplyReason
        case .running, .completed, .interrupted:
            return nil
        }
    }

    /// The row an overlap skip writes: a run that started and ended in the same instant, with no
    /// transcript, because no turn ever happened. `interrupted` rather than `failed` — nothing
    /// went wrong, the previous copy was simply still going, and `failed` would put it in front of
    /// a person as something to fix.
    static func recordSkip(job: Job, ledger: JobLedger, triggerKind: String, now: Date,
                           note: String? = nil) throws {
        _ = try recordStillborn(job: job, ledger: ledger, reason: skipReason,
                                triggerKind: triggerKind, now: now, note: note)
    }

    /// A run that never happened, recorded so `/jobs` can show why: begun and finished at the same
    /// instant, `interrupted`, no transcript, no tokens. Every admission branch that refuses a
    /// fire and owes the user an explanation writes one — the overlap skip, both pauses and an
    /// unreadable ledger.
    ///
    /// `triggerKind` is the *fire's*, not `job.trigger.kind`: what was refused was a hand-started
    /// fire or a held one, and a row saying "fsEvent" because that is how the job is configured
    /// describes a fire that never happened.
    /// `note` is the scheduler's catch-up count (§5, R44), folded into the reason this row already
    /// carries. These rows have no card — an overlap skip and an unreadable ledger are not things
    /// to interrupt anybody with — so the row is the only place the count can be told, and
    /// `/jobs` shows it there.
    @discardableResult
    static func recordStillborn(job: Job, ledger: JobLedger, reason: String, triggerKind: String,
                                now: Date, note: String? = nil) throws -> JobRun {
        let run = JobRun(jobId: job.id, jobName: job.name, triggerKind: triggerKind,
                         startedAt: now, status: .interrupted)
        try ledger.begin(run: run)
        try ledger.finish(runId: run.id, status: .interrupted, outcome: nil,
                          failureReason: withNote(reason, note), blockedTool: nil,
                          tokens: TokenUsage(), finishedAt: now)
        return run
    }
}

/// The run row's own meter: what the turn has spent, written after every model round while the run
/// is still open (#187 §4). Failures are logged and dropped — a ledger that cannot take a progress
/// figure is not a reason to stop a turn that is working, and `finish` writes the total again at
/// the end.
private struct LedgerUsageSink: TurnUsageSink {
    let ledger: JobLedger
    let runId: UUID
    let jobName: String

    func record(_ tokens: TokenUsage) async {
        do {
            try ledger.recordUsage(runId: runId, tokens: tokens)
        } catch {
            print("[JobRunner] could not record the spend of \(jobName): \(error)")
        }
    }
}

/// Which of the racers (the turn, the deadline, a CLI stop) gets to say how a run ended, and the
/// one place the run waits to hear it. The racers are concurrent by construction, so the decision
/// is a single claim rather than a flag: the winner owns it, and the losers do nothing at all. The
/// claim is one locked check-and-set, because "read it, then decide" across a suspension is the
/// race this replaces.
final class DeadlineFlag: @unchecked Sendable {
    /// How a run ended: its turn came back, its deadline arrived, or a CLI stop took it (#463).
    enum Ending: Equatable, Sendable {
        case turn
        case deadline
        case signal(String)
    }

    /// A lock rather than an actor (#603): the deadline claims from a dispatch queue, and an actor
    /// hop would put the claim back on the cooperative pool the deadline has to stay off.
    private let lock = NSLock()
    private var ending: Ending?
    /// `run()`, parked in `wait()`. One at a time, by construction: a run has one waiter.
    private var waiter: CheckedContinuation<Ending, Never>?

    /// `true` for exactly one caller, ever. Resumes the waiter outside the lock.
    @discardableResult
    func claim(_ how: Ending) -> Bool {
        let (won, waiter): (Bool, CheckedContinuation<Ending, Never>?) = lock.withLock {
            guard ending == nil else { return (false, nil) }
            ending = how
            defer { self.waiter = nil }
            return (true, self.waiter)
        }
        waiter?.resume(returning: how)
        return won
    }

    /// Returns as soon as any racer has claimed the ending. This is what lets the deadline or a
    /// stop win the *wait* and not only the claim: a turn parked somewhere that never checks
    /// cancellation is left behind rather than kept waited on.
    func wait() async -> Ending {
        await withCheckedContinuation { continuation in
            let ready: Ending? = lock.withLock {
                if let ending { return ending }
                // One waiter, and enforced where it is relied on: a second would overwrite the
                // first continuation, which is never resumed again — a silent permanent hang.
                precondition(waiter == nil, "DeadlineFlag has one waiter: the run that owns the ending")
                waiter = continuation
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }
}

/// A job run's hard deadline (#603), timed on a dispatch queue so a held cooperative pool cannot
/// hold it (invariant 4, #372). Calls `fire` once, on its own queue, the first time `clock` reads
/// at or past `deadline`, unless `cancel()` came first.
///
/// `deadline` is on `clock`, uptime in the app, which pauses while the Mac sleeps as the dispatch
/// timer does (#608), so time asleep is not counted. Sliced, and `clock` re-read every slice, so a
/// test's injected clock can move the deadline without a real wait.
final class RunDeadlineWatchdog: @unchecked Sendable {
    private let queue = DispatchQueue(label: "iris.job-run.deadline")
    private let lock = NSLock()
    private let deadline: Double
    private let slice: TimeInterval
    private let clock: UptimeClock
    private let fire: @Sendable () -> Void
    private var timer: DispatchSourceTimer?
    private var done = false

    init(deadline: Double, slice: TimeInterval, clock: UptimeClock,
         fire: @escaping @Sendable () -> Void) {
        self.deadline = deadline
        self.slice = slice
        self.clock = clock
        self.fire = fire
        queue.async { self.check() }
    }

    /// The run ended first. A check already running finishes, but `fire` is never called after
    /// this returns unless it had already begun.
    func cancel() {
        let pending: DispatchSourceTimer? = lock.withLock {
            done = true
            defer { timer = nil }
            return timer
        }
        pending?.cancel()
    }

    private func check() {
        guard !lock.withLock({ done }) else { return }
        let remaining = deadline - clock.now()
        if remaining <= 0 {
            let first = lock.withLock { () -> Bool in
                guard !done else { return false }
                done = true
                timer = nil
                return true
            }
            if first { fire() }
            return
        }
        let next = DispatchSource.makeTimerSource(queue: queue)
        next.schedule(deadline: .now() + min(remaining, slice))
        // Strong on purpose: the armed timer keeps the watchdog alive, so it fires even if its
        // owner lets go early. The cycle ends when the deadline fires or `cancel()` drops the timer.
        next.setEventHandler { self.check() }
        let armed = lock.withLock { () -> Bool in
            guard !done else { return false }
            timer = next
            return true
        }
        // Cancelled in between: a never-activated source must not be released, so it is
        // cancelled and activated, which runs no handler.
        if !armed { next.cancel() }
        next.resume()
    }
}

extension JobRunner {
    /// Whether `operation` came back within `seconds`. Timed on a dispatch queue (invariant 4);
    /// the operation is never awaited past the bound, since it may never come back.
    static func returnsWithin(_ seconds: TimeInterval,
                              _ operation: @escaping @Sendable () async -> Void) async -> Bool {
        await returns(by: .now() + seconds, operation)
    }

    /// Whether `operation` came back by `deadline`, which may already have passed: then the
    /// answer is false unless the operation is already done. Timed on a dispatch queue.
    static func returns(by deadline: DispatchTime,
                        _ operation: @escaping @Sendable () async -> Void) async -> Bool {
        let first = FirstBool()
        return await withCheckedContinuation { continuation in
            first.install(continuation)
            Task { await operation(); first.resolve(true) }
            // A queue of its own, as `BlockingSpawn.detached` uses: `.global()` does not overcommit.
            DispatchQueue(label: "iris.jobrunner.bound").asyncAfter(deadline: deadline) { first.resolve(false) }
        }
    }
}

/// One answer, from whichever side gets there first.
private final class FirstBool: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?
    private var answered = false

    func install(_ continuation: CheckedContinuation<Bool, Never>) { lock.withLock { self.continuation = continuation } }

    func resolve(_ value: Bool) {
        let waiting: CheckedContinuation<Bool, Never>? = lock.withLock {
            guard !answered else { return nil }
            answered = true
            let c = continuation
            continuation = nil
            return c
        }
        waiting?.resume(returning: value)
    }
}

/// The caller's own answer from `JobRunner.fire`, reported as soon as it is final (D6 decision 13).
/// `holdGeneration` is set when the answer is `.queued`: the hold the fire joined, which the held
/// run reports again when it begins, so the URL handler knows which links it stood in for.
struct FireDecision: Equatable, Sendable {
    let admission: JobRunner.Admission?
    let holdGeneration: Int?
}

/// One fire's passes, as `JobRunner.fire` walks them: reports each pass's answer once, the
/// caller's to `onDecided` and a held pass carrying a URL fire to `onHeldURLDecided`. Used only
/// on the runner's actor; `take` hands back what to await, so nothing non-Sendable crosses.
final class PassReport {
    private let jobId: UUID
    private let onDecided: (@Sendable (FireDecision) async -> Void)?
    private let onHeldURLDecided: @Sendable (UUID, Int) async -> Void
    private var isCaller = true
    private var carriesURL = false
    private var generation: Int?
    private var queuedGeneration: Int?
    private var done = false

    init(jobId: UUID, onDecided: (@Sendable (FireDecision) async -> Void)?,
         onHeldURLDecided: @escaping @Sendable (UUID, Int) async -> Void) {
        self.jobId = jobId
        self.onDecided = onDecided
        self.onHeldURLDecided = onHeldURLDecided
    }

    func begin(origin: FireOrigin, isCaller: Bool, generation: Int?) {
        self.isCaller = isCaller
        carriesURL = origin.carriesURL
        self.generation = generation
        queuedGeneration = nil
        done = false
    }

    /// The pass was held again. The caller hears which hold it joined; a held pass reports
    /// nothing, because the URL fires it stood in for are waiting in that new hold.
    func reheld(generation: Int) {
        if isCaller { queuedGeneration = generation } else { done = true }
    }

    func take(_ admission: JobRunner.Admission?) -> (@Sendable () async -> Void)? {
        guard !done else { return nil }
        done = true
        if isCaller {
            guard let onDecided else { return nil }
            let decision = FireDecision(admission: admission, holdGeneration: queuedGeneration)
            return { await onDecided(decision) }
        }
        guard carriesURL, let generation else { return nil }
        let hook = onHeldURLDecided, jobId = self.jobId
        return { await hook(jobId, generation) }
    }
}

/// What woke a job, carried whole through `fire`'s loop (§4). A string reason could not: a held
/// fire re-entered as "queued" and a hand-started one as "manual", so by the time the retry ladder
/// asked whether the filesystem was the input, the answer had been thrown away (R7).
indirect enum FireOrigin: Equatable, Sendable {
    /// A cadence came due. `kind` is the job's trigger kind, so a polled job's row still reads
    /// "poll" instead of flattening to "schedule" — the column is queried.
    case cadence(kind: String)
    case watcher(paths: [String])
    /// `/jobs run`, or anything else a person started by hand.
    case manual
    /// An `iris://run-job/<token>` link (D6 decision 12). Admitted like `.manual`: it skips the
    /// gate, which only `.cadence` meets, and meets overlap and the budgets.
    case url
    /// A fire the `queue` policy held while the previous run finished, standing in for the fire
    /// that was actually held.
    case queued(from: FireOrigin)
    /// A held re-fire that stands in for at least one URL fire, whatever origin the hold kept
    /// (a watch's paths, a cadence, a hand start). Recorded as `url`, so the URL limit counts the
    /// run (D6 decision 13); everything else reads `from`, exactly as `.queued` does.
    case queuedWithURL(from: FireOrigin)

    /// The ordinary scheduled fire.
    static let schedule = FireOrigin.cadence(kind: "schedule")

    /// What the `job_runs` row records.
    var triggerKind: String {
        switch self {
        case .cadence(let kind): return kind
        case .watcher: return Trigger.fsEventKind
        case .manual: return "manual"
        case .url, .queuedWithURL: return JobLedger.urlTriggerKind
        // A URL fire held and re-fired is still a URL fire: the limit counts it.
        case .queued: return carriesURL ? JobLedger.urlTriggerKind : "queued"
        }
    }

    /// The fire this one stands in for: itself, unless it is a held re-fire.
    var root: FireOrigin {
        switch self {
        case .queued(let from), .queuedWithURL(let from): return from.root
        default: return self
        }
    }

    /// Whether a URL fire is among the fires this one stands in for, at any depth of holding.
    var carriesURL: Bool {
        switch self {
        case .url, .queuedWithURL: return true
        case .queued(let from): return from.carriesURL
        default: return false
        }
    }

    /// The re-fire of a held origin: `.queuedWithURL` when a URL fire was among those held.
    static func held(_ origin: FireOrigin, byURL: Bool) -> FireOrigin {
        byURL || origin.carriesURL ? .queuedWithURL(from: origin) : .queued(from: origin)
    }

    /// The paths the filesystem handed this fire — the held re-fire of a watch fire carries them
    /// too, which is the whole reason the origin is kept rather than the reason string.
    var paths: [String] {
        if case .watcher(let paths) = root { return paths }
        return []
    }

    var isWatcher: Bool {
        if case .watcher = root { return true }
        return false
    }
}

/// The numbers one fire is judged against: the job's own policy where it set one, the global
/// `ConfigManager` defaults where it did not (§0.1). Resolved once per fire rather than read
/// field by field, so a run and the card that reports it cannot disagree about what its budget was.
struct JobLimits: Equatable, Sendable {
    let maxRunsPerHour: Int
    let dailyTokens: Int
    /// Across every job. Deliberately not overridable per job: it is the ceiling on the whole
    /// unattended system, and a job that could raise its own share of it is not a ceiling.
    let globalDailyTokens: Int
    let perRunTokens: Int
    let runTimeoutSeconds: Int

    static func resolve(job: Job, config: ConfigManager) -> JobLimits {
        let policy = job.policy
        // The legacy `runTimeoutSeconds` is non-optional, so "the job set it"
        // has to be read as "it is not the struct's own default" — which is what lets the global
        // stepper still move every job that never asked for a timeout of its own.
        //
        // Zero (or less) takes the global default too, and deliberately does NOT mean "no timeout"
        // the way a zero token budget does: since 5c a budget bounds weighted tokens (§0.5), and a
        // person may reasonably want that unbounded, while this bounds a turn that has stopped responding — and a run nothing
        // can end is the failure the whole deliverable is about. Nothing configurable writes one;
        // a hand-edited policy can.
        // #263: `runTimeoutOverride`, which the tool writes, wins outright, so a job can pin 600
        // too. The legacy key keeps the rule above for hand-edited policies.
        let overridden = policy.runTimeoutSeconds > 0
            && policy.runTimeoutSeconds != JobPolicy().runTimeoutSeconds
        let timeout = policy.runTimeoutOverride ?? (overridden ? policy.runTimeoutSeconds
            : global(config.jobRunTimeoutSeconds, default: ConfigManager.JobDefaults.runTimeoutSeconds))
        // #283: the breaker is per *kind*. A watch fires once per save-burst, so the scheduled
        // figure of six paused a watch inside twenty minutes of ordinary editing; a watch reads its
        // own global instead. Per kind rather than written into each new watch's policy, which was
        // the first shape of this fix: a stored figure means a person who lowers the setting does
        // not move the watches they already have, and it leaves every pre-#283 watch on six until
        // it is re-registered. The job's own `maxRunsPerHour` still wins over both, which is what
        // `max_runs_per_hour` on the tool writes when a caller names one.
        //
        // The `default:` argument is unreachable for these two (`ConfigManager` reads a non-positive
        // stored value back as the default, so `global()` never falls through); it is passed for the
        // shape and the trigger decides which global is asked.
        let isWatch: Bool
        if case .fsEvent = job.trigger { isWatch = true } else { isWatch = false }
        return JobLimits(
            maxRunsPerHour: limit(policy.maxRunsPerHour,
                                  global: isWatch ? config.jobMaxRunsPerHourForWatch : config.jobMaxRunsPerHour,
                                  default: isWatch ? ConfigManager.JobDefaults.maxRunsPerHourForWatch
                                                   : ConfigManager.JobDefaults.maxRunsPerHour),
            dailyTokens: limit(policy.dailyTokenBudget, global: config.jobDailyTokenBudget,
                               default: ConfigManager.JobDefaults.dailyTokenBudget),
            globalDailyTokens: global(config.jobGlobalDailyTokenBudget,
                                      default: ConfigManager.JobDefaults.globalDailyTokenBudget),
            perRunTokens: limit(policy.perRunTokenBudget, global: config.jobPerRunTokenBudget,
                                default: ConfigManager.JobDefaults.perRunTokenBudget),
            runTimeoutSeconds: timeout)
    }

    /// A per-job override where the job set a usable one, the global number otherwise.
    ///
    /// A *negative* override is not an override. Zero is kept, and does mean "unlimited" for the
    /// token budgets and the breaker (see the note above) — but nobody writes -1 to mean
    /// unlimited, so it reads as the typo it is and takes the default exactly as an absent value
    /// does. Reading it the other way would silently take a job's ceiling off, which is the one
    /// direction these numbers must never fail in.
    private static func limit(_ override: Int?, global value: Int, default fallback: Int) -> Int {
        if let override, override >= 0 { return override }
        return global(value, default: fallback)
    }

    /// The global number, or the spec's figure when nothing usable is stored. `ConfigManager`
    /// already reads a non-positive key back as the default; this is the same reading applied to
    /// a value set after launch, so one settings write cannot leave the whole unattended system
    /// unbounded for the rest of the session.
    private static func global(_ value: Int, default fallback: Int) -> Int {
        value > 0 ? value : fallback
    }
}

/// A script run's guard usage, gathered from a `@Sendable` sink (#689, #698). A call routed to a provider of its own is
/// priced at that provider's rate on the row (`delegatedCharges`), as a conversation's is (#1667, #1676); the rest are the
/// run's own tokens.
final class GuardSpend: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [(usage: UsageMetadata, pricing: DelegatedPricing?)] = []
    let priceBook: PriceBook
    /// What a routed call is weighed against (dev-3's #1692 review). A script run has no model of its own, so it's the
    /// install's primary and the easy tier, where the guard would have run on the primary. With none, `charge` would
    /// weigh against the snapshot's cheapest model and over-count it many times against the daily budgets.
    let primary: (provider: String, model: String)
    init(priceBook: PriceBook = .shared, primary: (provider: String, model: String)? = nil) {
        self.priceBook = priceBook
        self.primary = primary ?? GuardSpend.installPrimary()
    }

    /// The install's primary provider and its easy-tier model.
    static func installPrimary(_ config: ConfigManager = .shared) -> (provider: String, model: String) {
        (config.primaryProvider, config.getModel(for: .easy))
    }
    func add(_ usage: UsageMetadata, pricing: DelegatedPricing? = nil) { lock.withLock { items.append((usage, pricing)) } }
    /// The sink to bind around the run's guard calls, keeping each call's route.
    var sink: GuardUsage.Sink { GuardUsage.Sink(record: { [self] usage, pricing in add(usage, pricing: pricing) }) }
    /// The run's tokens: the primary's calls counted, the routed ones priced per model.
    var total: TokenUsage {
        lock.withLock {
            var t = TokenUsage()
            for item in items where item.pricing == nil { t.add(item.usage) }
            t.delegatedCharges = Self.charges(items.compactMap { item in item.pricing.map { (item.usage, $0) } }, priceBook: priceBook,
                                              primary: primary)
            return t
        }
    }

    /// Routed calls summed per provider, model and price tier, and priced as a routed subagent's are: weighted in
    /// `primary`'s tokens, the unit the row's own tokens are weighed in.
    static func charges(_ priced: [(UsageMetadata, DelegatedPricing)], priceBook: PriceBook,
                        primary: (provider: String, model: String)) -> [DelegatedCharge] {
        var spent: [String: (pricing: DelegatedPricing, usage: UsageComponents, long: Bool)] = [:]
        for (usage, pricing) in priced {
            let long = priceBook.routedRate(pricing).rates.longContext.map { (usage.promptTokenCount ?? 0) > $0.above } ?? false
            let key = pricing.providerId + "|" + pricing.model + (long ? "|long" : "")
            var entry = spent[key] ?? (pricing, UsageComponents(), long)
            entry.usage.prompt += usage.promptTokenCount ?? 0
            entry.usage.output += max(usage.candidatesTokenCount ?? 0, (usage.totalTokenCount ?? 0) - (usage.promptTokenCount ?? 0))
            entry.usage.cacheRead += usage.cacheReadTokens ?? 0
            entry.usage.cacheWrite += usage.cacheWriteTokens ?? 0
            spent[key] = entry
        }
        return spent.keys.sorted().compactMap { key in
            spent[key].map { priceBook.charge($0.usage, pricing: $0.pricing, longContext: $0.long, primaryProvider: primary.provider,
                                              primaryModel: primary.model) }
        }
    }
}
