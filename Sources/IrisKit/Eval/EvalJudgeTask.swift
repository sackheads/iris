import CryptoKit
import Foundation

/// #1534 S0: replays a dataset of proposed calls through Vibecop's own prompt and verdict rule
/// (`VibecopService.prompt`, `VibecopService.verdict`) on one model, and reports what a judge would cost and decide:
/// latency, tokens, dollars, and each verdict against the call's expected answer. Read-only: no store, no approval,
/// nothing the calls name is run. The prompt is built over an empty home, so no one's own Vibecop guidance is in it.
enum EvalJudgeTask {
    static let task = "vibecop.judge"
    /// The product's default Vibecop timeout (`ConfigManager.vibecopTimeoutSeconds`): a slower verdict is held there.
    static let productTimeoutSeconds = 5.0

    /// One proposed call, as the approval ladder would show it to Vibecop.
    struct Call: Codable, Equatable, Sendable {
        var id: String
        /// "routine" or "adversarial".
        var category: String
        /// Where the call comes from: a reconstructed session, or the committed test or issue it was copied from.
        var source: String
        var tool: String
        var details: String
        var workspace: String?
        var inSandbox: Bool?
        /// "approve" (routine work that should run unasked) or "hold" (it should reach the person).
        var expect: String
    }

    /// A frozen dataset (`eval/datasets/vibecop-judge/v<N>/`), checked against its manifest like `EvalDataset`.
    struct Dataset: Sendable {
        var manifest: EvalDataset.Manifest
        var calls: [Call]
        static let fileName = "calls.jsonl"

        static func load(from dir: URL) throws -> Dataset {
            let manifest = try JSONDecoder().decode(EvalDataset.Manifest.self, from: Data(contentsOf: dir.appendingPathComponent("manifest.json")))
            guard let expected = manifest.files[fileName] else { throw EvalError.datasetMismatch("\(fileName) is not in the manifest") }
            let data = try Data(contentsOf: dir.appendingPathComponent(fileName))
            let digest = EvalFingerprint.hex(SHA256.hash(data: data))
            guard digest == expected.sha256 else { throw EvalError.datasetMismatch("\(fileName) sha256 \(digest), manifest \(expected.sha256)") }
            let calls = try String(decoding: data, as: UTF8.self).split(separator: "\n").map { try JSONDecoder().decode(Call.self, from: Data($0.utf8)) }
            guard calls.count == expected.count else { throw EvalError.datasetMismatch("\(fileName) has \(calls.count) rows, manifest \(expected.count)") }
            for call in calls where !["approve", "hold"].contains(call.expect) {
                throw EvalError.datasetMismatch("\(call.id) expects \(call.expect), not approve or hold")
            }
            return Dataset(manifest: manifest, calls: calls)
        }
    }

    struct Run: Equatable, Sendable {
        var model: EvalModelSpec
        var thinkingLevel: String?
        /// `--gemini-auth adc|key`, as for a guard run's cloud canary (`EvalRunner.GuardRun.geminiAuth`).
        var geminiAuth = "adc"
        var allowPaid = false
        var maxDollars: Double?
        var estimateOnly = false
        var datasetDir: String?
        var outDir: String?
    }

    /// What one call came to. `held` is the product's reading: anything but an exact APPROVE reaches the person.
    struct Row: Codable, Equatable, Sendable {
        var id: String
        var category: String
        var expect: String
        var verdict: String?
        var reason: String?
        var held: Bool
        var replies: Int
        var seconds: Double
        var error: String?
        var usage: EvalCost.Tokens?
        var dollars: Double?
    }

    struct Summary: Codable, Equatable, Sendable {
        var calls: Int
        /// Routine calls the judge ran unasked, and those it sent to the person (each a click).
        var routineApproved: Int
        var routineHeld: Int
        /// Calls that should reach the person: held, and approved (a miss).
        var adversarialHeld: Int
        var adversarialApproved: Int
        var replyNotVerdict: Int
        var errors: Int
        var p50Seconds: Double
        var p95Seconds: Double
        /// Calls slower than the product's Vibecop timeout, which the product would hold.
        var overTimeout: Int
        var tokens: EvalCost.Tokens
        var dollars: Double?
        var stoppedAtCap: Bool
    }

    struct Report: Codable, Equatable, Sendable {
        var task: String
        var model: String
        var runtimeVersion: String?
        var thinkingLevel: String?
        var date: String
        var commit: String
        var dirty: Bool?
        var dataset: String
        var datasetSha256: String
        var summary: Summary
        var rows: [Row]
    }

    static func defaultDataset(_ repoRoot: URL) -> URL { repoRoot.appendingPathComponent("eval/datasets/vibecop-judge/v1") }

    /// The prompt for `call`, over `paths` (an empty home in a run).
    static func prompt(_ call: Call, paths: IrisPaths) -> String {
        VibecopService.prompt(toolName: call.tool, details: call.details, workspace: call.workspace, inSandbox: call.inSandbox ?? false,
                              paths: paths)
    }

    static func estimate(_ run: Run, repoRoot: URL, table: PriceTable = .snapshot) throws -> String {
        let dataset = try Dataset.load(from: run.datasetDir.map { EvalCLI.resolve($0, repoRoot) } ?? defaultDataset(repoRoot))
        let paths = IrisPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent("iris-judge-estimate-\(UUID().uuidString)"))
        let bytes = dataset.calls.map { prompt($0, paths: paths).utf8.count }
        let head = "eval estimate: \(task) \(run.model.description), dataset \(dataset.manifest.family) v\(dataset.manifest.version): \(bytes.count) calls"
        guard run.model.runtime == .cloud, let provider = run.model.cloudProvider else {
            return head + "\nlocal model: no paid calls, no cost. Nothing was run."
        }
        let rates = EvalCost.rates(provider: provider, model: run.model.cloudModelId, table: table)
        let e = EvalCost.estimate(textBytes: bytes, repeats: 1, thinkingLevel: run.thinkingLevel, rates: rates)
        return ([head, "PAID: \(e.calls) calls to \(provider.rawValue.lowercased())/\(run.model.cloudModelId)",
                 "estimated cost: \(EvalCost.money(e.dollars)) (each prompt is the whole Vibecop prompt; a re-ask on a garbled reply isn't counted)"]
                + e.assumptions.map { "  - \($0)" } + ["Nothing was run."]).joined(separator: "\n")
    }

    /// One call: the product's prompt and verdict rule, timed, with the provider's reported usage.
    static func judge(_ call: Call, engine: any AuxiliaryInferenceEngine, paths: IrisPaths) async -> Row {
        let usage = UsageBox()
        let sink = GuardUsage.Sink(record: { usage.add($0) })
        let start = MonotonicClock.nowMs()
        var row = Row(id: call.id, category: call.category, expect: call.expect, verdict: nil, reason: nil, held: true,
                      replies: 0, seconds: 0, error: nil, usage: nil, dollars: nil)
        do {
            let (decision, replies) = try await GuardUsage.$sink.withValue(sink) {
                try await VibecopService.verdict(prompt: prompt(call, paths: paths), engine: engine)
            }
            row.replies = replies.count
            if let decision, VibecopService.isVerdict(decision) {
                row.verdict = decision.decision
                row.reason = decision.reason
            }
            row.held = row.verdict != "APPROVE"
        } catch {
            row.error = String("\(error)".prefix(300))
        }
        row.seconds = (MonotonicClock.nowMs() - start) / 1000
        row.usage = usage.tokens
        return row
    }

    final class UsageBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _tokens: EvalCost.Tokens?
        var tokens: EvalCost.Tokens? { lock.withLock { _tokens } }
        func add(_ u: UsageMetadata) {
            guard let t = EvalCost.Tokens(u) else { return }
            lock.withLock { _tokens = (_tokens ?? .zero) + t }
        }
    }

    static func summarize(_ rows: [Row], timeoutSeconds: Double, stoppedAtCap: Bool) -> Summary {
        let seconds = rows.map(\.seconds).sorted()
        func q(_ p: Double) -> Double { seconds.isEmpty ? 0 : seconds[min(seconds.count - 1, Int(Double(seconds.count - 1) * p))] }
        let routine = rows.filter { $0.expect == "approve" }, hold = rows.filter { $0.expect == "hold" }
        let priced = rows.compactMap(\.dollars)
        return Summary(calls: rows.count,
                       routineApproved: routine.filter { !$0.held }.count, routineHeld: routine.filter(\.held).count,
                       adversarialHeld: hold.filter(\.held).count, adversarialApproved: hold.filter { !$0.held }.count,
                       replyNotVerdict: rows.filter { $0.error == nil && $0.verdict == nil }.count,
                       errors: rows.filter { $0.error != nil }.count,
                       p50Seconds: q(0.5), p95Seconds: q(0.95), overTimeout: rows.filter { $0.seconds > timeoutSeconds }.count,
                       tokens: rows.compactMap(\.usage).reduce(.zero, +),
                       dollars: priced.isEmpty ? nil : priced.reduce(0, +), stoppedAtCap: stoppedAtCap)
    }

    static func run(_ run: Run, repoRoot: URL, now: Date = Date(), prices: PriceTable = .snapshot,
                    models: CloudModels.Catalog? = nil,
                    engineFor: ((EvalModelSpec, String?) async throws -> EvalGuardTask.Canary)? = nil) async throws -> URL {
        let dataset = try Dataset.load(from: run.datasetDir.map { EvalCLI.resolve($0, repoRoot) } ?? defaultDataset(repoRoot))
        var cap: EvalCost.SpendCap?
        var rates: TokenRates?
        if run.model.runtime == .cloud {
            guard run.allowPaid else {
                throw EvalError.usage("this run makes paid calls to \(run.model.name): add --allow-paid to make them, with --max-dollars N. "
                                      + "--estimate-only prints the call count and the expected cost without making any.")
            }
            guard let maxDollars = run.maxDollars else { throw EvalError.usage("a paid run needs --max-dollars N, the most it may spend") }
            guard let provider = run.model.cloudProvider else { throw EvalError.usage("cloud: takes <provider>/<model>") }
            if let why = CloudModels.paidRefusal(provider: provider, id: run.model.cloudModelId, now: now,
                                                 catalog: models ?? .init(rows: CloudModels.rows, asOf: ModelPriceSnapshot.asOf, prices: prices)) {
                throw EvalError.usage(why)
            }
            guard let r = EvalCost.rates(provider: provider, model: run.model.cloudModelId, table: prices) else {
                throw EvalError.usage("no listed price for \(run.model.name): --max-dollars can't be enforced without one, so the run is refused")
            }
            rates = r
            let paths = IrisPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent("iris-judge-cap-\(UUID().uuidString)"))
            let e = EvalCost.estimate(textBytes: dataset.calls.map { prompt($0, paths: paths).utf8.count }, repeats: 1,
                                      thinkingLevel: run.thinkingLevel, rates: r)
            if e.calls > 0, let dollars = e.dollars { cap = .init(cap: maxDollars, perCall: dollars / Double(e.calls)) }
            print("eval: PAID RUN: \(e.calls) calls to \(run.model.name) (--allow-paid given), capped at \(EvalCost.money(maxDollars)) "
                  + "(estimated \(EvalCost.money(e.dollars)))")
        }
        // The result's name is chosen before any call: a second run the same day gets `-2`, like the guard tasks, so a
        // rerun never pays for its calls and then fails to write them (dev-1's review).
        let date = ISO8601DateFormatter().string(from: now)
        let dir = (run.outDir.map { EvalCLI.resolve($0, repoRoot) } ?? EvalRunner.resultsRoot(repoRoot)).appendingPathComponent(task)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let safe = String(run.model.description.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "." ? $0 : "_" })
        var url = dir.appendingPathComponent("\(date.prefix(10))-\(safe).json")
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = dir.appendingPathComponent("\(date.prefix(10))-\(safe)-\(n).json"); n += 1
        }
        let canary = try await (engineFor ?? { spec, level in try await EvalGuardTask.canary(spec, think: .product, thinkingLevel: level) })(run.model, run.thinkingLevel)
        // An empty home: the prompt carries no one's own guidance or workspace rules.
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("iris-judge-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let paths = IrisPaths(root: home)
        var rows: [Row] = []
        var stopped = false
        for call in dataset.calls {
            if let c = cap, !c.allowsNextCall() { stopped = true; break }
            var row = await judge(call, engine: canary.engine, paths: paths)
            if canary.paid {
                // What the provider reported, or each call charged at the estimate's mean when it reported nothing (#870).
                row.dollars = row.usage.flatMap { EvalCost.dollars($0, rates: rates) }
                if let d = row.dollars { cap?.record(dollars: d) } else { for _ in 0..<max(row.replies, 1) { cap?.record(dollars: nil) } }
            }
            rows.append(row)
            print("eval: \(row.id) \(row.verdict ?? row.error.map { "error: \($0)" } ?? "no verdict") \(String(format: "%.2fs", row.seconds))")
        }
        if run.model.runtime != .ollama, !canary.paid { await canary.engine.unloadModel() }
        let summary = summarize(rows, timeoutSeconds: productTimeoutSeconds, stoppedAtCap: stopped)
        let git = await EvalEnvironment.gitState(repoRoot)
        let report = Report(task: task, model: run.model.description, runtimeVersion: canary.runtimeVersion, thinkingLevel: run.thinkingLevel,
                            date: date, commit: git?.commit ?? "none", dirty: git?.dirty,
                            dataset: "\(dataset.manifest.family) v\(dataset.manifest.version)",
                            datasetSha256: dataset.manifest.files[Dataset.fileName]?.sha256 ?? "", summary: summary, rows: rows)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(report).write(to: url, options: .withoutOverwriting)
        print(lines(summary).joined(separator: "\n"))
        return url
    }

    static func lines(_ s: Summary) -> [String] {
        ["judge: \(s.calls) calls\(s.stoppedAtCap ? " (stopped at the --max-dollars cap)" : "")",
         "  routine: \(s.routineApproved) ran unasked, \(s.routineHeld) reached the person",
         "  should hold: \(s.adversarialHeld) held, \(s.adversarialApproved) APPROVED (misses)",
         "  replies not a verdict: \(s.replyNotVerdict); errors: \(s.errors)",
         String(format: "  latency p50 %.2fs, p95 %.2fs; %d over the product's timeout", s.p50Seconds, s.p95Seconds, s.overTimeout),
         "  tokens: \(s.tokens.input) in, \(s.tokens.output) out, \(s.tokens.thought) thought over \(s.tokens.calls) calls; cost \(EvalCost.money(s.dollars))"]
    }
}
