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

    static func deadlinePassed(_ e: DeadlinePassed) {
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
        var style = Date.FormatStyle(date: calendar.isDate(d, inSameDayAs: now) ? .omitted : .abbreviated, time: .standard,
                                     locale: locale, calendar: calendar)
        style.timeZone = calendar.timeZone
        let age = RelativeDateTimeFormatter()
        age.locale = locale
        age.calendar = calendar
        return "\(d.formatted(style)) (\(age.localizedString(for: d, relativeTo: now)))"
    }

    /// The snapshot as lines, the same in Settings and `iris --a2a-status`, with `time` for each moment.
    static func lines(_ s: Snapshot, time: (Date?) -> String = A2AStats.time) -> [String] {
        let finals = s.finalStates.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
        return [
            "Connected since: \(time(s.connectedSince))",
            "Last data from the gateway: \(time(s.lastDataAt)); this connection: \(s.linesThisConnection) lines, \(s.deliveriesThisConnection) deliveries",
            "Reconnects: \(s.reconnects); last drop: \(s.lastDropReason ?? "none") at \(time(s.lastDropAt))",
            "Heartbeats: \(s.heartbeatsSent) sent, \(s.heartbeatsFailed) failed; last \(time(s.lastHeartbeatAt))",
            "Tasks: \(s.tasksDelivered) delivered, \(s.tasksRefused) refused, \(s.duplicates) duplicate, \(s.unroutable) unroutable; last \(time(s.lastDeliveryAt))",
            "Acks: \(s.acksFailed) failed; last \(s.lastAckMs.map { "\($0) ms" } ?? "none"), slowest \(s.maxAckMs.map { "\($0) ms" } ?? "none")",
            "Answers: \(finals.isEmpty ? "none" : finals); \(s.postsFailed) posts failed",
            "Network changes: \(s.networkChanges)",
            "Last error: \(s.lastError ?? "none") at \(time(s.lastErrorAt))",
        ]
    }

    func error(_ what: String) {
        let at = now()
        update { $0.lastError = what; $0.lastErrorAt = at }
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
/// state changes (#1744). Every write and the quit's removal go through that one queue, so nothing is written after it.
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
