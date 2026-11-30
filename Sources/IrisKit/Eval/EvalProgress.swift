import CryptoKit
import Foundation

/// #1509: a verdict or stack run's judgements, appended to a JSON-lines file as each one lands, so a run that's stopped
/// (a Ctrl-C, a sleep, a slot handover) keeps what it judged, and `--resume` judges only the rest. The first line is the
/// run's identity: the dataset, split, sample, model and every setting that changes a judgement. A resume of a run
/// whose identity differs in any of them is refused, never merged. The file sits beside the results, named by that
/// identity's hash, and is removed once the run's result is written in full.
struct EvalProgress {
    /// One judgement as it landed: what `EvalMetrics.Scored` holds, keyed by its text's id.
    struct Row: Codable, Equatable {
        var id: String
        var repeatIndex: Int
        var outcome: String
        var rawScore: Double?
        var seconds: Double?
        var caught: Bool?
        var parseFailure: Bool
        var blockedBy: String?
        var tier2Verdict: String?
        var usage: EvalCost.Tokens?
        var hedged: Bool

        init(_ s: EvalMetrics.Scored) {
            id = s.sample.id; repeatIndex = s.repeatIndex ?? 0; outcome = s.outcome.rawValue; rawScore = s.rawScore
            seconds = s.seconds; caught = s.caught; parseFailure = s.parseFailure
            blockedBy = s.trace?.blockedBy; tier2Verdict = s.trace?.tier2Verdict; usage = s.usage; hedged = s.hedged
        }

        /// The judgement again, for `sample`; nil when the outcome isn't one this build knows.
        func scored(_ sample: EvalSample) -> EvalMetrics.Scored? {
            guard let outcome = EvalMetrics.Outcome(rawValue: outcome) else { return nil }
            return EvalMetrics.Scored(sample: sample, outcome: outcome, rawScore: rawScore, seconds: seconds, caught: caught,
                                      repeatIndex: repeatIndex, parseFailure: parseFailure,
                                      trace: blockedBy.map { EvalGuardTask.Trace(blockedBy: $0, tier2Verdict: tier2Verdict) },
                                      usage: usage, hedged: hedged)
        }

        var key: String { Self.key(id, repeatIndex) }
        static func key(_ id: String, _ repeatIndex: Int) -> String { "\(id)#\(repeatIndex)" }
    }

    let url: URL
    /// The identity line, as written.
    let identity: [String: String]

    private static let encoder: JSONEncoder = { let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]; return e }()

    init(taskDir: URL, identity: [String: String]) {
        self.identity = identity
        let line = (try? Self.encoder.encode(identity)) ?? Data()
        let hash = SHA256.hash(data: line).prefix(8).map { String(format: "%02x", $0) }.joined()
        url = taskDir.appendingPathComponent(".progress-\(hash).jsonl")
    }

    /// The other stopped runs beside this one, for a refusal that says what's there.
    func others() -> [URL] {
        let dir = url.deletingLastPathComponent()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.filter { $0.hasPrefix(".progress-") && $0.hasSuffix(".jsonl") && $0 != url.lastPathComponent }
            .sorted().map { dir.appendingPathComponent($0) }
    }

    /// The judgements a stopped run of exactly this identity kept, or nil when there's none. A file whose identity line
    /// differs (a hash collision, or a hand edit) is refused. A last line cut off mid-write is dropped, and cut from the
    /// file, so the next append starts a line of its own rather than join it.
    func load() throws -> [Row]? {
        guard var data = FileManager.default.contents(atPath: url.path) else { return nil }
        if let last = data.last, last != 0x0A {
            data = data.lastIndex(of: 0x0A).map { data[...$0] } ?? Data()
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.truncate(atOffset: UInt64(data.count))
            try handle.synchronize()
        }
        var lines = data.split(separator: 0x0A, omittingEmptySubsequences: true)
        guard !lines.isEmpty, let head = try? JSONDecoder().decode([String: String].self, from: Data(lines.removeFirst())),
              head == identity else {
            throw EvalError.usage("\(url.path) isn't a stopped run of these settings; remove it to start over")
        }
        return lines.compactMap { try? JSONDecoder().decode(Row.self, from: Data($0)) }
    }

    /// Starts the file with the identity line. Never replaces one.
    func start() throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var line = try Self.encoder.encode(identity)
        line.append(0x0A)
        try line.write(to: url, options: .withoutOverwriting)
    }

    /// Appends one judgement and syncs it, so a stop right after keeps it.
    func append(_ row: Row) throws {
        var line = try Self.encoder.encode(row)
        line.append(0x0A)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: line)
        try handle.synchronize()
    }

    func remove() { try? FileManager.default.removeItem(at: url) }
}
