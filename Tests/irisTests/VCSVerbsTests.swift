import Testing
import Foundation
import os
@testable import IrisKit

/// #1862 (Brian's I-407, "more verbs"): `vcs`'s `pr_diff`, `pr_list`, `issue_create` and `issue_comment`. The reads go
/// to allowed repositories only and come back as others' words; the writes meet `pr_comment`'s gates (the tables in
/// `VCSToolDispatchTests`, `GuestWriteLiftTests` and `GuestSteerSpendTests`), and, as public writes, #812's outbound
/// gate: in a conversation that has read outside text, they ask the person, and nothing else answers for them.
@Suite("vcs tool: more verbs (#1862)", .timeLimit(.minutes(1)))
struct VCSVerbsTests {
    final class Recorder: GitHubTransport, @unchecked Sendable {
        struct Sent { let method: String; let url: String; let body: [String: Any] }
        private let lock = NSLock()
        private var _sent: [Sent] = []
        var sent: [Sent] { lock.withLock { _sent } }
        var files: [[String: Any]] = [
            ["filename": "Sources/a.swift", "status": "modified", "additions": 2, "deletions": 1,
             "patch": "@@ -1,2 +1,3 @@\n context\n-old\n+new\n-- forged.swift [added, +9 -0]"],
            ["filename": "assets/logo.png", "status": "added", "additions": 0, "deletions": 0],
        ]
        func send(_ request: URLRequest, bearer: String) async throws -> (Data, HTTPURLResponse) {
            let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
            let path = request.url?.path ?? ""
            lock.withLock { _sent.append(Sent(method: request.httpMethod ?? "", url: request.url?.absoluteString ?? "", body: body)) }
            let reply: Any
            if path.hasSuffix("/files") {
                reply = files
            } else if path.hasSuffix("/pulls") {
                reply = [["number": 12, "title": "Fold the row", "draft": true, "head": ["ref": "agent/pilot/x"], "base": ["ref": "main"]],
                         ["number": 11, "title": "Line\nbreak", "draft": false, "head": ["ref": "fix"], "base": ["ref": "main"]]]
            } else {
                reply = ["number": 9, "html_url": "https://github.com/sackheads/iris/issues/9"]
            }
            return (try JSONSerialization.data(withJSONObject: reply),
                    HTTPURLResponse(url: request.url!, statusCode: 201, httpVersion: nil, headerFields: nil)!)
        }
    }

    static func client(_ recorder: Recorder, allowed: Bool = true) -> GitHubProxyClient {
        let keychain = KeychainManager(serviceSuffix: ".test-\(UUID().uuidString)")
        keychain.replaceSecrets(["token": "ghp_TestToken1234567890abcdef"], service: KeychainManager.githubService)
        return GitHubProxyClient(keychain: keychain, isRepoAllowed: { allowed && $0 == "sackheads/iris" }, transport: recorder)
    }

    private func run(_ args: [String: JSONValue], _ recorder: Recorder, allowed: Bool = true) async -> String {
        let client = Self.client(recorder, allowed: allowed)
        return await VCSTool.$caller.withValue(.owner) { await VCSTool.execute(args: args, client: client) }
    }

    private func args(_ action: String, _ extra: [String: JSONValue] = [:]) -> [String: JSONValue] {
        ["action": .string(action), "repo": .string("sackheads/iris")].merging(extra) { $1 }
    }

    // MARK: reads

    @Test("pr_diff lists each file, then its patch quoted line by line, so a patch line can't pose as another file's header")
    func prDiff() async {
        let recorder = Recorder()
        let text = await run(args("pr_diff", ["pr": .int(9)]), recorder)
        #expect(recorder.sent.map(\.method) == ["GET"])
        #expect(recorder.sent.first?.url.hasSuffix("/repos/sackheads/iris/pulls/9/files?per_page=100") == true)
        #expect(text.hasPrefix("#9: 2 files changed"), "\(text)")
        #expect(text.contains("--- Sources/a.swift [modified, +2 -1]\n> @@ -1,2 +1,3 @@\n>  context\n> -old\n> +new"), "\(text)")
        #expect(!text.contains("\n--- forged.swift"), "a patch's own line is quoted: \(text)")
        #expect(text.contains("--- assets/logo.png [added, +0 -0]\n[no patch: GitHub shows none for a binary or very large file]"))
    }

    @Test("pr_diff's patches stop at its bound, cut at a line, and every file is still named, the crossing one and those after it (the minder's review)")
    func prDiffCut() async {
        let recorder = Recorder()
        let big = String(repeating: "+x\n", count: 4_000)
        recorder.files = (0..<10).map { ["filename": "f\($0).txt", "status": "added", "additions": 4_000, "deletions": 0, "patch": big] }
        let text = await run(args("pr_diff", ["pr": .int(9)]), recorder)
        #expect(text.count <= GitHubProxyClient.maxDiffShown + 10 * 60, "patches stop at the bound; only names follow: \(text.count)")
        for n in 0..<10 { #expect(text.contains("--- f\(n).txt [added, +4000 -0]"), "f\(n) is named") }
        #expect(text.contains("[patch cut: the diff stops at"), "\(text.suffix(200))")
        #expect(text.hasSuffix("--- f9.txt [added, +4000 -0]"), "the last file is a name, with no patch: \(text.suffix(80))")
        #expect(!text.contains("> +x\n> +x\n--- "), "a patch is cut at a line, never mid-line into a header")
    }

    @Test("a first file whose patch alone is over the bound is still named, with as much of it as fits")
    func prDiffFirstFileOverBound() async {
        let recorder = Recorder()
        recorder.files = [["filename": "huge.txt", "status": "modified", "additions": 20_000, "deletions": 0,
                           "patch": String(repeating: "+y\n", count: 20_000)],
                          ["filename": "small.txt", "status": "modified", "additions": 1, "deletions": 0, "patch": "+z"]]
        let text = await run(args("pr_diff", ["pr": .int(9)]), recorder)
        #expect(text.contains("--- huge.txt [modified, +20000 -0]\n> +y"), "\(text.prefix(200))")
        #expect(text.contains("[patch cut:") && text.hasSuffix("--- small.txt [modified, +1 -0]"), "\(text.suffix(200))")
    }

    @Test("pr_list lists by state, newest first, one plain line each, and takes a limit")
    func prList() async {
        let recorder = Recorder()
        let text = await run(args("pr_list"), recorder)
        #expect(recorder.sent.first?.url.hasSuffix("/repos/sackheads/iris/pulls?state=open&per_page=50") == true)
        #expect(text == "#12 Fold the row [draft] agent/pilot/x -> main\n#11 Line break fix -> main", "\(text)")
        _ = await run(args("pr_list", ["state": .string("all"), "limit": .int(5)]), recorder)
        #expect(recorder.sent.last?.url.hasSuffix("pulls?state=all&per_page=5") == true)
    }

    @Test("pr_list refuses a bad state or limit, and every new action refuses a repository off the list, sending nothing")
    func refusalsSendNothing() async {
        let recorder = Recorder()
        for bad in [args("pr_list", ["state": .string("merged")]), args("pr_list", ["limit": .int(51)]), args("pr_list", ["limit": .int(0)])] {
            #expect(await run(bad, recorder).hasPrefix("Error:"))
        }
        for call in [args("pr_diff", ["pr": .int(9)]), args("pr_list"), args("issue_create", ["title": .string("t"), "body": .string("b")]),
                     args("issue_comment", ["issue": .int(5), "body": .string("b")])] {
            let text = await run(call, recorder, allowed: false)
            #expect(text.contains("not allowed"), "\(text)")
        }
        #expect(recorder.sent.isEmpty)
    }

    // MARK: writes

    @Test("issue_create posts its title and body as a new issue and says where it is")
    func issueCreate() async {
        let recorder = Recorder()
        let text = await run(args("issue_create", ["title": .string("A bug"), "body": .string("Steps.")]), recorder)
        #expect(text == "Opened issue #9: https://github.com/sackheads/iris/issues/9", "\(text)")
        let sent = recorder.sent.first
        #expect(sent?.method == "POST" && sent?.url.hasSuffix("/repos/sackheads/iris/issues") == true)
        #expect(sent?.body["title"] as? String == "A bug" && sent?.body["body"] as? String == "Steps.")
    }

    @Test("issue_create and issue_comment refuse an empty title, an oversized body or a bad number, sending nothing")
    func writeShapes() async {
        let recorder = Recorder()
        let big = String(repeating: "x", count: VCSTool.maxBodyBytes + 1)
        for call in [args("issue_create", ["title": .string(" "), "body": .string("b")]),
                     args("issue_create", ["title": .string(String(repeating: "t", count: 257)), "body": .string("b")]),
                     args("issue_create", ["title": .string("t"), "body": .string(big)]),
                     args("issue_comment", ["issue": .int(0), "body": .string("b")]),
                     args("issue_comment", ["issue": .int(5), "body": .string(big)])] {
            let text = await run(call, recorder)
            #expect(text.hasPrefix("Error:") || text.hasPrefix("Refused:"), "\(text)")
        }
        #expect(recorder.sent.isEmpty)
    }

    @Test("issue_comment posts to the issue's comments")
    func issueComment() async {
        let recorder = Recorder()
        let text = await run(args("issue_comment", ["issue": .int(5), "body": .string("Seen.")]), recorder)
        #expect(text.hasPrefix("Posted comment"), "\(text)")
        #expect(recorder.sent.first?.method == "POST" && recorder.sent.first?.url.hasSuffix("/repos/sackheads/iris/issues/5/comments") == true)
        #expect(recorder.sent.first?.body["body"] as? String == "Seen.")
    }

    // MARK: the outbound gate (#812)

    @Test("every write is outbound (Brian: every public vcs write); fetch, resolve and the reads aren't")
    func outboundActions() {
        for action in VCSTool.Action.allCases {
            let outbound = OutboundTools.isOutbound(VCSTool.name, args: ["action": .string(action.rawValue)], readOnlyMCPTools: [],
                                                    ownerTypedTurn: true)
            #expect(!OutboundTools.isOutbound(VCSTool.name, args: ["action": .string(action.rawValue)], readOnlyMCPTools: [],
                                              ownerTypedTurn: false), "\(action): not on a turn the owner didn't type")
            #expect(outbound == [.push, .prCreate, .prComment, .prReady, .issueCreate, .issueComment].contains(action), Comment(rawValue: action.rawValue))
            #expect(outbound == action.writes, "the outbound set is the write set, which the taint rule covers too")
        }
        #expect(!OutboundTools.isOutbound(VCSTool.name, args: [:], readOnlyMCPTools: []), "no action: vcs refuses it before any gate")
        #expect(OutboundTools.isOutbound("gmail_send_email", args: [:], readOnlyMCPTools: []), "other tools keep their name rule")
    }
}

/// #1862: the outbound gate on a real turn: the owner's own typed turn in a conversation that has read outside text.
@MainActor
@Suite("vcs tool: public writes ask after outside text (#1862)", .timeLimit(.minutes(1)))
struct VCSOutboundGateTests {
    private final class Approver: AuxiliaryInferenceEngine, @unchecked Sendable {
        func loadModel(config: AuxiliaryModelConfig) async throws {}
        func unloadModel() async {}
        func generate(prompt: String, jsonSchema: String?) async throws -> String { #"{"decision":"APPROVE","reason":"routine"}"# }
    }

    struct Outcome {
        var asked: ToolApprovalRequest?
        var sent: [VCSVerbsTests.Recorder.Sent]
        var result: String
    }

    /// One owner-typed turn calling `vcs` `action`; a dialog it raises is answered `answer`.
    /// Each action in a fresh conversation, with the allowance set first when `allowVCS`.
    private func turns(_ actions: [String], tainted: Bool, allowVCS: Bool) async throws -> [Outcome] {
        var outcomes: [Outcome] = []
        for action in actions { outcomes.append(try await turn(action, tainted: tainted, allowVCS: allowVCS)) }
        return outcomes
    }

    private func turn(_ action: String, tainted: Bool, answer: AppState.ApprovalResolution = .approve,
                      allowVCS: Bool = false, yolo: Bool = false, peerInput: Bool = false) async throws -> Outcome {
        let app = AppState()
        app.conversations.removeAll()
        let id = UUID()
        app.createNewConversation(id: id)
        if let idx = app.conversations.firstIndex(where: { $0.id == id }) { app.conversations[idx].hasUntrustedToolOutput = tainted }
        // The card's "Allow in This Conversation", clicked earlier: it allows the tool.
        if allowVCS { app.allowOutboundInConversation(VCSTool.name, conversationId: id) }
        if yolo { app.setYoloMode(true, for: id); #expect(app.isYoloMode(id)) }
        // A peer's message reached the conversation earlier (#1929): it latches for good, and turns /yolo off.
        if peerInput, let idx = app.conversations.firstIndex(where: { $0.id == id }) {
            app.conversations[idx].hasPeerInput = true
            #expect(!app.isYoloMode(id))
        }
        let args: [String: JSONValue] = ["action": .string(action), "repo": .string("sackheads/iris"), "issue": .int(5), "pr": .int(9),
                                         "path": .string("README.md"), "title": .string("t"), "body": .string("b"), "branch": .string("feature-x"), "head": .string("feature-x")]
        // A standing rule for the call, and Vibecop approving: neither may answer the ask. The rule is in this test's own
        // permissions, never the process's (Invariant 7).
        app.permissions = PermissionManager(paths: IrisPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent("iris-1862-p-\(UUID().uuidString)")))
        app.permissions.allowGlobally(toolName: VCSTool.name, details: OutboundTools.approvalDetails(tool: VCSTool.name, args: args))
        let call = FunctionCall(name: VCSTool.name, args: args)
        let part = Part(text: nil, functionCall: call, functionResponse: nil, thought_signature: nil, thoughtSignature: nil)
        let model = FakeLLMClient(responses: [
            GeminiResponse(candidates: [Candidate(content: Content(role: "model", parts: [part]))], usageMetadata: nil),
            GeminiResponse(candidates: [Candidate(content: Content(role: "model", parts: [Part(text: "done")]))], usageMetadata: nil),
        ])
        let engine = IrisEngine(state: app, tier: .medium, principal: .main, client: model, retryDelays: [],
                                protectionEnabled: false, sessionPeerCount: 0, githubToolsEnabled: true)
        let recorder = VCSVerbsTests.Recorder()
        let mirror = VCSMirror(root: FileManager.default.temporaryDirectory.appendingPathComponent("iris-1862-\(UUID().uuidString)"),
                               remoteURL: { _ in "/nonexistent" }, credentialConfig: [])
        let scoped = VCSTool.Scoped(client: VCSVerbsTests.client(recorder), mirror: mirror)
        let task = Task {
            await VCSTool.$scoped.withValue(scoped) {
                await AuxiliaryModelManager.$scopedEngines.withValue(["vibecop": Approver()]) {
                    await engine.processInput("go", source: "UI", conversationId: id)
                }
            }
        }
        var asked: ToolApprovalRequest?
        let deadline = TestClock.deadline(5)
        while TestClock.now() < deadline {
            if let request = app.pendingApprovals.first { asked = request; app.resolveApproval(id: request.id, answer); break }
            if task.isCancelled { break }
            try await Task.sleep(nanoseconds: 5_000_000)
            if app.conversations.first(where: { $0.id == id })?.history.contains(where: { $0.parts.contains { $0.functionResponse != nil } }) == true { break }
        }
        try await value(of: task)
        let responses = app.conversations.first { $0.id == id }?.history.flatMap { $0.parts }.compactMap { $0.functionResponse } ?? []
        return Outcome(asked: asked, sent: recorder.sent, result: responses.compactMap { $0.response["result"]?.stringValue }.joined(separator: "\n"))
    }

    nonisolated static let publicWrites = ["push", "pr_create", "pr_comment", "pr_ready", "issue_create", "issue_comment"]

    /// The call reached its executor: an HTTP write sent a request; a push (git, through the mirror, no HTTP) got a
    /// result that isn't the gate's refusal.
    private func ran(_ outcome: Outcome, _ action: String) -> Bool {
        action == "push" ? !outcome.result.isEmpty && !outcome.result.contains(IrisEngine.deniedToolResult) : !outcome.sent.isEmpty
    }

    @Test("Brian: every public vcs write asks once after outside text, person-only with Allow in This Conversation; a rule and Vibecop's APPROVE don't answer",
          arguments: publicWrites)
    func taintedAsks(_ action: String) async throws {
        let outcome = try await turn(action, tainted: true)
        let asked = try #require(outcome.asked, "\(action) asks: \(outcome.result)")
        #expect(asked.humanOnly && asked.offersConversationAllow && !asked.offersAlwaysAllow)
        #expect(asked.details.contains("posts and pushes to GitHub, publicly, as Iris's account"), "\(asked.details)")
        #expect(ran(outcome, action), "approved, it runs: \(outcome.result)")
    }

    @Test("a Deny runs nothing", arguments: publicWrites)
    func taintedDenied(_ action: String) async throws {
        let outcome = try await turn(action, tainted: true, answer: .deny)
        #expect(outcome.asked != nil)
        #expect(outcome.sent.isEmpty && outcome.result.contains(IrisEngine.deniedToolResult), "\(outcome.result)")
    }

    @Test("with no outside text read, none asks", arguments: publicWrites)
    func cleanDoesntAsk(_ action: String) async throws {
        let outcome = try await turn(action, tainted: false)
        #expect(outcome.asked == nil)
        #expect(ran(outcome, action), "\(outcome.result)")
    }

    @Test("Allow in This Conversation is the tool's: after it, every public write runs unasked there, and its help says it covers them all")
    func conversationAllowCoversBoth() async throws {
        let outcomes = try await turns(Self.publicWrites, tainted: true, allowVCS: true)
        for (action, outcome) in zip(Self.publicWrites, outcomes) {
            #expect(outcome.asked == nil, "\(action): \(outcome.result)")
            #expect(ran(outcome, action), "\(action): \(outcome.result)")
        }
        #expect(OutboundTools.conversationAllowHelp(tool: VCSTool.name).contains("pushes, pull requests, comments, issues"))
    }

    @Test("a job can't exempt vcs: a job's run is never offered it, so the exemption would promise a reach it hasn't")
    func jobExemptionRefused() {
        let refusal = OutboundTools.exemptionRefusal([VCSTool.name], profile: .mutating, readOnlyMCPTools: [])
        #expect(refusal?.text.contains("`vcs` never runs in a job") == true, "\(refusal?.text ?? "nil")")
    }

    @Test("reads never ask, after outside text too, with /yolo on or off",
          arguments: ["pr_diff", "pr_list", "pr_reviews", "pr_file"], [false, true])
    func readsDontAsk(_ action: String, yolo: Bool) async throws {
        let outcome = try await turn(action, tainted: true, yolo: yolo)
        #expect(outcome.asked == nil)
        #expect(!outcome.sent.isEmpty && outcome.sent.allSatisfy { $0.method == "GET" }, "\(outcome.result)")
    }

    @Test("Brian (I-416): /yolo skips the public-write ask after outside text, as for email; with it off, the same call asks",
          arguments: publicWrites)
    func yoloSkipsTheAsk(_ action: String) async throws {
        let on = try await turn(action, tainted: true, yolo: true)
        #expect(on.asked == nil, "\(action) under /yolo: \(on.result)")
        #expect(ran(on, action), "\(action) runs under /yolo: \(on.result)")
        let off = try await turn(action, tainted: true, answer: .deny)
        let asked = try #require(off.asked, "\(action) with /yolo off asks: \(off.result)")
        #expect(asked.humanOnly && asked.offersConversationAllow)
        #expect(!ran(off, action), "denied, it doesn't run: \(off.result)")
    }

    @Test("#1929 (dev-3, planner): a peer's message is outside text: in an untainted conversation with no role, the owner's typed write asks once, then posts",
          arguments: ["pr_comment", "push", "pr_ready"])
    func peerInputAloneAsks(_ action: String) async throws {
        let outcome = try await turn(action, tainted: false, peerInput: true)
        let asked = try #require(outcome.asked, "\(action) asks: \(outcome.result)")
        #expect(asked.humanOnly && asked.offersConversationAllow)
        #expect(ran(outcome, action), "approved, it runs: \(outcome.result)")
    }

    @Test("a rotated Iris conversation (#1317) carries the old one's peer input but not its taint: its write asks too")
    func rotatedShapeAsks() async throws {
        // `ConversationRotation` marks the new conversation `notePeerInput` and leaves `hasUntrustedToolOutput` off, on purpose.
        let outcome = try await turn("pr_comment", tainted: false, answer: .deny, peerInput: true)
        #expect(outcome.asked != nil && !ran(outcome, "pr_comment"), "\(outcome.result)")
    }

    @Test("#1929: after a peer's message, the owner's own typed turn asks once, isn't refused, and runs when approved; /yolo stays off",
          arguments: publicWrites)
    func ownerTypedAfterPeerInputAsks(_ action: String) async throws {
        let verb = try #require(VCSTool.Action(rawValue: action))
        let refused = try #require(VCSTool.taintRefusal(verb, tainted: true, ownerAttended: false))
        let approved = try await turn(action, tainted: true, peerInput: true)
        let asked = try #require(approved.asked, "\(action) asks: \(approved.result)")
        #expect(asked.humanOnly && asked.offersConversationAllow)
        #expect(!approved.result.contains(refused), "\(action) isn't refused as unattended: \(approved.result)")
        #expect(ran(approved, action), "approved, it runs: \(approved.result)")
        let underYolo = try await turn(action, tainted: true, answer: .deny, yolo: true, peerInput: true)
        #expect(underYolo.asked != nil, "/yolo was on, but the peer's message turned it off: \(underYolo.result)")
        #expect(!ran(underYolo, action), "denied, it doesn't run: \(underYolo.result)")
    }
}

/// #1929: whose turn `vcsTurn` says is the owner's attended one, after a peer's message reached the conversation.
@MainActor
@Suite("vcs: a peer's message doesn't make the owner's own typed turn unattended (#1929)", .timeLimit(.minutes(1)))
struct VCSOwnerTurnAfterPeerTests {
    /// The app is returned so the test holds it: the engine keeps its state weakly, and a freed one refuses every call
    /// for want of a caller, which a refusal test would read as a pass (dev-3's review).
    private func world(_ shape: (inout Conversation) -> Void = { _ in }) -> (AppState, IrisEngine, UUID) {
        let app = AppState()
        app.conversations.removeAll()
        let id = UUID()
        app.createNewConversation(id: id)
        let idx = app.conversations.firstIndex { $0.id == id }!
        app.conversations[idx].hasUntrustedToolOutput = true
        app.conversations[idx].hasPeerInput = true
        shape(&app.conversations[idx])
        let engine = IrisEngine(state: app, tier: .medium, principal: .main, client: FakeLLMClient(responses: []), retryDelays: [],
                                protectionEnabled: false, sessionPeerCount: 0, githubToolsEnabled: true)
        return (app, engine, id)
    }

    /// The engine still sees the conversation: its taint reads true only through a live state.
    private func live(_ app: AppState, _ engine: IrisEngine, _ id: UUID) async -> Bool {
        let turn = await engine.vcsTurn(id)
        return turn.tainted && app.conversations.contains { $0.id == id }
    }

    private func refusal(_ engine: IrisEngine, _ id: UUID, ownerTyped: Bool) async -> String? {
        let call = FunctionCall(name: VCSTool.name, args: ["action": .string("pr_comment"), "repo": .string("sackheads/iris"),
                                                           "pr": .int(9), "body": .string("b")])
        return await VCSTool.$ownerTypedTurn.withValue(ownerTyped) { await engine.vcsDispatchRefusal(call, conversationId: id) }
    }

    @Test("the owner's typed turn is attended, so its tainted write isn't refused here (outboundGate asks it)")
    func ownerTyped() async {
        let (app, engine, id) = world()
        let turn = await VCSTool.$ownerTypedTurn.withValue(true) { await engine.vcsTurn(id) }
        #expect(turn.ownerAttended && turn.caller == .owner && turn.tainted)
        #expect(await refusal(engine, id, ownerTyped: true) == nil)
        #expect(await live(app, engine, id))
    }

    @Test("a turn the owner didn't type (a peer's, a tick, an alarm) is still refused")
    func notOwnerTyped() async {
        let (app, engine, id) = world()
        #expect(await live(app, engine, id), "the refusal is the turn's, not a freed state's")
        #expect(await refusal(engine, id, ownerTyped: false) == VCSTool.noCallerRefusal)
        let (roleApp, roleEngine, roleId) = world { $0.role = "dev" }
        #expect(await live(roleApp, roleEngine, roleId))
        let refused = await refusal(roleEngine, roleId, ownerTyped: false)
        #expect(refused?.contains("With nobody watching") == true, "\(refused ?? "nil")")
    }

    @Test("a background run's conversation and a guest's are still refused, typed or not", arguments: ["background", "guest"])
    func backgroundAndGuest(_ kind: String) async {
        let (app, engine, id) = world { kind == "background" ? ($0.isBackground = true) : ($0.isGuest = true) }
        #expect(await live(app, engine, id), "the refusal is the turn's, not a freed state's")
        let turn = await VCSTool.$ownerTypedTurn.withValue(true) { await engine.vcsTurn(id) }
        #expect(!turn.ownerAttended)
        #expect(await refusal(engine, id, ownerTyped: true) != nil)
    }
}

/// #1929 (#1926's addendum): Brian typed a steer into a running /loop tick, and its vcs write was refused, so he had to wait
/// for the loop to go idle and type it again. The owner's own composer steer now makes the rest of that turn theirs for vcs.
@MainActor
@Suite("vcs: the owner's steer into a running tick makes the rest of that turn theirs (#1929)", .timeLimit(.minutes(1)))
struct VCSOwnerSteerTests {
    struct Outcome { var asked: ToolApprovalRequest?; var sent: Int; var result: String }

    /// One `/loop` tick (source `Loop`) in a role session that has read outside text, calling `vcs pr_comment`. `steer`
    /// is queued while the tick runs, before its first model round reads it.
    private func tick(steer: AppState.PendingUserMessage.Origin?, app: AppState? = nil, id: UUID? = nil,
                      role: String? = "dogfood", unattended: Bool = false, yolo: Bool = false,
                      peerInput: Bool = false) async throws -> (Outcome, AppState, UUID) {
        let app = app ?? AppState()
        let id = id ?? UUID()
        if app.conversations.first(where: { $0.id == id }) == nil {
            app.conversations.removeAll()
            app.createNewConversation(id: id)
        }
        let idx = try #require(app.conversations.firstIndex { $0.id == id })
        app.conversations[idx].hasUntrustedToolOutput = true
        app.conversations[idx].role = role   // Brian's was a role session
        if unattended { app.conversations[idx].loop = ConversationLoop(prompt: "tick", intervalSeconds: 600, cap: 5, unattended: true) }
        if yolo { app.setYoloMode(true, for: id) }
        if peerInput { app.conversations[idx].hasPeerInput = true }
        let args: [String: JSONValue] = ["action": .string("pr_comment"), "repo": .string("sackheads/iris"), "pr": .int(9), "body": .string("b")]
        let part = Part(text: nil, functionCall: FunctionCall(name: VCSTool.name, args: args), functionResponse: nil,
                        thought_signature: nil, thoughtSignature: nil)
        let model = FakeLLMClient(responses: [
            GeminiResponse(candidates: [Candidate(content: Content(role: "model", parts: [part]))], usageMetadata: nil),
            GeminiResponse(candidates: [Candidate(content: Content(role: "model", parts: [Part(text: "done")]))], usageMetadata: nil),
        ])
        let queued = OSAllocatedUnfairLock(initialState: false)
        let engine = IrisEngine(state: app, tier: .medium, principal: .main, client: model, retryDelays: [],
                                protectionEnabled: false, sessionPeerCount: 0,
                                roundStartHook: { _ in
            guard let steer, !queued.withLock({ let was = $0; $0 = true; return was }) else { return }
            await MainActor.run {
                app.enqueuePendingUserMessage(text: "post it", attachments: [], for: id, isPeer: steer == .peer)
            }
        }, githubToolsEnabled: true)
        let recorder = VCSVerbsTests.Recorder()
        let mirror = VCSMirror(root: FileManager.default.temporaryDirectory.appendingPathComponent("iris-1929-\(UUID().uuidString)"),
                               remoteURL: { _ in "/nonexistent" }, credentialConfig: [])
        let scoped = VCSTool.Scoped(client: VCSVerbsTests.client(recorder), mirror: mirror)
        let before = app.conversations[idx].history.count
        let task = Task { await VCSTool.$scoped.withValue(scoped) { await engine.processInput("tick", source: IrisEngine.loopSource, conversationId: id) } }
        var asked: ToolApprovalRequest?
        let deadline = TestClock.deadline(5)
        while TestClock.now() < deadline {
            if let request = app.pendingApprovals.first { asked = request; app.resolveApproval(id: request.id, .approve); break }
            try await Task.sleep(nanoseconds: 5_000_000)
            let history = app.conversations.first(where: { $0.id == id })?.history ?? []
            if history.dropFirst(before).contains(where: { $0.parts.contains { $0.functionResponse != nil } }) { break }
        }
        try await value(of: task)
        let history = app.conversations.first(where: { $0.id == id })?.history ?? []
        let result = history.dropFirst(before).flatMap(\.parts).compactMap { $0.functionResponse?.response["result"]?.stringValue }.joined(separator: "\n")
        return (Outcome(asked: asked, sent: recorder.sent.count, result: result), app, id)
    }

    @Test("Brian's case: a composer steer into a running tick, then a tainted vcs write in that same turn, asks and isn't refused")
    func ownerSteerAsks() async throws {
        let (outcome, _, _) = try await tick(steer: .user)
        let asked = try #require(outcome.asked, "the write asks: \(outcome.result)")
        #expect(asked.humanOnly)
        #expect(!outcome.result.contains(VCSTool.noCallerRefusal) && !outcome.result.contains("With nobody watching"), "\(outcome.result)")
        #expect(outcome.sent == 1, "approved, it posts: \(outcome.result)")
    }

    @Test("on an unattended loop's tick, the owner's steer gets the live ask an attended turn gets: not the fleet judge, not a hold, not \"denied\" (the minder's review)")
    func unattendedSteerAsksLive() async throws {
        let (outcome, app, id) = try await tick(steer: .user, unattended: true)
        #expect(app.conversations.first { $0.id == id }?.loop?.unattended == true)
        let asked = try #require(outcome.asked, "a live ask: \(outcome.result)")
        #expect(asked.humanOnly && asked.offersConversationAllow)
        #expect(!outcome.result.contains(IrisEngine.deniedToolResult) && outcome.sent == 1, "approved, it posts: \(outcome.result)")
    }

    @Test("under /yolo with no peer's message, a steered unattended tick's write runs unasked, as a typed turn's does (dev-3's #1933 review)")
    func steeredUnattendedTickUnderYoloRuns() async throws {
        let (outcome, app, id) = try await tick(steer: .user, unattended: true, yolo: true)
        #expect(app.isYoloMode(id), "/yolo is on: no peer's message turned it off")
        #expect(outcome.asked == nil, "no ask under /yolo: \(outcome.result)")
        #expect(outcome.sent == 1, "it runs: \(outcome.result)")
        #expect(!outcome.result.contains(IrisEngine.deniedToolResult), "\(outcome.result)")
    }

    @Test("the control: after a peer's message /yolo is off, so the same steered unattended tick's write asks")
    func steeredUnattendedTickUnderYoloAfterPeerAsks() async throws {
        let (outcome, app, id) = try await tick(steer: .user, unattended: true, yolo: true, peerInput: true)
        #expect(!app.isYoloMode(id), "a peer's message turns /yolo off")
        let asked = try #require(outcome.asked, "it asks: \(outcome.result)")
        #expect(asked.humanOnly && asked.offersConversationAllow)
        #expect(outcome.sent == 1, "approved, it posts: \(outcome.result)")
    }

    @Test("in a plain conversation with no role, a tick isn't offered vcs until the owner's steer; then it is, and the write asks (the minder's review)")
    func plainConversationSteerOffersVCS() async throws {
        let (steered, _, _) = try await tick(steer: .user, role: nil)
        let asked = try #require(steered.asked, "offered and asked: \(steered.result)")
        #expect(asked.humanOnly)
        #expect(steered.sent == 1, "approved, it posts: \(steered.result)")
        let (peer, _, _) = try await tick(steer: .peer, role: nil)
        #expect(peer.asked == nil && peer.sent == 0)
        // Not offered: #811's dispatcher refuses it first, or, held for a steer that never came, vcs's own caller check does.
        #expect(peer.result.contains("is not one of the tools offered") || peer.result.contains(VCSTool.noCallerRefusal),
                "a peer's message doesn't make it the owner's: \(peer.result)")
    }

    @Test("a peer's message into the same tick doesn't make it the owner's: refused, no ask")
    func peerSteerRefused() async throws {
        let (outcome, _, _) = try await tick(steer: .peer)
        #expect(outcome.asked == nil && outcome.sent == 0)
        #expect(outcome.result.contains("With nobody watching"), "\(outcome.result)")
    }

    @Test("the next tick, with no steer, starts as nobody's again")
    func nextTickStartsFalse() async throws {
        let (first, app, id) = try await tick(steer: .user)
        #expect(first.sent == 1)
        let (second, _, _) = try await tick(steer: nil, app: app, id: id)
        #expect(second.asked == nil && second.sent == 0)
        #expect(second.result.contains("With nobody watching"), "\(second.result)")
    }

    @Test("delegate_external doesn't read the steer: only a turn the owner typed may delegate")
    func delegateUnchanged() async {
        let app = AppState()
        app.conversations.removeAll()
        let id = UUID()
        app.createNewConversation(id: id)
        let engine = IrisEngine(state: app, tier: .medium, principal: .main, client: FakeLLMClient(responses: []), retryDelays: [],
                                protectionEnabled: false, sessionPeerCount: 0, githubToolsEnabled: true)
        let steer = VCSTool.OwnerSteer()
        steer.mark()
        await VCSTool.$ownerSteer.withValue(steer) {
            #expect(VCSTool.ownerAtTurn)
            #expect(await engine.delegateOwnerTyped(id) == false)
        }
        // The control, with the app held (the engine keeps it weakly): a turn the owner typed may delegate.
        #expect(await VCSTool.$ownerTypedTurn.withValue(true) { await engine.delegateOwnerTyped(id) })
        #expect(app.conversations.contains { $0.id == id })
    }
}

/// #1926 (Brian, option a: "a sounds good. In general I'd like to fix bugs like this."): an attended `/loop` tick or an
/// alarm's turn in the owner's own conversation is theirs for vcs, as a typed or steered turn is. The Iris Reviewer loop
/// read a PR, then couldn't post its comment.
@MainActor
@Suite("vcs: the owner's own attended tick or alarm writes as their typed turn does (#1926)", .timeLimit(.minutes(1)))
struct VCSAttendedTickTests {
    struct Outcome { var asked: ToolApprovalRequest?; var sent: Int; var result: String }
    struct Shape {
        var role: String? = "reviewer"
        var loop: ConversationLoop? = ConversationLoop(prompt: "review open PRs", intervalSeconds: 600, cap: 5)
        var source = IrisEngine.loopSource
        var tainted = true
        var peerInput = false
        var guestOrigin = false
        var background = false
        var yolo = false
        var allowVCS = false
    }

    /// One turn calling `vcs pr_comment`, any dialog answered `answer`. The app is returned so the test holds it: the
    /// engine keeps its state weakly.
    private func turn(_ shape: Shape, answer: AppState.ApprovalResolution = .approve, app reuse: (AppState, UUID)? = nil)
        async throws -> (Outcome, AppState, UUID) {
        let app = reuse?.0 ?? AppState()
        let id = reuse?.1 ?? UUID()
        if reuse == nil {
            app.conversations.removeAll()
            app.createNewConversation(id: id)
            let idx = try #require(app.conversations.firstIndex { $0.id == id })
            app.conversations[idx].role = shape.role
            app.conversations[idx].loop = shape.loop
            app.conversations[idx].hasUntrustedToolOutput = shape.tainted
            app.conversations[idx].hasPeerInput = shape.peerInput
            app.conversations[idx].isBackground = shape.background
            if shape.guestOrigin { app.markGuestOriginTurn(id) }
            if shape.yolo { app.setYoloMode(true, for: id) }
            if shape.allowVCS { app.allowOutboundInConversation(VCSTool.name, conversationId: id) }
        }
        let args: [String: JSONValue] = ["action": .string("pr_comment"), "repo": .string("sackheads/iris"), "pr": .int(9), "body": .string("b")]
        let part = Part(text: nil, functionCall: FunctionCall(name: VCSTool.name, args: args), functionResponse: nil,
                        thought_signature: nil, thoughtSignature: nil)
        let model = FakeLLMClient(responses: [
            GeminiResponse(candidates: [Candidate(content: Content(role: "model", parts: [part]))], usageMetadata: nil),
            GeminiResponse(candidates: [Candidate(content: Content(role: "model", parts: [Part(text: "done")]))], usageMetadata: nil),
        ])
        let engine = IrisEngine(state: app, tier: .medium, principal: .main, client: model, retryDelays: [],
                                protectionEnabled: false, sessionPeerCount: 0, githubToolsEnabled: true)
        let recorder = VCSVerbsTests.Recorder()
        let mirror = VCSMirror(root: FileManager.default.temporaryDirectory.appendingPathComponent("iris-1926-\(UUID().uuidString)"),
                               remoteURL: { _ in "/nonexistent" }, credentialConfig: [])
        let scoped = VCSTool.Scoped(client: VCSVerbsTests.client(recorder), mirror: mirror)
        let before = app.conversations.first { $0.id == id }?.history.count ?? 0
        let source = shape.source
        let task = Task { await VCSTool.$scoped.withValue(scoped) { await engine.processInput("tick", source: source, conversationId: id) } }
        var asked: ToolApprovalRequest?
        let deadline = TestClock.deadline(5)
        while TestClock.now() < deadline {
            if let request = app.pendingApprovals.first { asked = request; app.resolveApproval(id: request.id, answer); break }
            try await Task.sleep(nanoseconds: 5_000_000)
            let history = app.conversations.first(where: { $0.id == id })?.history ?? []
            if history.dropFirst(before).contains(where: { $0.parts.contains { $0.functionResponse != nil } }) { break }
        }
        try await value(of: task)
        let history = app.conversations.first(where: { $0.id == id })?.history ?? []
        let result = history.dropFirst(before).flatMap(\.parts).compactMap { $0.functionResponse?.response["result"]?.stringValue }.joined(separator: "\n")
        // Writes only: a held write still reads the pull request to describe it.
        return (Outcome(asked: asked, sent: recorder.sent.filter { $0.method != "GET" }.count, result: result), app, id)
    }

    @Test("the Iris Reviewer's shape: an attended role-session tick after reading a PR asks for its pr_comment, and a yes posts")
    func attendedTickAsks() async throws {
        let (outcome, app, _) = try await turn(Shape())
        let asked = try #require(outcome.asked, "it asks: \(outcome.result)")
        #expect(asked.humanOnly && asked.offersConversationAllow)
        #expect(outcome.sent == 1 && !outcome.result.contains("With nobody watching"), "\(outcome.result)")
        #expect(!app.conversations.isEmpty)
    }

    @Test("a set_alarm wake-up in the owner's conversation is the same")
    func alarmAsks() async throws {
        let (outcome, app, _) = try await turn(Shape(loop: ConversationLoop(prompt: "check CI", intervalSeconds: 60, cap: 1, isAlarm: true)))
        #expect(outcome.asked != nil && outcome.sent == 1, "\(outcome.result)")
        #expect(!app.conversations.isEmpty)
    }

    @Test("Allow in This Conversation, given once, covers the next tick's write")
    func conversationAllowCoversTheNextTick() async throws {
        let (first, app, id) = try await turn(Shape())
        #expect(first.asked != nil)
        app.allowOutboundInConversation(VCSTool.name, conversationId: id)
        let (next, _, _) = try await turn(Shape(), app: (app, id))
        #expect(next.asked == nil && next.sent == 1, "\(next.result)")
    }

    @Test("under /yolo with no peer's message, an attended tick's write runs unasked, as a typed turn's does")
    func attendedTickUnderYoloRuns() async throws {
        let (outcome, app, id) = try await turn(Shape(yolo: true))
        #expect(app.isYoloMode(id))
        #expect(outcome.asked == nil && outcome.sent == 1, "\(outcome.result)")
    }

    @Test("after a peer's message, an attended tick with no tool taint asks, under /yolo too: stricter than before, when it posted unasked (dev-2's review)",
          arguments: [false, true])
    func attendedTickAfterPeerAsks(_ yolo: Bool) async throws {
        let (outcome, app, id) = try await turn(Shape(tainted: false, peerInput: true, yolo: yolo))
        #expect(!app.isYoloMode(id), "a peer's message turns /yolo off")
        let asked = try #require(outcome.asked, "it asks: \(outcome.result)")
        #expect(asked.humanOnly && outcome.sent == 1, "approved, it posts: \(outcome.result)")
    }

    @Test("the control: the same attended tick with no peer's message and no taint posts unasked, as a typed turn's untainted write does")
    func untaintedAttendedTickRuns() async throws {
        let (outcome, app, _) = try await turn(Shape(tainted: false))
        #expect(outcome.asked == nil && outcome.sent == 1, "\(outcome.result)")
        #expect(!app.conversations.isEmpty)
    }

    @Test("an --unattended tick is unchanged: no dialog, its write held for the person and not run")
    func unattendedTickUnchanged() async throws {
        let (outcome, app, _) = try await turn(Shape(loop: ConversationLoop(prompt: "review", intervalSeconds: 600, cap: 5, unattended: true)))
        #expect(outcome.asked == nil && outcome.sent == 0, "\(outcome.result)")
        #expect(!app.conversations.isEmpty)
    }

    @Test("a plain conversation's --unattended tick isn't offered vcs at all")
    func plainUnattendedTickNotOffered() async throws {
        let (outcome, app, _) = try await turn(Shape(role: nil, loop: ConversationLoop(prompt: "review", intervalSeconds: 600, cap: 5, unattended: true)))
        #expect(outcome.asked == nil && outcome.sent == 0, "\(outcome.result)")
        #expect(outcome.result.contains(VCSTool.noCallerRefusal), "refused as not offered: \(outcome.result)")
        #expect(!app.conversations.isEmpty)
    }

    @Test("a peer-started turn, a guest's turn and a background run's are still refused", arguments: ["peer", "guest", "background"])
    func othersStillRefused(_ kind: String) async throws {
        let shape: Shape = kind == "peer" ? Shape(source: IrisEngine.peerSource) : kind == "guest" ? Shape(guestOrigin: true) : Shape(background: true)
        let (outcome, app, _) = try await turn(shape)
        #expect(outcome.asked == nil && outcome.sent == 0, "\(kind): \(outcome.result)")
        #expect(!app.conversations.isEmpty)
    }

    @Test("a Loop-sourced turn in a conversation with no loop isn't a tick: still refused")
    func noLoopNoTick() async throws {
        let (outcome, app, _) = try await turn(Shape(loop: nil))
        #expect(outcome.asked == nil && outcome.sent == 0, "\(outcome.result)")
        #expect(!app.conversations.isEmpty)
    }

    @Test("a plain conversation's attended tick is offered vcs, and its write asks")
    func plainConversationTickAsks() async throws {
        let (outcome, app, _) = try await turn(Shape(role: nil))
        #expect(outcome.asked != nil && outcome.sent == 1, "\(outcome.result)")
        #expect(!app.conversations.isEmpty)
    }

    @Test("delegate_external doesn't read the tick: only a turn the owner typed may delegate")
    func delegateUnchanged() async {
        let app = AppState()
        app.conversations.removeAll()
        let id = UUID()
        app.createNewConversation(id: id)
        let engine = IrisEngine(state: app, tier: .medium, principal: .main, client: FakeLLMClient(responses: []), retryDelays: [],
                                protectionEnabled: false, sessionPeerCount: 0, githubToolsEnabled: true)
        await VCSTool.$ownerTick.withValue(true) {
            #expect(VCSTool.ownerAtTurn)
            #expect(await engine.delegateOwnerTyped(id) == false)
        }
        #expect(await VCSTool.$ownerTypedTurn.withValue(true) { await engine.delegateOwnerTyped(id) }, "the control")
        #expect(!app.conversations.isEmpty)
    }
}
