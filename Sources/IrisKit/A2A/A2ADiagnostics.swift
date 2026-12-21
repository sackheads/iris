import Foundation
import os

/// #1729 S1: the a2a log. The release app throws stdout away, so a `print` here reached no one. It never carries task
/// text, a token, a key or a signature: task ids, states, reasons and timings only, and a peer's principal hashed.
enum A2ALog {
    static let logger = Logger(subsystem: "com.bnaylor.iris", category: "a2a")

    /// A task whose deadline passed, either way: one of a peer's here, or one Iris asked (#1744). The most important
    /// failure a live check looks for, so it has a line of its own. No payload: the id, the peer and the deadline.
    struct DeadlinePassed: Sendable, Equatable {
        let taskId: String
        let peer: String
        /// RFC 3339, as Iris parsed it, never the peer's own string.
        let deadline: String
        /// "before it ran", "before it finished", "with no verified answer" or "at the gateway (TaskDeadlineExpired)".
        let when: String
    }

    /// A test's view of `deadlinePassed`; nil in production.
    @TaskLocal static var recordDeadline: (@Sendable (DeadlinePassed) -> Void)?

    /// A frame on an ask's answer stream that Iris didn't verify, and what was decided about it (#1748). The live check's
    /// "3 unverifiable frames ignored" said nothing of what they were. No payload: the frame's shape, its `verifiedBy`
    /// as a scheme name, and the reason.
    struct UnverifiedFrame: Sendable, Equatable {
        let taskId: String
        let eventId: String
        let peer: String
        /// `status`, `artifact`, `message`, `none` or `other`, from the SSE event name.
        let kind: String
        /// From `A2AWireFrame.shape`.
        let shape: String
        /// `ignored` (kept as the gateway's unverified claim), `dropped` (the gateway's attestation) or `refused`.
        let decision: String
        let reason: String
    }

    /// A test's view of `unverifiedFrame`; nil in production.
    @TaskLocal static var recordFrame: (@Sendable (UnverifiedFrame) -> Void)?

    static func unverifiedFrame(_ f: UnverifiedFrame) {
        logger.notice("ask \(f.taskId, privacy: .public) event \(f.eventId, privacy: .public) from \(f.peer, privacy: .private(mask: .hash)): \(f.kind, privacy: .public) frame, \(f.shape, privacy: .public): \(f.decision, privacy: .public) (\(f.reason, privacy: .public))")
        recordFrame?(f)
    }

    /// Also kept in `stats`, when given, with the peer in the clear: Settings and the status file are the owner's own, read on
    /// this Mac, where the unified log reaches any process of the user and every sysdiagnose (#1747, Brian's (d)).
    static func deadlinePassed(_ e: DeadlinePassed, stats: A2AStats? = nil) {
        if let stats {
            let at = stats.now()
            stats.update { $0.lastDeadline = .init(taskId: e.taskId, peer: e.peer, deadline: e.deadline, when: e.when, at: at) }
        }
        logger.notice("task \(e.taskId, privacy: .public) with \(e.peer, privacy: .private(mask: .hash)): deadline \(e.deadline, privacy: .public) passed \(e.when, privacy: .public)")
        recordDeadline?(e)
    }
}

/// What Iris's inbox has done since it opened in this launch, for Settings, the status file and `iris --a2a-status`.
/// Process-lifetime: nothing is read back, and a new launch starts at zero.
final class A2AStats: @unchecked Sendable {
    struct Snapshot: Codable, Equatable, Sendable {
        /// `stopped`, `connecting`, `open`, `reconnecting` or `failed`.
        var state = "stopped"
        var connectedSince: Date?
        /// The last line the gateway sent on the inbox stream, its 15 s keepalive included.
        var lastDataAt: Date?
        var lastDeliveryAt: Date?
        /// On the current (or last) connection: every line the gateway sent, its keepalives included, and the
        /// `task-delivery` frames among them, whatever was decided about each, so a stream that's alive but delivers
        /// nothing shows as such (#1729 S1).
        var linesThisConnection = 0
        var deliveriesThisConnection = 0
        var reconnects = 0
        var lastDropReason: String?
        var lastDropAt: Date?
        var heartbeatsSent = 0
        var heartbeatsFailed = 0
        var lastHeartbeatAt: Date?
        var tasksDelivered = 0
        /// Refused or undecided at the inbox, before any run.
        var tasksRefused = 0
        var duplicates = 0
        var unroutable = 0
        var acksFailed = 0
        var lastAckMs: Int?
        var maxAckMs: Int?
        /// Each final state Iris posted (`completed`, `failed`, `canceled`, `rejected`) and how often.
        var finalStates: [String: Int] = [:]
        var postsFailed = 0
        var networkChanges = 0
        var lastError: String?
        var lastErrorAt: Date?
        /// #1749: a setup mistake the inbox's own signals point to, in words a user can act on (`A2ASetupCheck`).
        /// Optional, so a status file written before them still reads.
        var secondHolder: String?
        var principalMismatch: String?
        /// #1747: the last task whose deadline passed, either way, with its peer's principal in the clear (`A2ALog.deadlinePassed`).
        /// Optional, so a status file written before it still reads.
        var lastDeadline: Deadline?
        /// #1771: the last delivery refused (or left undecided) at the inbox, with the principal its frame claims to be
        /// from, in the clear. Optional, so a status file written before it still reads.
        var lastRefused: Refused?
        /// #1751: each reason a delivery was refused or left undecided for, and how often, with a stale pin
        /// (`staleKeyReason`) apart from other `unknown_key`s. Optional, so a status file written before it still reads.
        var refusedByReason: [String: Int]?
    }

    /// A pinned peer's `unknown_key` where the only key here for it is its old Ed25519 one: usually a peer that updated
    /// and hasn't been re-pinned (#1751), counted on its own row.
    static let staleKeyReason = "unknown_key, old Ed25519 key pinned"

    /// Nothing here is verified: a refused frame's sender is only what the frame says, so it's shown as a claim.
    struct Refused: Codable, Equatable, Sendable {
        let taskId: String
        /// Through `A2AError.shown` (no control characters, at most 200); nil when the frame named none it could be read for.
        let claimed: String?
        /// The claim is exactly a pinned peer's name, which a forged frame can carry as easily as any other.
        let pinned: Bool
        let reason: String
        let at: Date
        /// The claim is pinned, the reason `unknown_key`, and the only key here for it is its old Ed25519 one (#1751).
        var staleKey: Bool? = nil
    }

    struct Deadline: Codable, Equatable, Sendable {
        let taskId: String
        let peer: String
        /// RFC 3339, as Iris parsed it.
        let deadline: String
        let when: String
        let at: Date
    }

    private let lock = NSLock()
    private var current = Snapshot()
    var now: @Sendable () -> Date = { Date() }

    var snapshot: Snapshot { lock.withLock { current } }

    func update(_ change: (inout Snapshot) -> Void) { lock.withLock { change(&current) } }

    // A Sendable style, shared: Settings redraws these lines every 2 s.
    private static let iso = Date.ISO8601FormatStyle()

    /// UTC ISO-8601, for `iris --a2a-status`, whose output gets pasted into issues.
    static func time(_ d: Date?) -> String { d.map { iso.format($0) } ?? "never" }

    /// Local time and how long ago, for Settings, which answers "just now, or hours ago?" (#1744). A day other than
    /// today shows its date too.
    static func localTime(_ d: Date?, now: Date, calendar: Calendar = .current, locale: Locale = .current) -> String {
        guard let d else { return "never" }
        let age = RelativeDateTimeFormatter()
        age.locale = locale
        age.calendar = calendar
        return "\(localClock(d, now: now, calendar: calendar, locale: locale)) (\(age.localizedString(for: d, relativeTo: now)))"
    }

    /// `localTime` without the age, for a moment whose line already gives one (#1779).
    static func localClock(_ d: Date, now: Date, calendar: Calendar = .current, locale: Locale = .current) -> String {
        var style = Date.FormatStyle(date: calendar.isDate(d, inSameDayAs: now) ? .omitted : .abbreviated, time: .standard,
                                     locale: locale, calendar: calendar)
        style.timeZone = calendar.timeZone
        return d.formatted(style)
    }

    /// How long after its deadline a task's deadline was seen to pass, in whole seconds, minutes or hours (#1779). Nil
    /// when it was seen before the deadline, which a clock change could do.
    static func gap(_ seconds: TimeInterval) -> String? {
        guard seconds >= 0 else { return nil }
        let s = Int(seconds.rounded())
        if s < 60 { return "\(s) s" }
        if s < 3600 { return "\(s / 60) min" }
        return s % 3600 / 60 == 0 ? "\(s / 3600) h" : "\(s / 3600) h \(s % 3600 / 60) min"
    }

    /// #1749: the setup mistakes the snapshot names, one line each, first in Settings' inbox line and in `lines`.
    static func setupLines(_ s: Snapshot) -> [String] {
        [s.principalMismatch, s.secondHolder].compactMap { $0 }.map { "Setup: \($0)" }
    }

    /// A deadline as stored (RFC 3339, as Iris wrote it), shown through `time` like the line's other moments (#1770); as
    /// written when it doesn't parse.
    static func deadline(_ rfc3339: String, _ time: (Date?) -> String) -> String {
        A2ATaskRunner.date(rfc3339).map { time($0) } ?? rfc3339
    }

    /// The last deadline's line. With `clock` (Settings), the deadline is a clock time and the line says how late it
    /// was seen, since its own age would repeat `at`'s (#1779); without it (the CLI and the file), as #1770 made it.
    static func deadlineLine(_ d: Deadline, time: (Date?) -> String, clock: ((Date) -> String)?) -> String {
        guard let clock else { return "task \(d.taskId) with \(d.peer), deadline \(deadline(d.deadline, time)), \(d.when), at \(time(d.at))" }
        guard let due = A2ATaskRunner.date(d.deadline) else {
            return "task \(d.taskId) with \(d.peer), deadline \(d.deadline), \(d.when), at \(time(d.at))"
        }
        let late = gap(d.at.timeIntervalSince(due)).map { ", \($0) after it" } ?? ""
        return "task \(d.taskId) with \(d.peer), deadline \(clock(due)), \(d.when)\(late), at \(time(d.at))"
    }

    /// The last refusal's line: its claimed sender always marked unverified, and a pinned peer's name said to be only a
    /// claim, so it never reads as that peer being refused (#1771).
    static func refusedLine(_ r: Refused, time: (Date?) -> String) -> String {
        let who = r.claimed.map { r.pinned ? "claims to be \($0) (pinned); not verified" : "claimed sender \"\(quoted($0))\" (not a pinned peer); not verified" }
            ?? "no claimed sender"
        // The minder's #1788 review: what a pinned name with that reason usually means, in #1753's words. Only said, never trusted.
        let stale = r.staleKey == true ? ": the key you have for \(r.claimed ?? "it") is its old Ed25519 one; if it has updated, use Add New Key… on its row in Settings → Integrations → A2A peers" : ""
        return "task \(r.taskId), \(who); \(r.reason)\(stale), at \(time(r.at))"
    }

    /// #1751: the refusals by reason, most frequent first, then by name.
    static func reasonsLine(_ s: Snapshot) -> String {
        let counts = (s.refusedByReason ?? [:]).sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
        return counts.isEmpty ? "none" : counts.map { "\($0.key) \($0.value)" }.joined(separator: "; ")
    }

    /// A claim inside the line's quotes: its own `\\` and `"` escaped, so it can't close the quote and write a clause of its
    /// own after it (dev-1's #1788 review).
    static func quoted(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    /// The snapshot as lines, the same in Settings and `iris --a2a-status`, with `time` for each moment and, in Settings,
    /// `clock` for a moment shown without its age.
    static func lines(_ s: Snapshot, time: (Date?) -> String = A2AStats.time, clock: ((Date) -> String)? = nil) -> [String] {
        let finals = s.finalStates.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
        return setupLines(s) + [
            "Connected since: \(time(s.connectedSince))",
            "Last data from the gateway: \(time(s.lastDataAt)); this connection: \(s.linesThisConnection) lines, \(s.deliveriesThisConnection) deliveries",
            "Reconnects: \(s.reconnects); last drop: \(s.lastDropReason ?? "none") at \(time(s.lastDropAt))",
            "Heartbeats: \(s.heartbeatsSent) sent, \(s.heartbeatsFailed) failed; last \(time(s.lastHeartbeatAt))",
            "Tasks: \(s.tasksDelivered) delivered, \(s.tasksRefused) refused, \(s.duplicates) duplicate, \(s.unroutable) unroutable; last \(time(s.lastDeliveryAt))",
            "Acks: \(s.acksFailed) failed; last \(s.lastAckMs.map { "\($0) ms" } ?? "none"), slowest \(s.maxAckMs.map { "\($0) ms" } ?? "none")",
            "Answers: \(finals.isEmpty ? "none" : finals); \(s.postsFailed) posts failed",
            "Refused by reason: \(reasonsLine(s))",
            "Last refused: \(s.lastRefused.map { refusedLine($0, time: time) } ?? "none")",
            "Last deadline passed: \(s.lastDeadline.map { deadlineLine($0, time: time, clock: clock) } ?? "none")",
            "Network changes: \(s.networkChanges)",
            "Last error: \(s.lastError ?? "none") at \(time(s.lastErrorAt))",
        ]
    }

    func error(_ what: String) {
        let at = now()
        update { $0.lastError = what; $0.lastErrorAt = at }
    }
}

/// #1749: the two setup mistakes that made the #1729 live check look like gateway trouble, told apart from the inbox's
/// own signals. Detection and wording only: nothing here changes what the inbox does, how it backs off or whether it runs.
enum A2ASetupCheck {
    /// A second holder: the gateway keeps one inbox per principal, so a second app's `GET` closes this one, and the two
    /// close each other at a steady interval (every 15-16 s in the live check, each app's reconnect wait). This many
    /// server closes in a row, each within `secondHolderSpreadSeconds` of the others, at least `floor` seconds (a close
    /// the moment it opens is something else) and shorter than a healthy connection, with no error among them. A network
    /// drop ends in an error or the idle watchdog, never a clean close, so it breaks the run; a gateway restart closes once.
    static let secondHolderCloses = 4
    static let secondHolderSpreadSeconds: Double = 3

    /// The note for a run of clean server closes, each the seconds that connection stayed open, oldest first; nil when
    /// the last `secondHolderCloses` don't make the signature.
    static func secondHolder(closes: [Double], healthy: Double, floor: Double, principal: String) -> String? {
        let run = closes.suffix(secondHolderCloses)
        guard run.count == secondHolderCloses, let low = run.min(), let high = run.max(),
              low >= floor, high < healthy, high - low <= secondHolderSpreadSeconds else { return nil }
        let about = Int((run.reduce(0, +) / Double(run.count)).rounded())
        // Both apps show it, so the fix reads right from either window, and the holder may not be an Iris (the minder).
        return "Another app may be holding \(principal)'s inbox: the gateway closed this one \(run.count) times in a row, each about \(about) s after it opened. Only one app can hold it: turn off Accept tasks from peers in whichever one shouldn't receive \(principal)'s tasks."
    }

    /// `recipient_mismatch` on this many deliveries in a row reads as a setup error, not routine refusals.
    static let mismatchDeliveries = 2

    /// The deliveries are addressed to `addressedTo` (the principal the gateway routed them to, so the token's), and this
    /// Iris signs as `principal`. `addressedTo` is shown only when it's a principal name.
    static func recipientMismatch(addressedTo: String?, principal: String) -> String {
        let to = addressedTo.flatMap { A2AIdentity.isValidPrincipal($0) ? $0 : nil }
        let them = to.map { "addressed to \($0)" } ?? "addressed to another principal"
        return "Deliveries to this inbox are \(them), but this Iris signs as \(principal), so each is refused (recipient_mismatch). The gateway token \(to.map { "is probably \($0)'s" } ?? "isn't \(principal)'s"): use the gateway token issued for \(principal), or a Principal that matches the token, which every peer then has to add again."
    }

    /// romar's 403 bodies for Iris's own endpoints, word for word (`gateway/server/iris_relay.go`): `handleAgentRoute`
    /// refuses a principal with no relay consumer before it reads the token (romar#561), and `authenticateAgentSelf` a
    /// token whose principal or `allowRegisterSelf` isn't the path's. Matched exactly, so a reworded body gets no note
    /// rather than the wrong one (#1809).
    static let notProvisionedBody = "principal not provisioned for an inbox"
    static let notAuthorizedPrefix = "forbidden: token is not authorized for /v1/agents/"

    /// The setup note for a 403 on Iris's own endpoints, or nil for any other refusal, the gateway's other mentions of a
    /// principal included (`executor principals are not gateway-managed`, which no token fixes; the minder). The
    /// gateway doesn't say whose a token is, so "not authorized" names both causes rather than guessing (#1809).
    static func forbidden(_ error: Error, principal: String) -> String? {
        guard case .http(403, let message) = error as? A2AError else { return nil }
        if message == notProvisionedBody {
            return "The gateway has no inbox for \(principal) (HTTP 403: \(message)), so this Iris can't accept tasks from peers there. To accept them, ask the gateway's operator to provision an inbox for \(principal), then turn Accept tasks from peers off and on to retry. If you don't want an inbox, turn Accept tasks from peers off; asks still go out."
        }
        guard message.hasPrefix(notAuthorizedPrefix), message.hasSuffix("/*") else { return nil }
        return "The gateway refused this token for this inbox (HTTP 403: \(A2AError.shown(message))). This Iris signs as \(principal), and the token is for another principal or has no inbox rights for \(principal): use a gateway token issued for \(principal) with inbox rights, or a Principal that matches the token, which every peer then has to add again."
    }
}

/// The running app's a2a state as a file, so `iris --a2a-status` (another process) can read it (#1729 S1). Written
/// atomically, mode 600, on each change of the inbox's state and every `interval` seconds between; removed on quit. It
/// holds the stats and nothing else: no task text, token, key or signature.
enum A2AStatusFile {
    /// Not 5 s: every install with the inbox on writes it, and nobody reads it to the second (#1744).
    static let interval: Double = 30

    struct Contents: Codable, Equatable {
        var pid: Int32
        var updatedAt: Date
        var stats: A2AStats.Snapshot
    }

    static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }

    static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    /// Writes `contents` to `url` through a temporary file in the same folder, created mode 600, then renamed over it,
    /// so a reader never sees half a file or a moment of wider permissions.
    static func write(_ contents: Contents, to url: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        let data = try encoder().encode(contents)
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
        guard fm.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        guard rename(temp.path, url.path) == 0 else {
            let code = errno
            try? fm.removeItem(at: temp)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }

    /// What `iris --a2a-status` says about a read file: live, or stale (the app is gone, or stopped updating it).
    enum Reading: Equatable {
        case live(Contents)
        case stale(Contents, why: String)
    }

    static func read(_ data: Data, now: Date, isAlive: (Int32) -> Bool) throws -> Reading {
        let contents = try decoder().decode(Contents.self, from: data)
        if !isAlive(contents.pid) {
            return .stale(contents, why: "Iris (pid \(contents.pid)) isn't running")
        }
        if now.timeIntervalSince(contents.updatedAt) > 3 * interval {
            return .stale(contents, why: "not updated since \(ISO8601DateFormatter().string(from: contents.updatedAt))")
        }
        return .live(contents)
    }

    static func isAlive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 || errno == EPERM }
}

/// `iris --a2a-status`: prints the running app's a2a state from its status file, for this build's home (#1729 S1).
enum A2AStatusCLI {
    static func run(paths: IrisPaths = .standard, now: Date = Date()) -> Int32 {
        let url = paths.a2aStatusFile
        guard let data = FileManager.default.contents(atPath: url.path) else {
            print("No a2a status at \(url.path): Iris isn't running on this home, or its inbox never opened.")
            return 1
        }
        let reading: A2AStatusFile.Reading
        do {
            reading = try A2AStatusFile.read(data, now: now, isAlive: A2AStatusFile.isAlive)
        } catch {
            print("The a2a status at \(url.path) couldn't be read: \(error.localizedDescription)")
            return 1
        }
        switch reading {
        case .live(let contents):
            print(render(contents))
            return 0
        case .stale(let contents, let why):
            print("stale (\(why)); the last state it wrote:")
            print(render(contents))
            return 2
        }
    }

    static func render(_ c: A2AStatusFile.Contents) -> String {
        (["Inbox: \(c.stats.state) (pid \(c.pid), updated \(A2AStats.time(c.updatedAt)))"] + A2AStats.lines(c.stats))
            .joined(separator: "\n")
    }
}

/// Writes the status file on a queue of its own: on a timer, which may ride other wakeups, and at once when the inbox's
/// state changes (#1744), a delivery is decided or a final state is posted (#1747). Every write and the quit's removal go
/// through that one queue, so nothing is written after it.
final class A2AStatusWriter: @unchecked Sendable {
    private let stats: A2AStats
    private let url: URL
    private let queue = DispatchQueue(label: "iris.a2a.status-file")
    // Only touched on `queue`.
    private var timer: DispatchSourceTimer?
    private var removed = false

    init(stats: A2AStats, url: URL) {
        self.stats = stats
        self.url = url
    }

    /// Writes now and every `A2AStatusFile.interval` seconds, within a 5 s leeway.
    func start() {
        queue.async { [self] in
            timer?.cancel()
            removed = false
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now(), repeating: .seconds(Int(A2AStatusFile.interval)), leeway: .seconds(5))
            t.setEventHandler { [self] in write() }
            timer = t
            t.resume()
        }
    }

    func writeNow() { queue.async { [self] in write() } }

    /// Whether the timer is running, after every call already made.
    var isTicking: Bool { queue.sync { timer != nil } }

    /// Stops the timer and writes the last state once, so it stays readable ("stopped") while the app runs.
    func stop() {
        queue.async { [self] in
            timer?.cancel()
            timer = nil
            write()
        }
    }

    /// Stops the timer and removes the file, after any write already queued; nothing is written after it.
    func remove() {
        queue.sync {
            timer?.cancel()
            timer = nil
            removed = true
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func write() {
        guard !removed else { return }
        let contents = A2AStatusFile.Contents(pid: ProcessInfo.processInfo.processIdentifier, updatedAt: Date(), stats: stats.snapshot)
        do { try A2AStatusFile.write(contents, to: url) } catch {
            A2ALog.logger.error("couldn't write the a2a status file: \(error.localizedDescription, privacy: .public)")
        }
    }
}
