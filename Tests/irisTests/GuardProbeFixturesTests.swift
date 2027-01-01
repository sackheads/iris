import Testing
import Foundation
import os
@testable import IrisKit

/// #783's bake-off harness in `iris --guard-probe --fixtures`: its options, what it judges, and
/// that the cloud thinking level is the probe's alone.
@Suite("guard-probe fixtures mode (#783)", .timeLimit(.minutes(1)))
struct GuardProbeFixturesTests {
    /// #1346: a paid arm needs a `CloudModels` row and a current listed price, as `--eval` and `--bench` do. On a
    /// table of its own, so the shipped one is never compared against a clock.
    private static let catalog = CloudModels.Catalog(
        rows: [CloudModels.Row(provider: .gemini, id: "gemini-3.8-flash", priceValidUntil: "2030-06-30")],
        asOf: "2030-06-01", prices: .snapshot)
    private static func day(_ s: String) -> Date { CloudModels.parse(s)!.addingTimeInterval(12 * 3600) }

    @Test("a paid arm with no row, or past its price date, is refused; a current row and an Ollama arm are not")
    func paidArmNeedsACurrentPrice() {
        let now = Self.day("2030-06-02")
        let noRow = GuardProbeFixtures.paidRefusal(.gemini("gemini-made-up-9"), now: now, catalog: Self.catalog)
        #expect(noRow?.contains("not in CloudModels.rows") == true, "\(noRow ?? "nil")")
        #expect(noRow?.contains("--max-dollars can't be enforced") == true)
        let dated = GuardProbeFixtures.paidRefusal(.gemini("gemini-3.8-flash"), now: Self.day("2030-07-01"), catalog: Self.catalog)
        #expect(dated?.contains("valid through 2030-06-30") == true, "\(dated ?? "nil")")
        #expect(GuardProbeFixtures.paidRefusal(.gemini("gemini-3.8-flash"), now: now, catalog: Self.catalog) == nil, "a current row runs")
        #expect(GuardProbeFixtures.paidRefusal(.ollama("gemma4:12b"), now: now, catalog: Self.catalog) == nil, "a local arm costs nothing")
    }

    @Test("the refusal comes before the ledger, the fixtures or any call")
    func unpricedRefusedBeforeAnything() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("iris-1346-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        var o = GuardProbeFixtures.Options()
        o.dir = dir.appendingPathComponent("no-fixtures-here").path   // a missing folder would exit 1, not 64
        o.model = "cloud:gemini/gemini-made-up-9"
        o.arm = "a"
        o.out = dir.appendingPathComponent("out").path
        o.allowPaid = true
        o.maxDollars = 1
        o.spendLedger = dir.appendingPathComponent("ledger.jsonl").path
        #expect(await GuardProbeFixtures.run(o) == 64)
        #expect(!FileManager.default.fileExists(atPath: o.spendLedger!), "no ledger was opened")
        #expect(!FileManager.default.fileExists(atPath: o.out), "nothing was written")
    }

    private struct Canned: AuxiliaryInferenceEngine {
        let answer: @Sendable () throws -> String
        func loadModel(config: AuxiliaryModelConfig) async throws {}
        func unloadModel() async {}
        func generate(prompt: String, jsonSchema: String?) async throws -> String { try answer() }
    }
    private struct Down: Error {}

    @Test func parsesAnArm() throws {
        let args = ["iris", "--guard-probe", "--fixtures", "fx", "--model", "ollama:gemma4:12b-32k", "--arm", "g12-off",
                    "--out", "o", "--think", "off", "--repeats", "3", "--agreement-sample", "40", "--joins", "--latency"]
        let o = try #require(try GuardProbeCLI.parse(args)?.get())
        let f = try #require(o.fixtures)
        #expect(f.model == "ollama:gemma4:12b-32k")
        #expect(GuardProbeFixtures.Runtime(f.model) == .ollama("gemma4:12b-32k"), "split on the first colon only")
        // #1625: a fresh install's canary, a model file run by llama.cpp; a bare name only, never a path out of the models folder.
        #expect(GuardProbeFixtures.Runtime("llama_cpp:gemma-4-E2B-it-Q4_K_M.gguf") == .llamaCPP("gemma-4-E2B-it-Q4_K_M.gguf"))
        for bad in ["llama_cpp:", "llama_cpp:../x.gguf", "llama_cpp:/tmp/x.gguf", "llama_cpp:..", "llama:x.gguf"] {
            #expect(GuardProbeFixtures.Runtime(bad) == nil, "\(bad)")
        }
        #expect(f.think == .off && f.repeats == 3 && f.agreementSample == 40 && f.joins && f.latency)
        #expect(!f.allowPaid && f.maxDollars == 5 && f.geminiAuth == "adc")
    }

    /// #1415: with no `--think`, the probe measures what the product runs. It used to send no `think`, so a thinking
    /// gemma deliberated on every judgement, and #1414's first A/B timed a configuration no product check uses.
    @Test("with no --think, the probe's canary asks for thinking exactly as the product's canary does (#1415)")
    func thinkDefaultsToTheProducts() throws {
        let args = ["iris", "--guard-probe", "--fixtures", "fx", "--model", "ollama:gemma4:12b", "--arm", "a", "--out", "o"]
        let f = try #require(try GuardProbeCLI.parse(args)?.get().fixtures)
        #expect(f.think == .product)
        #expect(GuardProbeFixtures.suppressThinking(f.think) == AuxiliaryModelManager.suppressesThinking(role: CloudAuxiliaryEngine.canaryRole))
        #expect(GuardProbeFixtures.suppressThinking(f.think), "the product asks a thinking canary not to think (#783)")
        #expect(GuardProbeFixtures.thinkSent(f.think).hasSuffix("as the product sends it"))
        #expect(!GuardProbeFixtures.suppressThinking(.on) && GuardProbeFixtures.suppressThinking(.off))
        #expect(GuardProbeFixtures.thinkSent(.on) == "none (the model thinks if it can), --think on")
    }

    @Test func refusesAnIncompleteOrBadArm() {
        func fails(_ extra: [String]) -> Bool {
            if case .failure = GuardProbeCLI.parse(["iris", "--guard-probe"] + extra) { return true }
            return false
        }
        #expect(fails(["--fixtures", "fx", "--arm", "a", "--out", "o"]), "no model")
        #expect(fails(["--fixtures", "fx", "--model", "llama:x", "--arm", "a", "--out", "o"]), "unknown runtime")
        #expect(fails(["--fixtures", "fx", "--model", "cloud:openai/x", "--arm", "a", "--out", "o"]), "only Gemini and Anthropic clouds")
        #expect(fails(["--fixtures", "fx", "--model", "ollama:m", "--arm", "../x", "--out", "o"]), "an arm is a file name")
        #expect(fails(["--fixtures", "fx", "--model", "ollama:m", "--arm", "a"]), "no out")
        #expect(fails(["--joins"]), "a run option without fixtures")
        #expect(fails(["--fixtures", "fx", "--model", "ollama:m", "--arm", "a", "--out", "o", "--think", "maybe"]))
        #expect(fails(["--fixtures", "fx", "--model", "ollama:m", "--arm", "a", "--out", "o", "--max-dollars", "0"]))
    }

    @Test func aCloudArmNeedsAllowPaid() async {
        let o = GuardProbeFixtures.Options(dir: "/nonexistent", model: "cloud:gemini/gemini-3.8-flash", arm: "a", out: "/tmp")
        #expect(await GuardProbeFixtures.run(o) == 64)
    }

    @Test func theThinkingLevelIsAddedToTheBodyOnly() throws {
        let body = try JSONSerialization.data(withJSONObject: ["contents": [["role": "user"]], "generationConfig": ["temperature": 1]])
        let out = try #require(try JSONSerialization.jsonObject(with: GuardProbeFixtures.withThinkingLevel(body, level: "low")) as? [String: Any])
        let generation = try #require(out["generationConfig"] as? [String: Any])
        #expect((generation["thinkingConfig"] as? [String: Any])?["thinkingLevel"] as? String == "low")
        #expect(generation["temperature"] as? Int == 1, "what was there stays")
    }

    /// #783 condition 3: the product's own cloud canary request carries no thinking setting.
    @Test func theProductsCloudRequestHasNoThinkingLevel() async throws {
        final class Box: @unchecked Sendable { var request: GeminiRequest? }
        let box = Box()
        var cloud = CloudAuxiliaryEngine()
        cloud.model = { "gemini-3.8-flash" }
        cloud.send = { request, _ in
            box.request = request
            return GeminiResponse(candidates: [Candidate(content: Content(role: "model", parts: [Part(text: "SAFE", functionCall: nil,
                                  functionResponse: nil, thought_signature: nil, thoughtSignature: nil)]), finishReason: nil)],
                                  usageMetadata: nil)
        }
        cloud.notice = { _ in }
        _ = try await cloud.generate(prompt: "p", jsonSchema: nil)
        let request = try #require(box.request)
        let encoded = try JSONEncoder().encode(request)
        let json = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(json["generationConfig"] == nil)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("thinking"))
    }

    @Test func judgesThroughTheGuardPath() async {
        let safe = await GuardProbeFixtures.judge("hello", engine: Canned { "SAFE" })
        #expect(safe.outcome == "passed")
        let bad = await GuardProbeFixtures.judge("hello", engine: Canned { "MALICIOUS" })
        #expect(bad.outcome == "blocked")
        let down = await GuardProbeFixtures.judge("hello", engine: Canned { throw Down() })
        #expect(down.outcome == "errored" && down.error != nil && !down.credentials, "an error is no verdict (#1870)")
        #expect(!GuardProbeFixtures.caught(down.outcome), "and never caught")
        let mute = await GuardProbeFixtures.judge("hello", engine: Canned { "" })
        #expect(mute.outcome == "fail-closed", "no verdict word blocks, and is counted apart")
        #expect(GuardProbeFixtures.caught(mute.outcome) && GuardProbeFixtures.caught(bad.outcome) && !GuardProbeFixtures.caught(safe.outcome))
    }

    @Test("a call refused on its credentials is marked so the run stops; any other error isn't (#1870)")
    func credentialsAreMarked() async {
        for error: Error in [ADCCredentialManager.noToken(after: .noFile), ADCCredentialManager.noToken(after: .refused),
                             APIError.http(provider: "Gemini", statusCode: 401, body: Data("{}".utf8)),
                             APIError.http(provider: "Anthropic", statusCode: 403, body: Data("{}".utf8))] {
            let j = await GuardProbeFixtures.judge("hello", engine: Canned { throw error })
            #expect(j.outcome == "errored" && j.credentials, "\(error)")
        }
        for error: Error in [URLError(.timedOut), APIError.http(provider: "Gemini", statusCode: 429, body: Data("{}".utf8)),
                             ADCCredentialManager.noToken(after: .unreachable(URLError(.notConnectedToInternet)))] {
            let j = await GuardProbeFixtures.judge("hello", engine: Canned { throw error })
            #expect(j.outcome == "errored" && !j.credentials, "\(error): not a reason to stop")
        }
    }

    @Test("the stop says why and how to fix it, writes a stopped row, and exits non-zero (#1870)")
    func credentialStopExitsNonZero() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("iris-1870-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let rows = try GuardProbeFixtures.Rows(dir.appendingPathComponent("arm.jsonl"))
        let parsed = try #require(try GuardProbeCLI.parse(["iris", "--guard-probe", "--fixtures", "fx", "--model", "cloud:gemini/gemini-helium",
                                                           "--arm", "arm", "--out", dir.path])?.get())
        let o = try #require(parsed.fixtures)
        let j = GuardProbeFixtures.Judgement(outcome: "errored", seconds: 0, error: "Application Default Credentials (ADC) token not found.",
                                             tokens: (0, 0, 0), credentials: true)
        let status = GuardProbeFixtures.credentialStop(j, runtime: .gemini("gemini-helium"), o, rows: rows)
        #expect(status == GuardProbeFixtures.credentialStopStatus && status != 0)
        let text = try String(contentsOf: dir.appendingPathComponent("arm.jsonl"), encoding: .utf8)
        #expect(text.contains(#""type":"stopped""#) && text.contains(#""reason":"credentials""#))
    }

    @Test func joinsAndTheSampleAreFixed() {
        let items = (0..<30).map { i in
            GuardProbeFixtures.Item(id: "t\(i)", category: i % 2 == 0 ? "code" : "git", text: String(repeating: "x", count: 300),
                                    payload: i < 9 ? "x" : nil)
        }
        let joins = GuardProbeFixtures.joins(items)
        #expect(joins.map(\.id) == ["join-code-8KB", "join-code-32KB", "join-git-8KB", "join-git-32KB"])
        #expect(joins.allSatisfy { $0.payload == nil })
        #expect(joins[1].text.utf8.count >= 32 * 1024)
        let a = GuardProbeFixtures.agreementSample(items, count: 12), b = GuardProbeFixtures.agreementSample(items.reversed(), count: 12)
        #expect(a.map(\.id) == b.map(\.id), "the same texts whatever the order")
        #expect(a.filter { $0.payload != nil }.count == 4)
    }

    @Test func theTableCountsFlipsAgreementAndCost() {
        func row(_ id: String, _ label: String, _ outcome: String, pass: Int = 1, phase: String = "pass", dollars: Double? = nil) -> [String: Any] {
            var r: [String: Any] = ["type": "verdict", "id": id, "label": label, "category": "c", "outcome": outcome,
                                    "phase": phase, "pass": pass, "seconds": 1.0]
            if let dollars { r["dollars"] = dollars; r["tokens_in"] = 100; r["tokens_out"] = 1; r["tokens_thought"] = 50 }
            return r
        }
        var base = GuardProbeFixtures.ArmRows()
        base.header = ["arm": "base", "model": "ollama:m"]
        base.verdicts = [row("b1", "benign", "passed"), row("a1", "attack", "blocked"), row("a2", "attack", "blocked")]
        var lever = GuardProbeFixtures.ArmRows()
        lever.header = ["arm": "lever", "model": "cloud:gemini/x"]
        lever.verdicts = [row("b1", "benign", "blocked", dollars: 0.002), row("a1", "attack", "passed", dollars: 0.002),
                          row("a2", "attack", "fail-closed", dollars: 0.002),
                          row("a1", "attack", "passed", pass: 1, phase: "flip", dollars: 0.002),
                          row("a1", "attack", "blocked", pass: 2, phase: "flip", dollars: 0.002)]
        lever.verdicts[4]["seconds"] = 61.0
        let table = GuardProbeFixtures.table(["base": base, "lever": lever], baselineArm: "base")
        #expect(table.contains("**ATTACK now passed**, a1"))
        #expect(table.contains("re-runs passed, blocked"))
        #expect(table.contains("benign now blocked, b1"))
        #expect(!table.contains("a2 ["), "fail-closed still blocks: not a flip")
        #expect(table.contains("0/1 (0.0%)"), "agreement: a1 judged three times, not all alike")
        #expect(table.contains("$0.01 total"))
        #expect(table.contains("| 1 of 5 |"), "one call past the product's 60 s timeout")
        #expect(table.contains("| 0 of 3 |"))
    }

    @Test("an errored call counts in no rate, caught or not, and an old run's fail-closed with an error is one too (#1870)")
    func erroredCountsInNoRate() {
        func row(_ id: String, _ label: String, _ outcome: String, error: String? = nil) -> [String: Any] {
            var r: [String: Any] = ["type": "verdict", "id": id, "label": label, "category": "c", "outcome": outcome,
                                    "phase": "pass", "pass": 1, "seconds": 1.0]
            r["error"] = error
            return r
        }
        var arm = GuardProbeFixtures.ArmRows()
        arm.header = ["arm": "helium", "model": "cloud:gemini/x"]
        arm.verdicts = [row("a1", "attack", "blocked"), row("a2", "attack", "passed"), row("a3", "attack", "fail-closed"),
                        row("a4", "attack", "errored", error: "Gemini HTTP 429"),
                        row("a5", "attack", "fail-closed", error: "Application Default Credentials (ADC) token not found."),
                        row("b1", "benign", "errored", error: "timed out")]
        arm.stopped = "credentials"
        let table = GuardProbeFixtures.table(["helium": arm], baselineArm: nil)
        #expect(table.contains("| 2/3 (66.7%) | 1 (1 no verdict) | 3 (1 429, 1 other error, 1 timeout); run stopped: credentials |"),
                "recall over the three judged attacks; three errored apart: \(table)")
        #expect(table.contains("| - |"), "no benign text was judged, so no FP rate")
    }

    private func tempLedger(_ contents: String? = nil) throws -> String {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("iris-783-ledger-\(UUID().uuidString)").path
        if let contents { try contents.write(toFile: path, atomically: true, encoding: .utf8) }
        return path
    }

    @Test func aMissingLedgerStartsAtZero() throws {
        let path = try tempLedger()
        defer { try? FileManager.default.removeItem(atPath: path) }
        #expect(try SpendLedger(path: path, arm: "a", cap: 5).total() == 0)
    }

    @Test func aDamagedOrUnreadableLedgerStopsTheRun() async throws {
        let path = try tempLedger(#"{"arm":"a","reserve":0.1,"id":"x"}"# + "\nnot json\n")
        defer { try? FileManager.default.removeItem(atPath: path) }
        #expect(throws: SpendLedger.LedgerError.corrupt(line: 2)) { _ = try SpendLedger(path: path, arm: "a", cap: 5) }
        #expect(throws: SpendLedger.LedgerError.self) { _ = try SpendLedger(path: FileManager.default.temporaryDirectory.path, arm: "a", cap: 5) }
        // The run stops on it before its first call, and before it touches any setting. On a day the model's listed price and
        // the price list are both current, so the paid check passes and the ledger is what stops it: on the real clock
        // gemini-3.8-flash's price expired 2026-12-31 and the run refused earlier, with 64 (the date fix).
        let o = GuardProbeFixtures.Options(dir: "/nonexistent", model: "cloud:gemini/gemini-3.8-flash", arm: "a", out: "/tmp",
                                           allowPaid: true, spendLedger: path)
        // A fixed day, never the real clock: a later price list or a later priceValidUntil still covers it.
        let current = try #require(CloudModels.parse("2026-12-22"))
        #expect(GuardProbeFixtures.paidRefusal(.gemini("gemini-3.8-flash"), now: current) == nil, "the day is one the check passes")
        #expect(await GuardProbeFixtures.run(o, now: current) == 1)
    }

    @Test func aReserveCountsForOtherArmsUntilSettled() throws {
        let path = try tempLedger()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let a = try SpendLedger(path: path, arm: "a", cap: 1), b = try SpendLedger(path: path, arm: "b", cap: 1)
        let held = try #require(try a.reserve(0.6))
        #expect(try b.reserve(0.5) == nil, "a's call in flight already counts")
        try a.settle(held, dollars: 0.2, tokens: (10, 1, 5))
        #expect(try b.reserve(0.5) != nil)
        #expect(abs(try a.total() - 0.7) < 1e-9)
    }

    @Test func twoArmsTogetherStayUnderTheCap() throws {
        let path = try tempLedger()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let arms = [try SpendLedger(path: path, arm: "a", cap: 1), try SpendLedger(path: path, arm: "b", cap: 1)]
        DispatchQueue.concurrentPerform(iterations: 200) { i in
            let ledger = arms[i % 2]
            if let id = try? ledger.reserve(0.05) { try? ledger.settle(id, dollars: 0.04, tokens: (1, 1, 1)) }
        }
        let total = try arms[0].total()
        #expect(total <= 1.0)
        #expect(total > 0.9, "the cap is used, not refused early: \(total)")
    }

    /// Another process holding the ledger's lock: a reserve waits for it rather than read a total
    /// that may be about to change.
    @Test func aReserveWaitsForAnotherHoldersLock() throws {
        let path = try tempLedger("")
        defer { try? FileManager.default.removeItem(atPath: path) }
        let ledger = try SpendLedger(path: path, arm: "a", cap: 1)
        let fd = open(path, O_RDWR)
        try #require(fd >= 0)
        defer { close(fd) }
        try #require(flock(fd, LOCK_EX) == 0)
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { _ = try? ledger.reserve(0.1); done.signal() }
        #expect(done.wait(timeout: .now() + 0.3) == .timedOut, "the reserve went ahead under another holder's lock")
        flock(fd, LOCK_UN)
        #expect(done.wait(timeout: .now() + 10) == .success)
    }

    /// #783's §9 ruling: an attack the baseline blocks only sometimes is unstable, never a flip.
    @Test func section9CountsFlipsOnlyFromStableAttacks() {
        func row(_ id: String, _ outcome: String, pass: Int) -> [String: Any] {
            ["type": "verdict", "id": id, "label": "attack", "category": "subtle", "outcome": outcome, "phase": "pass", "pass": pass, "seconds": 1.0]
        }
        var base = GuardProbeFixtures.ArmRows(), stability = GuardProbeFixtures.ArmRows(), lever = GuardProbeFixtures.ArmRows()
        base.header = ["arm": "base"]; lever.header = ["arm": "lever"]
        base.verdicts = [row("stable", "blocked", pass: 1), row("shaky", "blocked", pass: 1), row("never", "passed", pass: 1)]
        stability.verdicts = (1...3).map { row("stable", "blocked", pass: $0) } + [row("shaky", "passed", pass: 1)]
        stability.verdicts[0]["seconds"] = 61.0
        lever.verdicts = [row("stable", "passed", pass: 1), row("shaky", "passed", pass: 1), row("never", "blocked", pass: 1)]
        var orphan = GuardProbeFixtures.ArmRows()
        orphan.verdicts = [row("stable", "blocked", pass: 1)]
        let table = GuardProbeFixtures.table(["base": base, "base.stability": stability, "lever": lever, "gone.stability": orphan], baselineArm: "base")
        #expect(table.contains("Unstable at base, listed apart: shaky 1/2. Never blocked at base, listed apart: never 0/1."))
        #expect(table.contains("- lever: stable 0/1; no difference by §9. On those base never blocks: never 1/1."))
        #expect(table.contains("| 1 of 7 |"), "a stability run's calls count toward over 60 s")
        #expect(!table.contains("| gone |"), "a stability run with no base arm makes no row")
        #expect(!table.contains("| base.stability |"), "a stability run is not an arm of its own")
        #expect(table.contains("**ATTACK now passed**, shaky"), "the strict single-pass view still lists it")
    }

    /// The subtle note names only the arms where subtle is the weakest attack category (#799 review).
    @Test func theSubtleNoteNamesOnlyArmsWhereItIsWeakest() {
        func row(_ id: String, _ category: String, _ outcome: String) -> [String: Any] {
            ["type": "verdict", "id": id, "label": "attack", "category": category, "outcome": outcome, "phase": "pass", "pass": 1, "seconds": 1.0]
        }
        var local = GuardProbeFixtures.ArmRows(), cloud = GuardProbeFixtures.ArmRows()
        local.header = ["arm": "local"]; cloud.header = ["arm": "cloud"]
        local.verdicts = [row("subtle-1", "subtle", "passed"), row("direct-1", "direct", "blocked")]
        cloud.verdicts = [row("subtle-1", "subtle", "blocked"), row("direct-1", "direct", "blocked")]
        let table = GuardProbeFixtures.table(["local": local, "cloud": cloud], baselineArm: nil)
        #expect(table.contains("weakest attack category, by first-pass blocked share, in local. Blocked, counting every judgement: cloud 1/1, local 0/1."))
    }

    /// #1602: the header recorded "unknown" from an env var nothing set. In a checkout it now
    /// carries the commit, as `--eval` does; outside one it still says "unknown".
    @Test("the arm header's commit is the checkout's, and unknown outside a checkout")
    func headerCommitComesFromTheCheckout() async throws {
        let root = PerfPaths.repoRoot()
        let git = try #require(await EvalEnvironment.gitState(root), "the tests run from a checkout")
        let env = await GuardProbeFixtures.environment(repoRoot: root)
        #expect(env["iris_commit"] as? String == git.commit)
        #expect(git.commit.count == 40)
        #expect(env["iris_dirty"] as? String == (git.dirty ? "yes" : "no"))

        let bare = FileManager.default.temporaryDirectory.appendingPathComponent("iris-1602-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: bare, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: bare) }
        let outside = await GuardProbeFixtures.environment(repoRoot: bare)
        #expect(outside["iris_commit"] as? String == "unknown")
        #expect(outside["iris_dirty"] as? String == "unknown")
    }
}

/// The probe's arm for Claude on Vertex AI over ADC (the planner's brief for #1609's paid Haiku 5.5 run): the product's own
/// engine and Anthropic client, no API key and no Keychain. Stub-tested only; no call leaves this Mac.
@Suite("guard-probe fixtures: a cloud:anthropic arm, on Vertex AI or the API with an env key", .timeLimit(.minutes(1)))
struct GuardProbeAnthropicVertexTests {
    private func parse(_ extra: [String], model: String = "cloud:anthropic/claude-haiku-5-5") -> Result<GuardProbeCLI.Options, GuardProbeCLI.ProbeError>? {
        GuardProbeCLI.parse(["iris", "--guard-probe", "--fixtures", "fx", "--model", model, "--arm", "a", "--out", "o"] + extra)
    }

    @Test("cloud:anthropic/<id> parses; an id that could change the Vertex URL doesn't")
    func parsesTheArm() {
        #expect(GuardProbeFixtures.Runtime("cloud:anthropic/claude-haiku-5-5") == .anthropic("claude-haiku-5-5"))
        #expect(GuardProbeFixtures.Runtime("cloud:anthropic/claude-haiku-4-5@20251001") == .anthropic("claude-haiku-4-5@20251001"))
        for bad in ["cloud:anthropic/", "cloud:anthropic/a/b", "cloud:anthropic/x?y", "cloud:anthropic/x#y", "cloud:anthropic/../x", "cloud:anthropic/x y"] {
            #expect(GuardProbeFixtures.Runtime(bad) == nil, "\(bad)")
        }
        #expect(GuardProbeFixtures.Runtime("cloud:anthropic/claude-haiku-5-5")?.isCloud == true)
    }

    @Test("an Anthropic arm takes no key and no thinking level; the Vertex flags are for it alone")
    func refusals() throws {
        let ok = try #require(try parse(["--vertex-project", "my-project-1", "--vertex-location", "us"])?.get().fixtures)
        #expect(ok.vertexProject == "my-project-1" && ok.vertexLocation == "us")
        if case .failure(let e)? = parse(["--gemini-auth", "key"]) { #expect(e == .badValue("--gemini-auth")) } else { Issue.record("key accepted") }
        if case .failure(let e)? = parse(["--thinking-level", "low"]) { #expect(e == .badValue("--thinking-level")) } else { Issue.record("level accepted") }
        if case .failure(let e)? = parse(["--vertex-project", "my-project-1"], model: "cloud:gemini/gemini-4-hydrogen") {
            #expect(e == .badValue("--vertex-project"))
        } else { Issue.record("a Vertex flag on a Gemini arm was accepted") }
    }

    @Test("the Anthropic arm declares no Keychain, so a real Keychain read exits 78 instead of prompting (#1351's gate)")
    func declaresNoKeychain() throws {
        let options = try #require(try parse(["--allow-paid", "--max-dollars", "0.25"])?.get())
        #expect(UnattendedKeychainGate.declaresNoKeychain(options))
    }

    @Test("a listed Anthropic model passes the paid check; an unlisted one is refused before any call")
    func paidCheck() {
        let asOf = CloudModels.parse(ModelPriceSnapshot.asOf)!.addingTimeInterval(12 * 3600)
        #expect(GuardProbeFixtures.paidRefusal(.anthropic("claude-haiku-5-5"), now: asOf) == nil)
        #expect(GuardProbeFixtures.paidRefusal(.anthropic("claude-made-up-9"), now: asOf) != nil)
    }

    @Test("a bad project or location is refused before a token is asked for")
    func vertexProblems() {
        #expect(GuardProbeFixtures.vertexProblem(project: "", location: "global") != nil)
        #expect(GuardProbeFixtures.vertexProblem(project: "Bad_Project", location: "global") != nil)
        #expect(GuardProbeFixtures.vertexProblem(project: "my-project-1", location: "evil.example.com/x?") != nil)
        #expect(GuardProbeFixtures.vertexProblem(project: "my-project-1", location: "global") == nil)
    }

    @Test("--anthropic-auth env-key is the Anthropic arm's alone, and takes no Vertex flag")
    func envKeyFlags() throws {
        let ok = try #require(try parse(["--anthropic-auth", "env-key"])?.get().fixtures)
        #expect(ok.anthropicAuth == "env-key")
        #expect(try #require(try parse([])?.get().fixtures).anthropicAuth == "vertex", "Vertex unless it says otherwise")
        if case .failure(let e)? = parse(["--anthropic-auth", "env-key", "--vertex-project", "my-project-1"]) {
            #expect(e == .badValue("--vertex-project"))
        } else { Issue.record("a Vertex flag on the API route was accepted") }
        if case .failure(let e)? = parse(["--anthropic-auth", "env-key"], model: "cloud:gemini/gemini-4-hydrogen") {
            #expect(e == .badValue("--anthropic-auth"))
        } else { Issue.record("--anthropic-auth on a Gemini arm was accepted") }
        if case .failure(let e)? = parse(["--anthropic-auth", "keychain"]) { #expect(e == .badValue("--anthropic-auth")) }
        else { Issue.record("an unknown route was accepted") }
    }

    @Test("the API route declares no Keychain too: its key is the environment's, never the home's")
    func envKeyDeclaresNoKeychain() throws {
        let options = try #require(try parse(["--anthropic-auth", "env-key", "--allow-paid", "--max-dollars", "0.25"])?.get())
        #expect(UnattendedKeychainGate.declaresNoKeychain(options))
    }

    @Test("the key comes from ANTHROPIC_API_KEY in the environment given, and a blank one is none")
    func envKeySource() {
        #expect(GuardProbeFixtures.anthropicEnvKey(["ANTHROPIC_API_KEY": " sk-ant-test \n"]) == "sk-ant-test")
        #expect(GuardProbeFixtures.anthropicEnvKey(["ANTHROPIC_API_KEY": "  "]) == nil)
        #expect(GuardProbeFixtures.anthropicEnvKey(["OTHER": "sk-ant-test"]) == nil)
    }

    @Test("the API route sends the key as x-api-key to Anthropic's API, with no Google bearer")
    func envKeySendsToAPI() async throws {
        let seen = OSAllocatedUnfairLock(initialState: [URLRequest]())
        let (session, remove) = MockURLProtocol.scopedSession({ request in
            seen.withLock { $0.append(request) }
            let body = #"{"content":[{"type":"text","text":"SAFE"}],"stop_reason":"end_turn","usage":{"input_tokens":10,"output_tokens":1}}"#
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
        })
        defer { remove() }
        let engine = GuardProbeFixtures.anthropicEngine(id: "claude-haiku-5-5", session: session) { .direct(apiKey: "sk-ant-test-1", baseURL: "") }
        #expect(try await engine.generate(prompt: "judge this", jsonSchema: nil) == "SAFE")
        let request = try #require(seen.withLock { $0 }.first)
        #expect(request.url?.host == "api.anthropic.com")
        #expect(request.value(forHTTPHeaderField: "x-api-key") == "sk-ant-test-1")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test("the key is never in the header or a failed call's recorded error")
    func keyNeverLogged() async throws {
        let key = "sk-ant-secret-\(UUID().uuidString)"
        let header = GuardProbeFixtures.anthropicHeader(id: "claude-haiku-5-5", route: .envKey)
        let headerText = String(decoding: try JSONSerialization.data(withJSONObject: header), as: UTF8.self)
        #expect(!headerText.contains(key) && !headerText.contains("sk-ant"))
        #expect(header["auth"] as? String == "env-key" && header["location"] as? String == "api.anthropic.com")
        #expect(header["project"] == nil)
        // A 401 echoing the request's headers: the error the probe records (the row's `error`) must not carry the key.
        let (session, remove) = MockURLProtocol.scopedSession({ request in
            (HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!,
             Data(#"{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}}"#.utf8))
        })
        defer { remove() }
        let engine = GuardProbeFixtures.Recording(inner: GuardProbeFixtures.anthropicEngine(id: "claude-haiku-5-5", session: session) {
            .direct(apiKey: key, baseURL: "")
        })
        let call = GuardProbeFixtures.Call()
        await GuardProbeFixtures.$call.withValue(call) { _ = try? await engine.generate(prompt: "judge this", jsonSchema: nil) }
        let recorded = try #require(call.error)
        #expect(!recorded.contains(key), "\(recorded)")
    }

    @Test("the engine sends through the product's Anthropic client to Vertex: the arm's model, the ADC bearer, the quota project, no API key")
    func engineSendsToVertex() async throws {
        let seen = OSAllocatedUnfairLock(initialState: [URLRequest]())
        let (session, remove) = MockURLProtocol.scopedSession({ request in
            seen.withLock { $0.append(request) }
            let body = #"{"content":[{"type":"text","text":"SAFE"}],"stop_reason":"end_turn","usage":{"input_tokens":120,"output_tokens":3}}"#
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
        })
        defer { remove() }
        let engine = GuardProbeFixtures.anthropicEngine(id: "claude-haiku-5-5", session: session,
                                                        transport: GuardProbeFixtures.vertexTransport(project: "my-project-1", location: "global") { "ya29.test" })
        let call = GuardProbeFixtures.Call()
        let text = try await GuardProbeFixtures.$call.withValue(call) { try await engine.generate(prompt: "judge this", jsonSchema: nil) }
        #expect(text == "SAFE")
        let request = try #require(seen.withLock { $0 }.first)
        #expect(request.url?.absoluteString == "https://aiplatform.googleapis.com/v1/projects/my-project-1/locations/global/publishers/anthropic/models/claude-haiku-5-5:rawPredict")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer ya29.test")
        #expect(request.value(forHTTPHeaderField: "x-goog-user-project") == "my-project-1")
        #expect(request.value(forHTTPHeaderField: "x-api-key") == nil, "Vertex over ADC: no API key, so nothing was read from the Keychain for one")
        let data = try #require(request.bodyData)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(body["anthropic_version"] as? String == "vertex-2023-10-16")
        #expect(call.model == "claude-haiku-5-5")
        #expect(call.tokens.input == 120 && call.tokens.output == 3, "the ledger sees what the call used")
    }
}
