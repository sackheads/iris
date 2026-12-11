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
}
