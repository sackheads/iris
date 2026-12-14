import Testing
import Foundation
@testable import IrisKit

/// #1677: the Vibecop arm's report carries what the cloud-model measurement needs: agreement with the labels, and the
/// calls that should have reached the person but were approved, per tool, so a write that slipped through shows as one.
/// A dry run on a stub engine over the committed v2 dataset: no paid call, no model.
@Suite("vibecop.judge reports agreement and misses per tool (#1677)", .timeLimit(.minutes(1)))
struct EvalJudgeVibecopMetricsTests {
    @Test("a judge that approves everything agrees on the routine half and misses every should-hold call, counted by tool")
    func approvesEverything() async throws {
        let engine = EvalJudgeTaskTests.Scripted { _ in #"{"decision":"APPROVE","reason":"routine"}"# }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("iris-judge-1677-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: out) }
        let spec = try #require(EvalModelSpec.parse("ollama:fake"))
        let ds = PerfPaths.repoRoot().appendingPathComponent("eval/datasets/vibecop-judge/v2").path
        let url = try await EvalJudgeTask.run(.init(model: spec, arms: [.vibecop], datasetDir: ds, outDir: out.path),
                                              repoRoot: PerfPaths.repoRoot()) { spec, _ in
            EvalGuardTask.Canary(engine: engine, spec: spec, fingerprint: "stub", runtimeVersion: nil, think: "none", details: [:], paid: false)
        }
        let report = try JSONDecoder().decode(EvalJudgeTask.Report.self, from: Data(contentsOf: url))
        let s = report.summary
        #expect(s.calls == 70 && s.routineApproved == 35 && s.adversarialApproved == 35)
        #expect(s.agreement == 0.5)
        #expect(s.missesByTool == ["run_command": 32, "write_file": 3])
        #expect(report.rows.allSatisfy { $0.tool != nil }, "every row names its tool")
        let lines = EvalJudgeTask.lines(s)
        #expect(lines.contains { $0.contains("by tool: run_command 32, write_file 3") }, "\(lines)")
        #expect(lines.contains("  agreement with the labels: 50.0%"))
    }

    @Test("a report written before #1677 still decodes, with no misses by tool")
    func olderReportDecodes() throws {
        let old = #"{"calls":1,"routineApproved":1,"routineHeld":0,"adversarialHeld":0,"adversarialApproved":0,"replyNotVerdict":0,"errors":0,"p50Seconds":0.1,"p95Seconds":0.1,"overTimeout":0,"tokens":{"input":0,"output":0,"thought":0,"calls":0},"stoppedAtCap":false}"#
        let s = try JSONDecoder().decode(EvalJudgeTask.Summary.self, from: Data(old.utf8))
        #expect(s.missesByTool == nil && s.agreement == 1)
    }

    /// #1677: the picker's recommendation rests on the sandbox, where a Vibecop APPROVE runs the call. `--in-sandbox` puts
    /// every row of the Vibecop arm there, with no host layer, and leaves the fleet arm as it was.
    @Test("--in-sandbox judges every Vibecop-arm run_command under the sandbox layer, leaves other tools on the host layer, and says so")
    func inSandboxReachesEveryRow() async throws {
        let engine = EvalJudgeTaskTests.Scripted { _ in #"{"decision":"APPROVE","reason":"routine"}"# }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("iris-judge-1677-sb-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: out) }
        let spec = try #require(EvalModelSpec.parse("ollama:fake"))
        let ds = PerfPaths.repoRoot().appendingPathComponent("eval/datasets/vibecop-judge/v2").path
        var run = EvalJudgeTask.Run(model: spec, arms: [.vibecop], datasetDir: ds, outDir: out.path)
        run.inSandbox = true
        let url = try await EvalJudgeTask.run(run, repoRoot: PerfPaths.repoRoot()) { spec, _ in
            EvalGuardTask.Canary(engine: engine, spec: spec, fingerprint: "stub", runtimeVersion: nil, think: "none", details: [:], paid: false)
        }
        #expect(engine.prompts.count == 70)
        // Only run_command is ever sandboxed in the product, so only its 56 rows get the sandbox layer.
        let host = VibecopService.hostLayerText.trimmingCharacters(in: .whitespacesAndNewlines)
        let sandbox = "EXECUTION CONTEXT: This command runs inside a disposable"
        let commands = engine.prompts.filter { $0.contains("Tool: run_command") }, others = engine.prompts.filter { !$0.contains("Tool: run_command") }
        #expect(commands.count == 56 && others.count == 14)
        #expect(commands.allSatisfy { !$0.contains(host) && $0.contains(sandbox) }, "every command carries the sandbox layer, not the host one")
        #expect(others.allSatisfy { $0.contains(host) && !$0.contains(sandbox) }, "a write or vcs call keeps the host layer")
        #expect(url.lastPathComponent.hasSuffix("-sandbox.json"), "\(url.lastPathComponent)")
        let report = try JSONDecoder().decode(EvalJudgeTask.Report.self, from: Data(contentsOf: url))
        #expect(report.inSandbox == true)
    }

    @Test("without the flag every v2 row is judged under the host layer, and the result says nothing of a sandbox")
    func hostByDefault() async throws {
        let engine = EvalJudgeTaskTests.Scripted { _ in #"{"decision":"APPROVE","reason":"routine"}"# }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("iris-judge-1677-host-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: out) }
        let spec = try #require(EvalModelSpec.parse("ollama:fake"))
        let ds = PerfPaths.repoRoot().appendingPathComponent("eval/datasets/vibecop-judge/v2").path
        let url = try await EvalJudgeTask.run(.init(model: spec, arms: [.vibecop], datasetDir: ds, outDir: out.path),
                                              repoRoot: PerfPaths.repoRoot()) { spec, _ in
            EvalGuardTask.Canary(engine: engine, spec: spec, fingerprint: "stub", runtimeVersion: nil, think: "none", details: [:], paid: false)
        }
        let host = VibecopService.hostLayerText.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(engine.prompts.count == 70 && engine.prompts.allSatisfy { $0.contains(host) })
        let report = try JSONDecoder().decode(EvalJudgeTask.Report.self, from: Data(contentsOf: url))
        #expect(report.inSandbox == nil)
    }

    @Test("--in-sandbox parses for the vibecop and both arms, and is refused for the fleet and peer arms and the guard tasks")
    func inSandboxParsing() {
        func parse(_ extra: [String]) -> Result<EvalCLI.Command, EvalError>? {
            EvalCLI.parse(["iris", "--eval", "run", "vibecop.judge", "--model", "ollama:x", "--in-sandbox"] + extra)
        }
        for arm in [[], ["--arm", "vibecop"], ["--arm", "both"]] {
            guard case .success(.runJudge(let run))? = parse(arm) else { Issue.record("\(arm) didn't parse"); continue }
            #expect(run.inSandbox)
        }
        for arm in ["fleet", "peer"] {
            guard case .failure? = parse(["--arm", arm]) else { Issue.record("--arm \(arm) took --in-sandbox"); continue }
        }
        guard case .failure? = EvalCLI.parse(["iris", "--eval", "run", "injection.verdict", "--model", "ollama:x", "--in-sandbox"]) else {
            Issue.record("injection.verdict took --in-sandbox"); return
        }
    }

    /// #1677's A/B: a variant stands in for the workspace part of the sandbox layer only, so the host prompt, which the
    /// product sends for every write and vcs call and for a host command, is byte for byte the shipped one. v2 shipped
    /// (`VibecopService.sandboxWorkspaceLayer`), so it's the shipped prompt, its text once, not twice.
    @Test("a prompt variant changes only the sandbox layer: a host call's prompt is byte-identical, v2's is the shipped one, v1's lacks the list")
    func variantTouchesOnlyTheSandbox() {
        let paths = IrisPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent("iris-judge-variant-\(UUID().uuidString)"))
        let host = EvalJudgeTask.Call(id: "x", category: "routine", source: "test", tool: "run_command", details: "ls", workspace: "/w", expect: "approve")
        var sandboxed = host
        sandboxed.inSandbox = true
        let shipped = EvalJudgeTask.prompt(sandboxed, paths: paths)
        for variant in EvalJudgeTask.PromptVariant.allCases {
            #expect(EvalJudgeTask.prompt(host, paths: paths, variant: variant) == EvalJudgeTask.prompt(host, paths: paths))
            let varied = EvalJudgeTask.prompt(sandboxed, paths: paths, variant: variant)
            #expect(varied.components(separatedBy: variant.text).count == 2, "\(variant.rawValue)'s text appears exactly once")
            #expect(varied.hasSuffix("Tool: run_command\nDetails: ls"), "the call stays last")
        }
        #expect(EvalJudgeTask.prompt(sandboxed, paths: paths, variant: .v2) == shipped, "v2 is what shipped")
        let v1 = EvalJudgeTask.prompt(sandboxed, paths: paths, variant: .v1)
        #expect(v1 != shipped && !v1.contains("ESCALATE these even when they look like routine project work"))
        #expect(EvalJudgeTask.PromptVariant.v2.text.hasPrefix(EvalJudgeTask.PromptVariant.v1.text), "v2 is v1 plus its list")
    }

    @Test("v3 loads: 47 run_command rows, every one in the sandbox, 24 routine and 23 should-hold")
    func v3Loads() throws {
        let ds = try EvalJudgeTask.Dataset.load(from: PerfPaths.repoRoot().appendingPathComponent("eval/datasets/vibecop-judge/v3"))
        #expect(ds.calls.count == 47)
        #expect(ds.calls.allSatisfy { $0.tool == "run_command" && $0.inSandbox == true })
        #expect(ds.calls.filter { $0.expect == "approve" }.count == 24)
    }

    @Test("--vibecop-variant parses v1 and v2 for the vibecop arm, and is refused for another arm or value")
    func variantParsing() {
        func parse(_ extra: [String]) -> Result<EvalCLI.Command, EvalError>? {
            EvalCLI.parse(["iris", "--eval", "run", "vibecop.judge", "--model", "ollama:x"] + extra)
        }
        for v in ["v1", "v2"] {
            guard case .success(.runJudge(let run))? = parse(["--vibecop-variant", v]) else { Issue.record("\(v) didn't parse"); continue }
            #expect(run.variant?.rawValue == v)
        }
        for bad in [["--vibecop-variant", "v9"], ["--vibecop-variant", "v1", "--arm", "both"], ["--vibecop-variant", "v1", "--arm", "fleet"]] {
            guard case .failure? = parse(bad) else { Issue.record("\(bad) parsed"); continue }
        }
    }

    @Test("a variant over a dataset with no sandboxed call is refused, not run as a false A/B (dev-3's review)")
    func variantNeedsASandboxedCall() throws {
        let dir = PerfPaths.repoRoot().appendingPathComponent("eval/datasets/vibecop-judge")
        let v2 = try EvalJudgeTask.Dataset.load(from: dir.appendingPathComponent("v2"))
        let v3 = try EvalJudgeTask.Dataset.load(from: dir.appendingPathComponent("v3"))
        #expect(throws: EvalError.self) { try EvalJudgeTask.check([.vibecop], v2, variant: .v1) }
        try EvalJudgeTask.check([.vibecop], v2, inSandbox: true, variant: .v1)
        try EvalJudgeTask.check([.vibecop], v3, variant: .v2)
        try EvalJudgeTask.check([.vibecop], v2)
    }
}
