import Foundation
import os

/// #1729 S1: the a2a log. The release app throws stdout away, so a `print` here reached no one. It never carries task
/// text, a token, a key or a signature: task ids, states, reasons and timings only, and a peer's principal hashed.
enum A2ALog {
    static let logger = Logger(subsystem: "com.bnaylor.iris", category: "a2a")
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

    static func time(_ d: Date?) -> String { d.map { ISO8601DateFormatter().string(from: $0) } ?? "never" }

    /// The snapshot as lines, the same in Settings and `iris --a2a-status`.
    static func lines(_ s: Snapshot) -> [String] {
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
/// atomically, mode 600, every `interval` seconds, so it can still say `open` for up to `interval` after a drop; removed
/// on quit. It holds the stats and nothing else: no task text, token, key or signature.
enum A2AStatusFile {
    static let interval: Double = 5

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
