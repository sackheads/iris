import Foundation

/// Every container name Iris builds (#698's real-VM run): apple/container 1.1.0 refuses an id
/// over 64 characters ("container id length 65 exceeds maximum of 64 characters").
enum ContainerNames {
    static let maxLength = 64

    /// `prefix`, then `kind-` when there is one, then a fresh uuid; nil when that won't fit.
    static func make(prefix: String, kind: String? = nil, id: UUID = UUID()) -> String? {
        let name = prefix + (kind.map { $0 + "-" } ?? "") + id.uuidString.lowercased()
        return name.count <= maxLength ? name : nil
    }

    static func tooLong(prefix: String, kind: String?) -> String {
        "Iris couldn't name the \(kind ?? "session") container: \(prefix)\(kind.map { $0 + "-" } ?? "")<id> would be over the container runtime's \(maxLength)-character limit."
    }
}

/// One `ensureIsolatedNetwork` at a time per network name, in the whole process (#698's real-VM
/// run): two gates or script jobs firing at once both listed it as absent and both created it,
/// and the loser's create failed with something other than "already exists".
actor IsolatedNetworkSetup {
    static let shared = IsolatedNetworkSetup()
    /// The last setup queued for each name. Each caller chains behind it, so they run in order,
    /// one at a time, with no waiter looping on a finished task the owner hasn't cleared yet.
    private var tail: [String: Task<Void, Never>] = [:]

    func run(_ name: String, _ body: @escaping @Sendable () async throws -> Void) async throws {
        let previous = tail[name]
        let task = Task<Void, any Error> {
            await previous?.value
            try await body()
        }
        tail[name] = Task { _ = try? await task.value }
        try await task.value
    }
}

enum ContainerRuntimeError: Error, Equatable {
    case launchFailed(String)
    case createFailed(String)
    /// The command outlived its deadline and was killed. `elapsedSeconds` is wall clock from
    /// launch to the kill ladder finishing — a diagnostic, not the number anybody is told: both
    /// routes report the *allowance*, so a timed-out command reads the same in the container as
    /// on the host.
    case timedOut(elapsedSeconds: Double)
    /// A mount entry that cannot be handed to the CLI without changing what it means.
    case invalidMount(entry: String, reason: String)
    /// The isolated network could not be vouched for: a failed listing, or a create that failed
    /// for a reason other than the network already existing.
    case networkFailed(String)
}

/// One host directory made visible inside the container. Was a caseless enum of helpers; the
/// helpers keep their names so every existing caller compiles unchanged.
///
/// Codable through a single string value — the on-disk form, the tool argument grammar, and what
/// every surface prints are all `source[:target][:ro]`: a bare path mounts at itself, and `ro`
/// makes the mount read-only. A second schema here would be one more thing for a model, or a hand
/// edited policy column, to get wrong.
struct ContainerMount: Codable, Equatable, Hashable, Sendable {
    /// The value of one `--mount` flag: `type=virtiofs,source=<src>,target=<dst>[,readonly]`,
    /// which is the format `container run --mount` documents.
    ///
    /// Paths are passed through byte for byte. That is safe for every character the CLI's own
    /// parser can read back — `Process` execs the binary directly, so no shell ever sees these,
    /// and a path with a space needs no quoting because it is one argv element. It is *not* safe
    /// for a comma: it starts the next directive, and the format has no escape for one. Such an
    /// entry is refused here rather than mangled there. An `=` is fine — the CLI splits a
    /// directive at the *first* `=` and takes the rest verbatim, so `source=/a=b` is the path
    /// `/a=b` and not a malformed key.
    ///
    /// Both paths must be absolute. A source that is not is read by the CLI as the name of a
    /// *volume* rather than a directory to bind, so `data:/data` would quietly look up something
    /// else entirely instead of failing.
    ///
    /// What is not checked here, because only the daemon can answer it: the source must exist and
    /// be a directory. A single file cannot be mounted this way — mount its parent. That surfaces
    /// as a `createFailed` from the CLI.
    let source: String
    let target: String
    let readOnly: Bool

    init(source: String, target: String? = nil, readOnly: Bool = false) {
        self.source = source
        self.target = target ?? source
        self.readOnly = readOnly
    }

    /// Strict, through `argument(for:)`: an entry this refuses is one no container could be
    /// created with, and refusing here means a grant can never store one.
    init(parsing entry: String) throws {
        _ = try Self.argument(for: entry)
        var parts = entry.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        let readOnly = Self.hasReadOnlyFlag(entry)
        if readOnly { parts.removeLast() }
        self.init(source: parts[0], target: parts.count == 2 ? parts[1] : nil, readOnly: readOnly)
    }

    /// The one spelling: `source[:target][:ro]`, target omitted when identity-mapped. This is the
    /// tool's input grammar, the stored form and what every surface prints.
    var entry: String {
        var text = source
        if target != source { text += ":\(target)" }
        if readOnly { text += ":ro" }
        return text
    }

    var argument: String {
        get throws { try Self.argument(for: entry) }
    }

    init(from decoder: Decoder) throws {
        try self.init(parsing: try decoder.singleValueContainer().decode(String.self))
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(entry)
    }

    /// Whether `entry` already ends in the read-only flag. Spelled once, because a caller that
    /// *adds* `:ro` to an entry (a gate's inputs, `GateEvaluator.readOnly`) has to decide the same
    /// question this parser does — two spellings would eventually disagree about an entry whose
    /// target happens to be called `ro`.
    static func hasReadOnlyFlag(_ entry: String) -> Bool {
        let parts = entry.split(separator: ":", omittingEmptySubsequences: false)
        return parts.count > 1 && parts.last == "ro"
    }

    static func argument(for entry: String) throws -> String {
        var parts = entry.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        var readOnly = false
        if hasReadOnlyFlag(entry) {
            readOnly = true
            parts.removeLast()
        }
        guard parts.count == 1 || parts.count == 2 else {
            throw ContainerRuntimeError.invalidMount(entry: entry, reason: "expected source[:target][:ro]")
        }
        let source = parts[0]
        let target = parts.count == 2 ? parts[1] : source
        guard !source.isEmpty, !target.isEmpty else {
            throw ContainerRuntimeError.invalidMount(entry: entry, reason: "the source and target must both be non-empty")
        }
        guard source.hasPrefix("/"), target.hasPrefix("/") else {
            throw ContainerRuntimeError.invalidMount(
                entry: entry,
                reason: "both paths must be absolute; a relative source is read as the name of a volume, not a directory")
        }
        guard !source.contains(","), !target.contains(",") else {
            throw ContainerRuntimeError.invalidMount(
                entry: entry,
                reason: "a path containing a comma cannot be expressed as a mount; rename it or mount its parent")
        }
        var spec = "type=virtiofs,source=\(source),target=\(target)"
        if readOnly { spec += ",readonly" }
        return spec
    }
}

/// Which network a container is attached to (#282 §0.7). The CLI has no "none": `run --network`
/// takes a name, so "off" is an Iris-owned internal network with no route out and no DNS — no
/// egress and no LAN; the host's own listeners are still reachable from it (measured, §0.7), and
/// `/jobs` says so.
enum NetworkMode: Equatable, Sendable {
    case `default`
    case isolated(name: String)

    static let isolatedNetworkName = "iris-isolated"
    static let isolated = NetworkMode.isolated(name: isolatedNetworkName)

    /// A granted run without the network bit is isolated; a granted run with it, and every run
    /// with no grant at all, keeps the default network — an ungranted job's container is exactly
    /// what it was before grants existed.
    static func forGrant(_ grant: JobGrant?) -> NetworkMode {
        guard let grant, !grant.network else { return .default }
        return .isolated
    }

    /// #1088 S3 (#974 §E, Brian on #1599: "Spec stands"): a sandboxed run with no grant keeps the default network only
    /// on the owner's own binding. A turn that isn't the owner's (a guest-steered one, or a session bound to a
    /// profile) defaults to isolated. A grant, which the owner wrote, decides as before. Nothing grants a non-owner
    /// the network by itself yet: no transport names it.
    static func forRun(grant: JobGrant?, isOwner: Bool) -> NetworkMode {
        if grant != nil { return forGrant(grant) }
        return isOwner ? .default : .isolated
    }
}

/// Seam over the `container` CLI so `SandboxSessionManager` is unit-testable without a real VM.
protocol ContainerRuntime: Sendable {
    /// `container run -d --init --name <name> [--mount <spec>]… [--network <name> --no-dns] -w <workdir> <image> sleep infinity`
    func createDetached(name: String, image: String, mounts: [String], workdir: String, network: NetworkMode) async throws
    /// Makes sure the host-only network `name` exists: `container network ls`, then
    /// `container network create --internal <name>` when it is missing. Throws `networkFailed`.
    func ensureIsolatedNetwork(named name: String) async throws
    /// `container exec -w <workdir> <name> bash -c <command>`.
    ///
    /// `timeoutSeconds` is a wall-clock deadline for the whole command; past it the CLI process is
    /// killed and `ContainerRuntimeError.timedOut` is thrown. `nil` means no deadline.
    func exec(name: String, workdir: String, command: String, timeoutSeconds: Int?) async throws -> (stdout: String, stderr: String, exitCode: Int32)
    /// `exec`, keeping at most `outputLimit` bytes of each stream in memory (#699). What a command
    /// writes past that is drained and discarded, so it never blocks on a full pipe, and counted
    /// in the result. The limit is enforced on the host: a cap inside the VM can be written past.
    func exec(name: String, workdir: String, command: String, timeoutSeconds: Int?, outputLimit: Int) async throws -> ExecOutput
    /// `container stop <name>` then `container delete <name>` — best-effort, never throws. True
    /// when the delete exited 0, so the caller knows the container is gone (#463).
    @discardableResult
    func remove(name: String) async -> Bool
    /// Names of existing containers whose name starts with `prefix`.
    func list(prefix: String) async -> [String]
}

/// A command's output with each stream held to a byte limit (#699): the bytes kept, and how many
/// more were written and discarded.
struct ExecOutput: Sendable, Equatable {
    var stdout: String
    var stderr: String
    var exitCode: Int32
    var droppedStdout: Int = 0
    var droppedStderr: Int = 0

    var truncated: Bool { droppedStdout > 0 || droppedStderr > 0 }

    var tuple: (stdout: String, stderr: String, exitCode: Int32) { (stdout, stderr, exitCode) }

    /// An already-collected result held to `limit` bytes a stream: for a runtime that has no
    /// bounded drain of its own (a test's fake), so callers see one shape.
    static func capping(_ r: (stdout: String, stderr: String, exitCode: Int32), at limit: Int) -> ExecOutput {
        let out = Data(r.stdout.utf8), err = Data(r.stderr.utf8)
        return ExecOutput(stdout: CLIProcessRunner.text(out.prefix(limit), cut: out.count > limit),
                          stderr: CLIProcessRunner.text(err.prefix(limit), cut: err.count > limit),
                          exitCode: r.exitCode,
                          droppedStdout: max(0, out.count - limit), droppedStderr: max(0, err.count - limit))
    }
}

extension ContainerRuntime {
    /// No bounded drain: collects everything, then caps. Only a runtime that never runs a real
    /// command (a test's fake) should rely on this; `CLIContainerRuntime` drains bounded.
    func exec(name: String, workdir: String, command: String, timeoutSeconds: Int?, outputLimit: Int) async throws -> ExecOutput {
        ExecOutput.capping(try await exec(name: name, workdir: workdir, command: command, timeoutSeconds: timeoutSeconds),
                           at: outputLimit)
    }

    /// The pre-grant form: the default network. Every caller that is not a granted run.
    func createDetached(name: String, image: String, mounts: [String], workdir: String) async throws {
        try await createDetached(name: name, image: image, mounts: mounts, workdir: workdir, network: .default)
    }

    /// `remove`, run where the caller's cancellation cannot reach it — for cleanup, and only for
    /// cleanup.
    ///
    /// A cancelled call is exactly when a container most needs removing and exactly when the
    /// ordinary route will not do it: `CLIProcessRunner.run` refuses to launch on an
    /// already-cancelled task (deliberately — a ladder cannot kill a child that was never started),
    /// so `container stop` and `container delete` never spawn and the container outlives the call
    /// that made it. An unstructured `Task` does not inherit the caller's cancellation, and
    /// awaiting it keeps the cleanup ordered before whatever the caller does next. Bounded by the
    /// remove's own `housekeepingTimeoutSeconds`, so a cancelled caller waits seconds, not
    /// indefinitely.
    @discardableResult
    func removeIgnoringCancellation(name: String) async -> Bool {
        await Task { await self.remove(name: name) }.value
    }
}

/// Spawns one child process, bounds it with a deadline, and reaps it.
///
/// Split out of `CLIContainerRuntime` so the deadline can be tested against a child of the test's
/// own — `/bin/sh -c 'sleep …'` — with no `container` binary, daemon or VM in sight.
struct CLIProcessRunner: Sendable {
    let executable: String
    /// Runs just before `process.run()`. For tests: a slow launch, to show the deadline and a
    /// cancel landing mid-launch still reach the child (#421).
    var beforeLaunch: (@Sendable () -> Void)? = nil

    /// How long SIGTERM gets to be polite before SIGKILL settles it.
    static let killGraceSeconds: Double = 2

    /// How long the ordinary exit path gets, after the kill ladder, to deliver the real output
    /// before the ladder's own answer is returned instead.
    static let postKillSettleSeconds: Double = 0.25

    /// How long end-of-file gets after the child has exited. On any ordinary call it arrives in
    /// the same breath as the exit; this only matters when something the child spawned inherited
    /// the pipes and outlived it, and it is what makes a call with no deadline at all still
    /// answer. Deliberately longer than a `Pipe`'s round trip and shorter than any deadline a
    /// caller would set.
    static let postExitEOFGraceSeconds: Double = 2

    /// `Process` is not `Sendable`, and the watchdog below runs on a different task from the one
    /// awaiting the exit. It only reads `isRunning`/`processIdentifier` and calls `terminate()`,
    /// each of which Foundation makes safe to call from another thread.
    private final class Box: @unchecked Sendable {
        let process: Process
        init(_ process: Process) { self.process = process }
    }

    /// Holds the watchdog, which is armed inside the continuation once the child has launched and
    /// cancelled by `run` once it has its answer.
    private final class Watchdog: @unchecked Sendable {
        private let lock = NSLock()
        private var timer: DispatchSourceTimer?
        private var cancelled = false
        func arm(_ make: () -> DispatchSourceTimer) {
            lock.withLock {
                guard !cancelled else { return }
                timer = make()
            }
        }
        func cancel() {
            lock.withLock {
                cancelled = true
                timer?.cancel()
                timer = nil
            }
        }
    }

    /// Set by the watchdog before it kills, read after the exit is observed, so the two agree on
    /// whether this was a deadline or an ordinary exit.
    private final class Deadline: @unchecked Sendable {
        private let lock = NSLock()
        private var fired = false
        func fire() { lock.withLock { fired = true } }
        var didFire: Bool { lock.withLock { fired } }
    }

    /// Reads the child's output as it arrives and answers the caller exactly once.
    ///
    /// Incremental, because the obvious alternative — one `readDataToEndOfFile` when the child
    /// exits — hands the schedule to whoever holds the write end. A process that inherited it and
    /// outlived everything we can signal blocks that read for as long as it lives, which is a
    /// deadline that expires whenever a stranger says so; and a child that writes more than the
    /// pipe buffer never exits at all, because nobody is emptying it.
    ///
    /// "Exactly once" is the other half: the deadline resumes the caller itself when the ordinary
    /// path has not, and a late exit must then find the answer already given.
    private final class Collector: @unchecked Sendable {
        typealias Output = ExecOutput

        private let lock = NSLock()
        private var continuation: CheckedContinuation<Output, Error>?
        private var answered = false
        private var out: ProcessGroupRunner.BoundedStream
        private var err: ProcessGroupRunner.BoundedStream
        private var outOpen = true
        private var errOpen = true
        private var status: Int32?
        private let limit: Int?
        private let outHandle: FileHandle
        private let errHandle: FileHandle
        private let queue: DispatchQueue

        /// `queue` is the call's ladder queue, which times the post-exit grace. `limit` is the most
        /// of each stream kept in memory (#699); nil keeps everything.
        init(stdout: Pipe, stderr: Pipe, queue: DispatchQueue, limit: Int?) {
            outHandle = stdout.fileHandleForReading
            errHandle = stderr.fileHandleForReading
            self.queue = queue
            self.limit = limit
            // A limit large enough keeps a rolling tail as well as the head, as the host drain does
            // (#709): a long build's last lines, where its error is, survive. A small limit keeps
            // its head only.
            let tail = limit.map { $0 >= 4 * OutputCap.tailBytes ? OutputCap.tailBytes : 0 } ?? 0
            out = ProcessGroupRunner.BoundedStream(limit: limit, tailLimit: tail)
            err = ProcessGroupRunner.BoundedStream(limit: limit, tailLimit: tail)
        }

        /// Call inside the continuation body, before the process is launched: both the drain and
        /// the exit can fire the moment it is.
        func start(_ continuation: CheckedContinuation<Output, Error>) {
            lock.withLock { self.continuation = continuation }
            outHandle.readabilityHandler = { [weak self] handle in self?.absorb(handle.availableData, isStdout: true) }
            errHandle.readabilityHandler = { [weak self] handle in self?.absorb(handle.availableData, isStdout: false) }
        }

        func noteExit(_ code: Int32) {
            lock.withLock { status = code }
            deliverIfComplete()
            guard !hasAnswered else { return }
            // The child is gone, so it has written everything it is ever going to write. Anything
            // still keeping the read open is somebody else's file descriptor, and waiting on it
            // is waiting on a process this call does not own — which is how a call with no
            // deadline (a cold `createDetached`, `reapOrphans` at launch) wedges forever. After
            // the grace, whatever is in hand is the answer.
            // A dispatch timer, not a `Task.sleep`, which waits for a free pool thread (#372). On
            // the ladder's queue rather than `global()`, which does not overcommit (#377). Weak:
            // an unanswered call is still suspended in `run`, which holds this collector.
            queue.asyncAfter(deadline: .now() + CLIProcessRunner.postExitEOFGraceSeconds) { [weak self] in
                self?.deliverAfterExit()
            }
        }

        func fail(_ error: Error) { answer(.failure(error)) }

        var hasAnswered: Bool { lock.withLock { answered } }

        private func absorb(_ data: Data, isStdout: Bool) {
            lock.withLock {
                guard !data.isEmpty else {
                    // Empty means end of file on that stream.
                    if isStdout { outOpen = false } else { errOpen = false }
                    return
                }
                // Past the limit the bytes are read and dropped, never left in the pipe: a child
                // blocked on a full pipe would never exit (#699).
                data.withUnsafeBytes { bytes in
                    if isStdout { out.append(bytes) } else { err.append(bytes) }
                }
            }
            if isStdout, !lock.withLock({ outOpen }) { outHandle.readabilityHandler = nil }
            if !isStdout, !lock.withLock({ errOpen }) { errHandle.readabilityHandler = nil }
            deliverIfComplete()
        }

        /// Publishes what the pipes have delivered so far, on the strength of the exit alone.
        /// Only reached when end-of-file did not arrive within `postExitEOFGraceSeconds` of it.
        private func deliverAfterExit() {
            let payload: Output? = lock.withLock {
                guard !answered, let status else { return nil }
                return self.output(status)
            }
            if let payload { answer(.success(payload)) }
        }

        /// The child has exited *and* both streams have ended, so everything it wrote is in hand.
        private func deliverIfComplete() {
            let payload: Output? = lock.withLock {
                guard !answered, let status, !outOpen, !errOpen else { return nil }
                return self.output(status)
            }
            if let payload { answer(.success(payload)) }
        }

        private func answer(_ result: Result<Output, Error>) {
            let continuation: CheckedContinuation<Output, Error>? = lock.withLock {
                guard !answered, let c = self.continuation else { return nil }
                answered = true
                self.continuation = nil
                return c
            }
            guard let continuation else { return }
            outHandle.readabilityHandler = nil
            errHandle.readabilityHandler = nil
            continuation.resume(with: result)
        }

        private func output(_ status: Int32) -> Output {
            ExecOutput(stdout: CLIProcessRunner.text(out.kept, cut: out.dropped > 0), stderr: CLIProcessRunner.text(err.kept, cut: err.dropped > 0),
                       exitCode: status, droppedStdout: out.dropped, droppedStderr: err.dropped)
        }
    }

    /// A stream's text. A stream cut at a limit can end inside a character, so it is decoded
    /// lossily rather than lost whole; one that wasn't cut decodes as it always has.
    static func text(_ data: Data, cut: Bool) -> String {
        if let text = String(data: data, encoding: .utf8) { return text }
        guard cut else { return "" }
        // Back off to the last whole character first; lossy only when the bytes before the cut
        // weren't text either.
        for drop in 1...min(3, data.count) {
            if let text = String(data: data.dropLast(drop), encoding: .utf8) { return text }
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// SIGKILLs the direct children of `pid`, which must still be alive (a reaped pid can be
    /// reused, and this would then signal a stranger's children). Direct children only — the same
    /// reach the host `run_command` path has.
    ///
    /// Waited on, on the ladder's own queue, so the SIGKILL that follows cannot overtake it. Never
    /// on a cooperative-pool thread: the ladder does not run there (#372).
    private static func killChildren(of pid: pid_t) {
        guard pid > 0 else { return }
        BlockingSpawn.run("/usr/bin/pkill", ["-9", "-P", String(pid)])
    }

    /// What the kill ladder needs of the child, and the only things it does to it.
    ///
    /// A seam rather than the `Process` itself, so the ladder can be driven against a child that
    /// was never launched — `processIdentifier == 0` — without anything real being signalled. That
    /// case is not hypothetical: when a task is already cancelled on entry, Swift runs
    /// `withTaskCancellationHandler`'s `onCancel` *before* the operation, so the ladder can reach
    /// a process that has not been started yet.
    struct Child: Sendable {
        /// Read afresh at every rung rather than captured once: a pid read before the launch is 0,
        /// and `kill(0, …)` is not a no-op — it signals every process in Iris's own process group,
        /// which is the app and, under `scripts/run-dev.sh`, the shell that started it.
        let pid: @Sendable () -> pid_t
        let isRunning: @Sendable () -> Bool
        let terminate: @Sendable () -> Void
        let killChildren: @Sendable (pid_t) -> Void
        let signal: @Sendable (pid_t, Int32) -> Void
    }

    /// The kill ladder, and the answer at the end of it. Children first — they inherited the pipes,
    /// and one left alive keeps the read open for as long as it lives — then SIGTERM, then a grace,
    /// then children again and SIGKILL. Whatever survives that is a leaked process; it does not get
    /// to decide when the caller hears back.
    ///
    /// Nothing is signalled while the pid is not a pid. A rung needs both a running process *and* a
    /// positive pid, and the pid is re-read between the rungs, because the two reads are seconds
    /// apart and the first one can predate the launch entirely.
    ///
    /// Synchronous, and run on a dispatch queue of its own: it blocks its thread for the grace,
    /// which must never be a cooperative-pool thread, and its timing must not depend on one being
    /// free: a pool held by blocking work held the old, `Task.sleep`-paced ladder with it (#372).
    ///
    /// `onKill` runs on this same queue, first, and only when the ladder finds the child running:
    /// it is how a caller acts beyond the child's reach — `CLIContainerRuntime.exec` kills the
    /// command's group inside the VM, which killing the client never does (#377). Here rather
    /// than after `run` throws, because that is a pool thread, and a held pool held the in-VM kill
    /// with it. First, because the caller can be answered the moment SIGTERM lands, and the hook
    /// must have run by then. It must not block: the ladder waits for it.
    ///
    /// And again at the end of the ladder, no sooner than `killGraceSeconds` after the first call,
    /// on a queue of its own so the answer does not wait for it. A cancel can land before the
    /// command has recorded its group in the VM, and the first kill then finds nothing; a group
    /// recorded in the meantime is still killed. So the hook runs twice and must be idempotent,
    /// as the group killer is: a group that already ended removed its note.
    static func enforce(_ reason: @escaping @Sendable () -> Error, on child: Child,
                        hasAnswered: @escaping @Sendable () -> Bool,
                        fail: @escaping @Sendable (Error) -> Void,
                        onKill: (@Sendable () -> Void)? = nil, clock: UptimeClock = .live) {
        let launched = child.pid()
        var firstKill: Double?
        if child.isRunning(), launched > 0 {
            firstKill = clock.now()
            onKill?()
            child.killChildren(launched)
            child.terminate()                                           // SIGTERM
        }
        waitUntil(Self.killGraceSeconds, clock: clock) { !child.isRunning() }
        let pid = child.pid()
        if child.isRunning(), pid > 0 {
            child.killChildren(pid)                                     // anything it spawned since
            child.signal(pid, SIGKILL)
        }
        if let firstKill, let onKill {
            let wait = max(0, Self.killGraceSeconds - clock.seconds(since: firstKill))
            DispatchQueue(label: "iris.cli-process.refire").asyncAfter(deadline: .now() + wait, execute: onKill)
        }
        // A moment for the ordinary path to land with the real output, then the ladder answers.
        // Load bearing on the cancellation path, where a promptly-exiting child's real result is
        // what the caller gets. On the deadline path it only costs latency: `run` throws
        // `.timedOut` below whether or not the result landed, because the deadline did fire.
        waitUntil(Self.postKillSettleSeconds, clock: clock) { hasAnswered() }
        fail(reason())
    }

    /// Polls `condition` until it holds or `seconds` elapse, blocking the ladder's thread. In
    /// slices rather than for the whole grace, so a child that dies promptly is not waited out.
    /// On uptime (#608), so a sleep mid-grace does not end the grace on wake.
    static func waitUntil(_ seconds: Double, clock: UptimeClock = .live, _ condition: @Sendable () -> Bool) {
        let deadline = clock.now() + seconds
        while clock.now() < deadline, !condition() {
            usleep(50_000)
        }
    }

    /// `onKill`: see `enforce`. Runs when a deadline or a cancel had to kill a running child —
    /// twice, on the ladder's queue and then at the end of the ladder — and never otherwise.
    ///
    /// The kill does not need the cooperative pool; the answer does. Resuming the caller takes a
    /// pool thread, so with the pool held the child dies on time and the result arrives when the
    /// pool frees (#377). That is accepted rather than engineered around: whatever reads the
    /// result — the engine's tool dispatch — runs on the same pool, so it could not act sooner.
    func run(_ arguments: [String], timeoutSeconds: Int? = nil,
             onKill: (@Sendable () -> Void)? = nil) async throws -> (stdout: String, stderr: String, exitCode: Int32) {
        try await run(arguments, timeoutSeconds: timeoutSeconds, outputLimit: nil, onKill: onKill).tuple
    }

    /// `run`, keeping at most `outputLimit` bytes of each stream (#699); nil keeps everything.
    func run(_ arguments: [String], timeoutSeconds: Int? = nil, outputLimit: Int?,
             onKill: (@Sendable () -> Void)? = nil) async throws -> ExecOutput {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        // Nothing types at these: a sandboxed command that reads stdin gets EOF rather than
        // inheriting the app's and blocking until its deadline.
        process.standardInput = FileHandle.nullDevice

        // The deadline and the cancel both run the ladder here, off the cooperative pool: a
        // `Task.sleep` deadline fires only when a pool thread is free, and a pool held by blocking
        // work held the kill with it (#372). The post-exit grace is timed here too.
        let ladder = DispatchQueue(label: "iris.cli-process.ladder")

        let box = Box(process)
        let collector = Collector(stdout: out, stderr: err, queue: ladder, limit: outputLimit)
        let deadline = Deadline()
        let started = UptimeClock.live.now()   // uptime: a sleep is not time spent (#608)
        let child = Child(pid: { box.process.processIdentifier },
                          isRunning: { box.process.isRunning },
                          terminate: { box.process.terminate() },
                          killChildren: { Self.killChildren(of: $0) },
                          signal: { kill($0, $1) })

        // The watchdog kills; it never abandons. Racing the wait with a `withTimeout` and walking
        // away would leave the child running and unreaped — a zombie holding a pid and, for
        // `container exec`, a live connection to the VM.
        let watchdog = Watchdog()
        defer { watchdog.cancel() }
        let armWatchdog = { (seconds: Int) in
            watchdog.arm {
                let timer = DispatchSource.makeTimerSource(queue: ladder)
                timer.schedule(deadline: .now() + .seconds(max(1, seconds)))
                timer.setEventHandler {
                    // Not "is the child still running?": a child can exit in milliseconds and
                    // leave something it spawned holding the inherited pipes, in which case
                    // end-of-file never comes, the collector never publishes, and the only
                    // condition that means "nobody has been told yet" is the collector's own.
                    guard !collector.hasAnswered else { return }
                    deadline.fire()
                    Self.enforce({ ContainerRuntimeError.timedOut(elapsedSeconds: UptimeClock.live.seconds(since: started)) },
                                 on: child, hasAnswered: { collector.hasAnswered },
                                 fail: { collector.fail($0) }, onKill: onKill)
                }
                timer.resume()
                return timer
            }
        }

        let result: ExecOutput = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                collector.start(cont)
                // Checked here, on the calling task, and not before the cancellation handler was
                // installed: when a task is already cancelled on entry, `onCancel` runs *first*,
                // against a child that does not exist yet, and a ladder cannot kill what was never
                // launched. So the launch is what must not happen — otherwise the command runs on
                // in the VM with nobody reading its pipes, no deadline, and a caller already told
                // it was cancelled.
                guard !Task.isCancelled else {
                    collector.fail(CancellationError())
                    return
                }
                // Installed before `run()`: a process that exits first would never call a handler
                // attached after the fact, and this continuation would never resume.
                process.terminationHandler = { collector.noteExit($0.terminationStatus) }
                beforeLaunch?()
                do {
                    try process.run()
                } catch {
                    process.terminationHandler = nil
                    collector.fail(ContainerRuntimeError.launchFailed(error.localizedDescription))
                    return
                }
                // Armed once `run()` has returned, so the deadline is the command's own (#421), as
                // `ProcessGroupRunner` arms after `posix_spawn`. Armed before it, a deadline that
                // fired mid-launch found no pid, signalled nothing and answered `.timedOut` — and
                // the child, launched a moment later, ran on with nobody reading its pipes and
                // nothing left to kill it. A `run()` that hangs is no less bounded than before:
                // the old deadline could not kill a child that did not exist yet either, and this
                // continuation body could not return until `run()` did.
                if let timeoutSeconds { armWatchdog(timeoutSeconds) }
                // The same window, for a cancel: its ladder may have run while the launch was in
                // progress and found nothing to kill. Run it again now there is a child; the
                // ladder is serial and a second pass finds a dead child and does nothing.
                if Task.isCancelled {
                    ladder.async {
                        Self.enforce({ CancellationError() }, on: child,
                                     hasAnswered: { collector.hasAnswered },
                                     fail: { collector.fail($0) }, onKill: onKill)
                    }
                }
            }
        } onCancel: {
            // The same ladder the deadline uses, for the same reason: a cancelled call that waits
            // on a survivor is a cancelled call that never returns.
            ladder.async {
                Self.enforce({ CancellationError() }, on: child,
                             hasAnswered: { collector.hasAnswered },
                             fail: { collector.fail($0) }, onKill: onKill)
            }
        }

        if deadline.didFire {
            throw ContainerRuntimeError.timedOut(elapsedSeconds: UptimeClock.live.seconds(since: started))
        }
        // No `Task.checkCancellation()` here on purpose: a cancelled call whose child exited
        // anyway has a real result, and the host route returns that result too. Cancellation only
        // becomes an error when the ladder above had to answer for a process that would not.
        return result
    }
}

struct CLIContainerRuntime: ContainerRuntime {
    /// One spawn of the `container` CLI: the argv, the deadline the command is allowed, and what
    /// to run when a deadline or a cancel had to kill it (`CLIProcessRunner.run`'s `onKill`).
    /// Injectable so a test can assert what a call renders without a binary, a daemon or a VM.
    typealias Launch = @Sendable (_ arguments: [String], _ timeoutSeconds: Int?,
                                  _ onKill: (@Sendable () -> Void)?) async throws -> (stdout: String, stderr: String, exitCode: Int32)

    /// A `container` call nobody waits for, started from a kill ladder's own thread: it must not
    /// block that thread and must not need the cooperative pool (#377). Injectable for the same
    /// reason as `Launch`.
    typealias Fire = @Sendable (_ arguments: [String], _ timeoutSeconds: Int) -> Void

    /// The installed `container` binary, resolved per call because it can be installed while the
    /// app is running.
    static var binary: String { SandboxingManager.shared.containerBinaryPath ?? "/usr/local/bin/container" }

    static let spawnCLI: Launch = { arguments, timeoutSeconds, onKill in
        try await CLIProcessRunner(executable: binary).run(arguments, timeoutSeconds: timeoutSeconds, onKill: onKill)
    }

    /// `Launch` with a per-stream output limit (#699).
    typealias LaunchCapped = @Sendable (_ arguments: [String], _ timeoutSeconds: Int?, _ outputLimit: Int,
                                        _ onKill: (@Sendable () -> Void)?) async throws -> ExecOutput

    static let spawnCLICapped: LaunchCapped = { arguments, timeoutSeconds, outputLimit, onKill in
        try await CLIProcessRunner(executable: binary).run(arguments, timeoutSeconds: timeoutSeconds,
                                                           outputLimit: outputLimit, onKill: onKill)
    }

    static let fireCLI: Fire = { arguments, timeoutSeconds in
        BlockingSpawn.detached(binary, arguments, timeoutSeconds: Double(timeoutSeconds))
    }

    /// The deadline on the calls that are not the user's command. Generous — `container stop`
    /// waits for the VM to come down — but finite: `reapOrphans()` runs `list` on the launch path,
    /// and nothing there is watching to notice that it never came back.
    static let housekeepingTimeoutSeconds = 60

    /// The ceiling on a create. A cold pull of an image is legitimately minutes, so this is not a
    /// deadline anybody should ever meet — it is the difference between "slow" and "a turn wedged
    /// until the app is quit". A breach comes back as an ordinary timeout, the same error any other
    /// call gets, and the caller reports it like any other failed create. An unattended caller
    /// needs a tighter one of its own: `GateEvaluator.createCeilingSeconds` is five minutes,
    /// because nobody is watching a gate.
    static let createTimeoutSeconds = 1_200

    private let launchKillable: Launch
    private let launchCapped: LaunchCapped
    private let fire: Fire
    /// `-e` arguments every create carries: the VM git's commit identity (#1435 slice 4, `SandboxImage.identityArguments`).
    private let environment: @Sendable () -> [String]

    /// A test that injects `launch` alone gets a capped launch that goes through it too, capping
    /// after the fact, so nothing it renders can reach the real binary.
    init(launch: Launch? = nil, fire: @escaping Fire = CLIContainerRuntime.fireCLI, launchCapped: LaunchCapped? = nil,
         environment: @escaping @Sendable () -> [String] = { SandboxImage.identityArguments() }) {
        self.environment = environment
        let launchKillable: Launch = launch ?? CLIContainerRuntime.spawnCLI
        self.launchKillable = launchKillable
        if let launchCapped {
            self.launchCapped = launchCapped
        } else if launch == nil {
            self.launchCapped = CLIContainerRuntime.spawnCLICapped
        } else {
            let postHoc: LaunchCapped = { arguments, timeoutSeconds, limit, onKill in
                ExecOutput.capping(try await launchKillable(arguments, timeoutSeconds, onKill), at: limit)
            }
            self.launchCapped = postHoc
        }
        self.fire = fire
    }

    /// Every call but `exec`'s command: nothing beyond the client to kill.
    private func launch(_ arguments: [String], _ timeoutSeconds: Int?) async throws -> (stdout: String, stderr: String, exitCode: Int32) {
        try await launchKillable(arguments, timeoutSeconds, nil)
    }

    func createDetached(name: String, image: String, mounts: [String], workdir: String, network: NetworkMode) async throws {
        // `--init`: the CLI's init process is PID 1 and reaps. `sleep infinity` as PID 1 reaps
        // nothing, so every command the in-VM group killer ended left its processes as zombies
        // for the life of the session (#365). The init also forwards signals, so `container stop`
        // no longer waits out its timeout on a PID 1 that ignores SIGTERM.
        var args = ["run", "-d", "--init", "--name", name]
        // Rendered before anything is spawned, so a mount the CLI could not read refuses the
        // container rather than producing one with a mount missing.
        for entry in mounts {
            args += ["--mount", try ContainerMount.argument(for: entry)]
        }
        if case .isolated(let networkName) = network {
            // `--no-dns` too: an internal network has no resolver to offer, and the default DNS
            // would be a route out that the network itself does not have.
            args += ["--network", networkName, "--no-dns"]
        }
        args += environment()
        args += ["-w", workdir, image, "sleep", "infinity"]
        // Generous, because a cold create pulls the image and that is legitimately minutes; finite,
        // because a `container run` that never answers would otherwise wedge the first sandboxed
        // command of a turn with nothing to end it. Separately from the deadline, the collector
        // answers on the child's exit plus a grace, so this cannot wait on a file descriptor
        // somebody else is holding either.
        let r = try await launch(args, Self.createTimeoutSeconds)
        if r.exitCode != 0 {
            throw ContainerRuntimeError.createFailed(Self.failure(stdout: r.stdout, stderr: r.stderr))
        }
    }

    /// The CLI's own failure, in its words, without the progress lines a create prints on its way
    /// there (`[5/6] Unpacking init image`): its `Error:` lines first, so the one line a gate or
    /// card quotes is the error (#698's real-VM run carried only the progress).
    static func failure(stdout: String, stderr: String) -> String {
        let lines = (stderr + "\n" + stdout).split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && $0.range(of: #"\[\d+/\d+\]"#, options: .regularExpression) == nil }
        let errors = lines.filter { $0.range(of: "error", options: .caseInsensitive) != nil }
        let ordered = errors + lines.filter { !errors.contains($0) }
        return ordered.isEmpty ? (stdout + stderr).trimmingCharacters(in: .whitespacesAndNewlines) : ordered.joined(separator: "\n")
    }

    /// Measured 2026-09-23 (CLI 1.1.0): `network ls --format json` is an array of objects with a
    /// top-level `id` and a `configuration.name`; a duplicate `network create` exits non-zero
    /// with `Error: network <name> already exists` on stderr. That stderr is success here — two
    /// fires racing to create the same network must not fail each other — and a listing that fails
    /// is a network nobody can vouch for, so it fails closed.
    func ensureIsolatedNetwork(named name: String) async throws {
        let launch = launchKillable
        try await IsolatedNetworkSetup.shared.run(name) {
            try await Self.ensureNetwork(named: name, launch: launch)
        }
    }

    private static func ensureNetwork(named name: String, launch: Launch) async throws {
        let list = ["network", "ls", "--format", "json"]
        let listed = try await launch(list, housekeepingTimeoutSeconds, nil)
        guard listed.exitCode == 0 else {
            throw ContainerRuntimeError.networkFailed(failure(stdout: listed.stdout, stderr: listed.stderr))
        }
        if networkNames(in: listed.stdout).contains(name) { return }
        let created = try await launch(["network", "create", "--internal", name], housekeepingTimeoutSeconds, nil)
        if created.exitCode == 0 || created.stderr.contains("already exists") { return }
        // Another process (the other home's Iris, a test run) may have made it meanwhile, whatever
        // the loser's create said: a listing that now shows it is success.
        let relisted = try await launch(list, housekeepingTimeoutSeconds, nil)
        if relisted.exitCode == 0, networkNames(in: relisted.stdout).contains(name) { return }
        throw ContainerRuntimeError.networkFailed(failure(stdout: created.stdout, stderr: created.stderr))
    }

    /// Both spellings the CLI uses for a network's name.
    private static func networkNames(in json: String) -> Set<String> {
        guard let data = json.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        var names: Set<String> = []
        for entry in arr {
            if let id = entry["id"] as? String { names.insert(id) }
            if let name = (entry["configuration"] as? [String: Any])?["name"] as? String { names.insert(name) }
        }
        return names
    }

    /// The command runs under a wrapper that records its process group in the container, so a
    /// timeout or a cancel can kill it there (#353). Killing the `container exec` client on the
    /// host does not reach into the VM — measured 2026-10-04, CLI 1.1.0: the client fails to
    /// forward the signal ("missing signal in xpc message"), and the command and everything it
    /// forked run on in the container after the client is SIGKILLed.
    ///
    /// The killer is started by the client's kill ladder, on the ladder's queue, as the ladder
    /// starts on a client that is still running (#377). It used to start from here, in a `Task`
    /// after `launch` threw — which needs a free pool thread, so a held pool held the in-VM kill
    /// with it, while the host-side kill (#372) went ahead. Fired, not awaited: the caller hears
    /// back without waiting out the killer's own grace, and a cancelled caller cannot stop it. A
    /// cancel whose client died on SIGTERM and so came back as an ordinary result used to start no
    /// killer at all; the ladder fires it either way.
    func exec(name: String, workdir: String, command: String, timeoutSeconds: Int?) async throws -> (stdout: String, stderr: String, exitCode: Int32) {
        let pidFile = Self.execPidFile(token: UUID().uuidString)
        let fire = self.fire
        return try await launchKillable(["exec", "-w", workdir, name, "bash", "-c", Self.recordingWrapper(pidFile), "iris-exec", command],
                                        timeoutSeconds,
                                        { fire(["exec", name, "bash", "-c", Self.groupKiller(pidFile)], Self.housekeepingTimeoutSeconds) })
    }

    /// `exec` with the bounded drain (#699): the same wrapper, the same in-VM group killer.
    func exec(name: String, workdir: String, command: String, timeoutSeconds: Int?, outputLimit: Int) async throws -> ExecOutput {
        let pidFile = Self.execPidFile(token: UUID().uuidString)
        let fire = self.fire
        return try await launchCapped(["exec", "-w", workdir, name, "bash", "-c", Self.recordingWrapper(pidFile), "iris-exec", command],
                                      timeoutSeconds, outputLimit,
                                      { fire(["exec", name, "bash", "-c", Self.groupKiller(pidFile)], Self.housekeepingTimeoutSeconds) })
    }

    static func execPidFile(token: String) -> String { "/tmp/.iris-exec-\(token).pid" }

    /// `bash -c <this> iris-exec <command>`: notes its own pid — the group `container exec` makes
    /// it the leader of — runs the command as `bash -c` always ran it, and passes its status on.
    /// Not `exec`, so the note can be removed on the way out. If `/tmp` is not writable the command
    /// runs all the same; only the kill on timeout is lost.
    ///
    /// A wrapper that starts after the ladder's last kill fired would find no killer left to come
    /// (#572), so it checks the cancel marker and runs nothing if a killer has been. The note is
    /// written FIRST and the marker read after, the reverse of the killer, which writes the marker
    /// and then reads the note. With both writes ahead of both reads, at least one side sees the
    /// other: the killer finds the note, or the wrapper finds the marker. Checking first and noting
    /// after would let a wrapper check, find nothing, and note after the last kill: the old hole.
    static func recordingWrapper(_ pidFile: String) -> String {
        let marker = cancelMarker(pidFile)
        return "printf %s \"$$\" > \(pidFile) 2>/dev/null; "
            + "if [ -e \(marker) ]; then rm -f \(pidFile) \(marker); exit 143; fi; "
            + "bash -c \"$1\"; s=$?; rm -f \(pidFile) \(marker); exit $s"
    }

    /// The call's cancel marker (#572): written by a killer, checked by the wrapper. Beside the
    /// note and keyed by the same per-call token, so no other call, in a recycled session
    /// container too, can ever read it.
    static func cancelMarker(_ pidFile: String) -> String { pidFile + ".cancel" }

    /// SIGTERM to the recorded group, a grace, then SIGKILL. A group that already finished removed
    /// its note, so there is nothing to signal.
    ///
    /// The note is taken — read and removed — before anything is signalled. The ladder fires this
    /// twice (`CLIProcessRunner.enforce`), the second time about a grace after the first; with the
    /// note still there, the second would signal a group the first had already ended, and in a
    /// shared session container that id may by then be somebody else's (#377). Only the killer
    /// that took the note signals it.
    ///
    /// The cancel marker goes down first, before the note is read (#572; see `recordingWrapper`
    /// for why that order). The killer that takes the note removes it again: that wrapper is past
    /// its note, and whether or not it has checked yet, this killer signals its group. One that
    /// finds no note leaves it, for a wrapper that may still come, and cannot know it never will:
    /// the ladder's second fire re-writes it after the first took the note. So every cancelled or
    /// timed-out call leaves one empty marker in the container's /tmp, keyed to that call alone,
    /// and gone with the container.
    static func groupKiller(_ pidFile: String) -> String {
        let marker = cancelMarker(pidFile)
        return ": > \(marker) 2>/dev/null; "
            + "[ -s \(pidFile) ] || exit 0; p=$(cat \(pidFile)); rm -f \(pidFile) \(marker); [ -n \"$p\" ] || exit 0; "
            + "kill -TERM -- -\"$p\" 2>/dev/null; "
            + "sleep \(Int(CLIProcessRunner.killGraceSeconds)); kill -KILL -- -\"$p\" 2>/dev/null; exit 0"
    }

    @discardableResult
    func remove(name: String) async -> Bool {
        _ = try? await launch(["stop", name], Self.housekeepingTimeoutSeconds)
        return (try? await launch(["delete", name], Self.housekeepingTimeoutSeconds))?.exitCode == 0
    }

    func list(prefix: String) async -> [String] {
        guard let r = try? await launch(["list", "-a", "--format", "json"], Self.housekeepingTimeoutSeconds),
              let data = r.stdout.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }
        // Each entry's identifier may be under "configuration.id" or top-level "id"/"name".
        return arr.compactMap { entry -> String? in
            if let id = entry["id"] as? String { return id }
            if let cfg = entry["configuration"] as? [String: Any], let id = cfg["id"] as? String { return id }
            return entry["name"] as? String
        }.filter { $0.hasPrefix(prefix) }
    }
}
