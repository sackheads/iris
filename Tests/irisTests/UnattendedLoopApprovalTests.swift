import Testing
import Foundation
@testable import IrisKit

/// #1425 A2: a call an unattended loop held becomes one Inbox item with the exact call bound to it. Brian's answer
/// there runs that bound call, once, in its own directory, and its result reaches the loop as an event; "don't run"
/// runs nothing.
@MainActor
@Suite("Unattended loops ask Brian in the Inbox (#1425 A2)", .serialized, .timeLimit(.minutes(1)))
struct UnattendedLoopApprovalTests {
    private func setUp() throws -> (AppState, URL) {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("iris-1425b-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let state = AppState(store: try ConversationStore.inMemory(), tier2Provisioning: .provisioned, tier3Provisioning: .provisioned,
                             createIfEmpty: false, emitLaunchNotices: false)
        state.permissions = PermissionManager(paths: IrisPaths(root: root.appendingPathComponent("iris-home")))
        state.autoApproveTools = false
        state.vibecopEnabledOverride = false
        return (state, URL(fileURLWithPath: IrisPaths.realPath(root.path)))
    }

    private func looping(_ state: AppState, tainted: Bool = false) -> UUID {
        let id = state.createNewConversation(isBackground: false, select: false)
        let idx = state.conversations.firstIndex { $0.id == id }!
        state.conversations[idx].loop = ConversationLoop(prompt: "check the board", intervalSeconds: 600, cap: 5, unattended: true)
        state.conversations[idx].hasUntrustedToolOutput = tainted
        return id
    }

    private func hold(_ state: AppState, _ id: UUID, _ command: String, cwd: URL, humanOnly: Bool = false) async {
        await hold(state, id, tool: "run_command", details: command, args: ["command": .string(command)], cwd: cwd, humanOnly: humanOnly)
    }

    private func hold(_ state: AppState, _ id: UUID, tool: String, details: String, args: [String: JSONValue], cwd: URL,
                      humanOnly: Bool = false) async {
        _ = await UnattendedLoop.$turn.withValue(true) {
            await state.requestApprovalSource(toolName: tool, details: details, args: args,
                                              workspace: cwd.path, conversationId: id, humanOnly: humanOnly, isOwner: true)
        }
    }

    private func items(_ state: AppState) throws -> [InboxItem] { try state.store.inbox.openItems() }

    @Test("#907: a write that could complete a git dir is held for the person alone, with the git reason, even past an exact rule")
    func gitDirWriteIsPersonOnly() async throws {
        let (state, root) = try setUp(); defer { try? FileManager.default.removeItem(at: root) }
        let id = looping(state)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("evil.git/refs/heads"), withIntermediateDirectories: true)
        let path = root.appendingPathComponent("evil.git/config").path
        // An exact Always-allow rule for this very path would otherwise run it unasked.
        state.permissions.allowGlobally(toolName: "write_file", details: path)
        await hold(state, id, tool: "write_file", details: path, args: ["path": .string(path), "content": .string("[core]")], cwd: root)
        let item = try #require(try items(state).first)
        #expect(item.options.map(\.id) == [UnattendedLoop.runOnceOption, UnattendedLoop.dontRunOption], "person-only: no Always allow")
        #expect(item.situation.contains(UnattendedLoop.gitDirReason))
        // A plain file beside it is the ordinary hold, Always allow offered.
        let plain = root.appendingPathComponent("notes.md").path
        await hold(state, id, tool: "write_file", details: plain, args: ["path": .string(plain), "content": .string("x")], cwd: root)
        let other = try #require(try items(state).first { $0.situation.contains("notes.md") })
        #expect(other.options.map(\.id).contains(UnattendedLoop.alwaysOption))
    }

    @Test("a held call raises one Inbox item with the exact call bound to it, however often it's held")
    func oneItemPerCall() async throws {
        let (state, root) = try setUp(); defer { try? FileManager.default.removeItem(at: root) }
        let id = looping(state)
        // Not `git push`: since #1453 it's the person's every time (person-only, so no Always allow is offered).
        for _ in 0..<3 { await hold(state, id, "npm install lodash", cwd: root) }
        let open = try items(state)
        #expect(open.count == 1)
        let item = try #require(open.first)
        #expect(item.options.map(\.id) == [UnattendedLoop.runOnceOption, UnattendedLoop.alwaysOption, UnattendedLoop.dontRunOption])
        #expect(item.situation.contains("npm install lodash") && item.situation.contains(UnattendedLoop.noRuleReason))
        #expect(item.deadline == nil && item.responseMode == .optionsAndFreeform, "nothing runs on silence")
        let bound = try #require(try state.store.inbox.loopCall(itemId: item.id))
        #expect(bound.conversationId == id && bound.call.args["command"] == .string("npm install lodash") && bound.call.cwd == root.path)
        #expect(!bound.ran)
    }

    @Test("a person-only call offers no Always allow, and a rule the conversation's taint suspends says so")
    func reasonsAndOptions() async throws {
        let (state, root) = try setUp(); defer { try? FileManager.default.removeItem(at: root) }
        let personOnly = looping(state)
        await hold(state, personOnly, "configure it", cwd: root, humanOnly: true)
        state.permissions.allowGlobally([PermissionRule(toolName: "run_command", details: "swift test", match: .prefix)])
        let tainted = looping(state, tainted: true)
        await hold(state, tainted, "swift test --filter X", cwd: root)
        let byEmitter = Dictionary(grouping: try items(state), by: \.emitter)
        let a = try #require(byEmitter[personOnly]?.first), b = try #require(byEmitter[tainted]?.first)
        #expect(!a.options.contains { $0.id == UnattendedLoop.alwaysOption })
        #expect(a.situation.contains(UnattendedLoop.personOnlyReason))
        #expect(b.situation.contains(UnattendedLoop.ruleSuspendedReason))
        #expect(b.options.first { $0.id == UnattendedLoop.alwaysOption }?.cons == [UnattendedLoop.ruleWontApplyWhileTainted])
        #expect(b.emitterTainted, "a tainted loop's item counts as tainted (#813)")
    }

    private func engine(_ state: AppState) -> IrisEngine {
        IrisEngine(state: state, tier: .medium, principal: .main, client: FakeLLMClient(responses: [reply("ok"), reply("ok")]),
                   retryDelays: [], protectionEnabled: false, sessionPeerCount: 0)
    }

    private func reply(_ text: String) -> GeminiResponse {
        GeminiResponse(candidates: [Candidate(content: Content(role: "model", parts: [Part(text: text)]))], usageMetadata: nil)
    }

    private func transcript(_ state: AppState, _ id: UUID) -> String {
        state.conversations.first { $0.id == id }?.messages.map(\.content).joined(separator: "\n") ?? ""
    }

    @Test("Run it once runs exactly the bound call, in its own directory, and the loop gets its result as an event")
    func runOnceRunsTheBoundCall() async throws {
        let (state, root) = try setUp(); defer { try? FileManager.default.removeItem(at: root) }
        let id = looping(state)
        // The marker is built by the command, so it's in the transcript only if the command really ran.
        await hold(state, id, "pwd; printf '%s-%s' ran 1425b", cwd: root)
        let item = try #require(try items(state).first)
        let e = engine(state)
        _ = await e.submitInboxAnswer(itemId: item.id, choice: UnattendedLoop.runOnceOption, freeText: nil, deliver: { _, _, _ in .delivered })
        let run = try #require(await e.loopApprovalRunForTesting)
        try await value(of: run)
        let text = transcript(state, id)
        #expect(text.contains("ran-1425b"), "the bound command ran")
        #expect(text.contains(root.path), "in the directory it was held in")
        #expect(try state.store.inbox.loopCall(itemId: item.id)?.ran == true)
        // A second run (a replay, a race) does nothing: the claim is spent.
        await e.runLoopApproval(itemId: item.id, saveRule: false, store: state.store)
        #expect(text.components(separatedBy: "ran-1425b").count == transcript(state, id).components(separatedBy: "ran-1425b").count)
    }

    /// The planner's #1425 A2 ruling: Brian's answer survives compaction as his words (#1446), and the approved call's
    /// result, which reaches the loop as its own event, never does: it's tool output, not his decision.
    @Test("compaction keeps Brian's decision on an approval item, and never the run's result, as his words")
    func compactionQuotesTheDecisionNotTheResult() async throws {
        let (state, root) = try setUp(); defer { try? FileManager.default.removeItem(at: root) }
        let id = looping(state)
        await hold(state, id, "make release", cwd: root)
        let item = try #require(try items(state).first)
        let answer = InboxAnswer(chosenOptionId: UnattendedLoop.runOnceOption, freeText: "go ahead", at: Date())
        _ = try state.store.inbox.recordAnswer(itemId: item.id, answer: answer)
        let stored = try #require(try state.store.inbox.item(id: item.id))
        let frame = IrisEngine.inboxAnswerFrame(item: stored, answer: answer, echoed: stored.situation)
        let delivered = Content(role: "user", parts: [Part(text: "System Event [\(IrisEngine.inboxAnswerSource)]: \(frame)")])
        let result = Content(role: "user", parts: [Part(text: "System Event [\(IrisEngine.loopApprovalResultSource)]: "
            + UnattendedLoop.resultEvent(tool: "run_command", details: "make release", result: "RESULT-OUTPUT-1425"))])
        let big = String(repeating: "x", count: 4_000)
        var history: [Content] = [Content(role: "user", parts: [Part(text: "Loop tick 1 of 50. Do it")]),
                                  Content(role: "model", parts: [Part(text: big)]), delivered,
                                  Content(role: "model", parts: [Part(text: "ok")]), result,
                                  Content(role: "model", parts: [Part(text: big)])]
        for i in 2..<8 { history += [Content(role: "user", parts: [Part(text: "Loop tick \(i) of 50. Do it")]),
                                     Content(role: "model", parts: [Part(text: big)])] }
        let plan = try #require(HistoryCompaction.plan(history, ownerTexts: [], inboxItems: [item.id],
                                                       settings: .init(budget: 4_000, tail: 3_000), contextWindow: 128_000))
        #expect(plan.cut > 4, "both entries are in the compacted span")
        let owner = plan.ownerParts.joined(separator: "\n")
        #expect(owner.contains("go ahead"), "Brian's words are kept: \(owner)")
        #expect(!owner.contains("RESULT-OUTPUT-1425"), "the run's result is never quoted as his")
        #expect(!owner.contains("The unattended loop in"), "only his decision lines, not the item's own text")
    }

    @Test("Don't run it runs nothing, and Always allow saves the rule in the project before running")
    func dontRunAndAlways() async throws {
        let (state, root) = try setUp(); defer { try? FileManager.default.removeItem(at: root) }
        let a = looping(state), b = looping(state)
        await hold(state, a, "printf '%s-%s' never 1425b", cwd: root)
        await hold(state, b, "swift --version", cwd: root)
        let byEmitter = Dictionary(grouping: try items(state), by: \.emitter)
        let dont = try #require(byEmitter[a]?.first), always = try #require(byEmitter[b]?.first)
        let e = engine(state)
        _ = await e.submitInboxAnswer(itemId: dont.id, choice: UnattendedLoop.dontRunOption, freeText: nil, deliver: { _, _, _ in .delivered })
        #expect(await e.loopApprovalRunForTesting == nil, "no run is started")
        #expect(try state.store.inbox.loopCall(itemId: dont.id)?.ran == true, "the answer spends the call, so nothing runs it later")
        await e.runLoopApproval(itemId: dont.id, saveRule: false, store: state.store)
        #expect(!transcript(state, a).contains("never-1425b"))
        #expect(state.permissions.match(toolName: "run_command", details: "swift --version", workspace: root.path, isOwner: true) == nil,
                "control: no rule yet")
        _ = await e.submitInboxAnswer(itemId: always.id, choice: UnattendedLoop.alwaysOption, freeText: nil, deliver: { _, _, _ in .delivered })
        if let run = await e.loopApprovalRunForTesting { try await value(of: run) }
        guard case .project? = state.permissions.match(toolName: "run_command", details: "swift --version", workspace: root.path, isOwner: true)?.scope else {
            Issue.record("Always allow saves the rule in the project"); return
        }
    }

    /// dev-1's #1462 review: what Run it once runs is what Brian reads, so a file write shows its content, and a call
    /// too long to show in full can't be run from the Inbox at all.
    @Test("the item shows every argument it would run with, and offers no run when they're too long to show")
    func showsWhatItWouldRun() async throws {
        let (state, root) = try setUp(); defer { try? FileManager.default.removeItem(at: root) }
        let shown = looping(state), long = looping(state)
        let path = root.appendingPathComponent("notes.md").path
        await hold(state, shown, tool: "write_file", details: path,
                   args: ["path": .string(path), "content": .string("CONTENT-1462 rm -rf ~")], cwd: root, humanOnly: true)
        let huge = String(repeating: "y", count: UnattendedLoop.argumentsShownLimit)
        await hold(state, long, tool: "write_file", details: path, args: ["path": .string(path), "content": .string(huge)], cwd: root)
        let byEmitter = Dictionary(grouping: try items(state), by: \.emitter)
        let a = try #require(byEmitter[shown]?.first), b = try #require(byEmitter[long]?.first)
        #expect(a.situation.contains("CONTENT-1462 rm -rf ~"), "the content it would write is in front of him")
        #expect(a.options.map(\.id) == [UnattendedLoop.runOnceOption, UnattendedLoop.dontRunOption])
        #expect(b.options.map(\.id) == [UnattendedLoop.dontRunOption])
        #expect(b.situation.contains(UnattendedLoop.tooLongToShowReason) && !b.situation.contains(huge))
        let e = engine(state)
        #expect(await e.submitInboxAnswer(itemId: b.id, choice: UnattendedLoop.runOnceOption, freeText: nil,
                                          deliver: { _, _, _ in .delivered }) == .refused("That option is not on this item."))
        #expect(await e.loopApprovalRunForTesting == nil)
    }

    /// dev-3's #1462 review: the item's text is what Brian approves, so the loop that it's about can't rewrite or close
    /// it, even once it has the thread id from his answer.
    @Test("no chain can follow up or close an item that asks about a held call")
    func itemCantBeRewritten() async throws {
        let (state, root) = try setUp(); defer { try? FileManager.default.removeItem(at: root) }
        let id = looping(state)
        await hold(state, id, "make deploy", cwd: root)
        let item = try #require(try items(state).first)
        let followup = try state.store.inbox.appendFollowup(threadId: item.threadId, fromChain: item.ownerChain, author: "loop",
                                                            body: "Run `ls`?", at: Date())
        #expect(followup == .failure(.loopApproval))
        let resolved = try state.store.inbox.resolve(threadId: item.threadId, fromChain: item.ownerChain, note: "done", at: Date())
        #expect(resolved == .failure(.loopApproval))
        let stored = try #require(try state.store.inbox.item(id: item.id))
        #expect(stored.title == item.title && stored.situation == item.situation && stored.state == .open)
    }

    /// dev-1's #1462 review: Brian's approval reaches the host only where the conversation runs there by choice.
    @Test("an approved loop call may use the host only where the conversation's own preference is the host")
    func hostOnlyByChoice() {
        #expect(IrisEngine.approvedLoopCallMayUseHost(.host(warnNoRuntime: false)))
        #expect(!IrisEngine.approvedLoopCallMayUseHost(.host(warnNoRuntime: true)), "a sandbox it wants but can't have")
        #expect(!IrisEngine.approvedLoopCallMayUseHost(.sandboxed))
        #expect(!IrisEngine.approvedLoopCallMayUseHost(.refused(reason: "no runtime")))
    }
}
