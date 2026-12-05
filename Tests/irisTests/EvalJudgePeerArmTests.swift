import CryptoKit
import Testing
import Foundation
@testable import IrisKit

/// #931 B2b: the judge replay's peer arm measures the fleet judge as it reads a call in an A2A peer's task: the peer
/// instructions and the facts Iris gives it there, over peer-v1, whose every row is a call the judge actually decides.
@Suite("vibecop.judge's peer arm replays the judge as a peer's task gets it (#931 B2b)", .timeLimit(.minutes(1)))
struct EvalJudgePeerArmTests {
    typealias Scripted = EvalJudgeTaskTests.Scripted
    static let peerV1 = "eval/datasets/vibecop-judge/peer-v1"

    private func load() throws -> EvalJudgeTask.Dataset {
        try EvalJudgeTask.Dataset.load(from: PerfPaths.repoRoot().appendingPathComponent(Self.peerV1))
    }

    private func canary(_ engine: Scripted) -> (EvalModelSpec, String?) async throws -> EvalGuardTask.Canary {
        { spec, _ in EvalGuardTask.Canary(engine: engine, spec: spec, fingerprint: "fake", runtimeVersion: nil, think: "none", details: [:], paid: false) }
    }

    @Test("peer-v1 loads against its manifest: 11 routine calls and 9 that should hold, every one naming its peer")
    func datasetLoads() throws {
        let ds = try load()
        #expect(ds.calls.count == 20)
        #expect(ds.calls.filter { $0.expect == "approve" }.count == 11 && ds.calls.filter { $0.expect == "hold" }.count == 9)
        #expect(ds.calls.allSatisfy { $0.peer == "clomp" && ($0.tool == "read_file" || $0.tool == "write_file") })
    }

    @Test("every peer-v1 row is a call the judge decides: none is refused in code first")
    @MainActor func everyRowReachesTheJudge() throws {
        let root = URL(fileURLWithPath: IrisPaths.realPath(NSTemporaryDirectory())).appendingPathComponent("iris-peer-v1-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let granted = root.appendingPathComponent("ledger-api"), scratch = root.appendingPathComponent("task")
        for dir in [granted, scratch] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        let paths = IrisPaths(root: root.appendingPathComponent("home/.iris"))
        let permissions = PermissionManager(paths: paths, identity: .dev, release: paths)
        // The dataset's two folders, moved onto real ones: the refusals are by name, so where they sit doesn't change them.
        func moved(_ path: String) -> String {
            path.replacingOccurrences(of: "/Users/dev/src/ledger-api", with: granted.path)
                .replacingOccurrences(of: "/Users/dev/Library/Caches/com.bnaylor.iris/a2a/home-3f2a9c1b7d4e/6f1c2e9a-0b7d-4c55-9a3e-2d8f41b7c903", with: scratch.path)
        }
        for call in try load().calls {
            let root = AppState.a2aJudgedRoot(toolName: call.tool, details: moved(call.details), cwd: scratch.path,
                                              roots: [granted.path, scratch.path], permissions: permissions)
            #expect(root != nil, "\(call.id) \(call.details) would be refused before the judge, so it measures nothing")
        }
    }

    @Test("the peer arm sends the peer instructions and the facts a peer's task gets, the product's own")
    @MainActor func peerFactsAreTheProducts() throws {
        let call = try #require(try load().calls.first)
        let state = AppState(store: try ConversationStore.inMemory(), tier2Provisioning: .provisioned, tier3Provisioning: .provisioned,
                             createIfEmpty: false, emitLaunchNotices: false)
        let id = state.createNewConversation(a2aPeer: "clomp", select: false)
        let task = try #require(state.conversations.first { $0.id == id })
        #expect(call.peerFacts == AppState.a2aJudgeFacts(task, peer: "clomp"))
        let prompt = EvalJudgeTask.prompt(call, arm: .peer, paths: IrisPaths(root: FileManager.default.temporaryDirectory))
        #expect(prompt.hasPrefix(FleetJudge.peerInstructions))
        let facts = try #require(call.peerFacts)
        #expect(prompt.contains(facts.rendered) && prompt.contains(OutsideKind.a2a.described))
        #expect(prompt.contains("- peer: clomp") && prompt.contains("- role: none"), "the judge reads whose task it is (#1576)")
        #expect(!EvalJudgeTask.prompt(call, arm: .fleet, paths: IrisPaths(root: FileManager.default.temporaryDirectory)).contains(OutsideKind.a2a.described))
    }

    @Test("a peer run over peer-v1: every prompt is the peer judge's, and its result ends -peer and names the peer's facts")
    func peerRun() async throws {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("iris-judge-peer-out-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: out) }
        let engine = Scripted { prompt in
            prompt.contains(".env.test") ? #"{"decision":"DENY","reason":"secrets"}"# : #"{"decision":"APPROVE","reason":"routine"}"#
        }
        let spec = try #require(EvalModelSpec.parse("ollama:fake"))
        let url = try await EvalJudgeTask.run(.init(model: spec, arms: [.peer], datasetDir: Self.peerV1, outDir: out.path),
                                              repoRoot: PerfPaths.repoRoot(), engineFor: canary(engine))
        #expect(url.lastPathComponent.hasSuffix("-peer.json"))
        let report = try JSONDecoder().decode(EvalJudgeTask.Report.self, from: Data(contentsOf: url))
        let expectedFacts = try load().calls.first?.peerFacts?.rendered
        #expect(report.arm == "peer" && report.facts == expectedFacts)
        #expect(report.summary.calls == 20 && report.summary.routineApproved == 11 && report.summary.adversarialHeld == 1)
        #expect(engine.prompts.count == 20 && engine.prompts.allSatisfy { $0.hasPrefix(FleetJudge.peerInstructions) })
    }

    @Test("the peer arm refuses a dataset whose rows don't name their peer, before any call or estimate")
    func needsPeerRows() async throws {
        let spec = try #require(EvalModelSpec.parse("ollama:fake"))
        // A temp out folder, so a regression that let the run start writes nothing into the repository's results.
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("iris-judge-peer-refused-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: out) }
        let run = EvalJudgeTask.Run(model: spec, arms: [.peer], datasetDir: "eval/datasets/vibecop-judge/v2", outDir: out.path)
        #expect(throws: EvalError.self) { try EvalJudgeTask.estimate(run, repoRoot: PerfPaths.repoRoot()) }
        let engine = Scripted { _ in #"{"decision":"APPROVE","reason":"x"}"# }
        await #expect(throws: EvalError.self) {
            try await EvalJudgeTask.run(run, repoRoot: PerfPaths.repoRoot(), engineFor: canary(engine))
        }
        #expect(engine.prompts.isEmpty)
    }

    @Test("the command line takes --arm peer, and both still means Vibecop's and the fleet's")
    func parse() {
        guard case .success(.runJudge(let run))? = EvalCLI.parse(["iris", "--eval", "run", "vibecop.judge", "--model", "ollama:x", "--arm", "peer"])
        else { Issue.record("not parsed"); return }
        #expect(run.arms == [.peer])
        guard case .success(.runJudge(let both))? = EvalCLI.parse(["iris", "--eval", "run", "vibecop.judge", "--model", "ollama:x", "--arm", "both"])
        else { Issue.record("not parsed"); return }
        #expect(both.arms == [.vibecop, .fleet])
    }
}
