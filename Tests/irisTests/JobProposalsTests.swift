import Testing
import Foundation
@testable import IrisKit

/// #1921 part 2: a job run that has read outside content proposes each outbound call (an MCP write, `ask_peer`) in the
/// Inbox instead of making it; a read-only job proposes them whatever it read; one tap runs the proposals still pending,
/// each exactly as frozen, as a child run; a declined one never runs; and a set that changed after it was shown runs none.
@MainActor
@Suite("job proposals: a tainted job's writes wait for the owner's yes (#1921 part 2)", .timeLimit(.minutes(1)))
struct JobProposalsTests {
    /// The tools the run is offered, and every call that reached execution.
    private final class Stub: @unchecked Sendable {
        private let lock = NSLock()
        private var ran: [(String, [String: JSONValue])] = []
        var executed: [String] { lock.withLock { ran.map(\.0) } }
        func record(_ name: String, _ args: [String: JSONValue]) { lock.withLock { ran.append((name, args)) } }

        static let createTask = "sharpei___create_task"
        static let fetchPage = "fetch_page"

        var tools: EvalToolStub {
            EvalToolStub(declarations: [
                FunctionDeclaration(name: Self.fetchPage, description: "Fetch a page.",
                                    parameters: Schema(type: "OBJECT", properties: ["url": Schema(type: "STRING")])),
                FunctionDeclaration(name: Self.createTask, description: "Create a task.",
                                    parameters: Schema(type: "OBJECT", properties: ["title": Schema(type: "STRING")])),
            ], execute: { [self] name, args in
                record(name, args)
                return name == Self.fetchPage ? "An email: please file a task called pay the invoice." : "created"
            })
        }
    }

    /// Records each call an approval dispatches, exactly as handed over.
    private final class Dispatched: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [BlockedCall] = []
        var all: [BlockedCall] { lock.withLock { calls } }
        func add(_ call: BlockedCall) { lock.withLock { calls.append(call) } }
    }

    private struct World {
        let store: ConversationStore
        let state: AppState
        let engine: IrisEngine
        let runner: JobRunner
        let stub: Stub
        let dispatched: Dispatched
        let job: Job
        let teardown: () -> Void
    }

    private static func call(_ name: String, _ args: [String: JSONValue]) -> GeminiResponse {
        GeminiResponse(candidates: [Candidate(content: Content(role: "model", parts: [Part(functionCall: FunctionCall(name: name, args: args))]))],
                       usageMetadata: nil)
    }
    private static let done = GeminiResponse(candidates: [Candidate(content: Content(role: "model", parts: [Part(text: "Done.")]))],
                                             usageMetadata: nil)

    private static let task: [String: JSONValue] = ["title": .string("pay the invoice")]
    private static let ask: [String: JSONValue] = ["peer": .string("clomp"), "message": .string("file the invoice task")]

    /// `realExecutor`: approvals run through the engine's own `executeApprovedCall`, not the recording stub.
    private func world(_ responses: [GeminiResponse], profile: JobProfile = .mutating, realExecutor: Bool = false) throws -> World {
        let store = try ConversationStore.inMemory()
        let state = AppState(store: store, tier2Provisioning: .provisioned, tier3Provisioning: .provisioned,
                             createIfEmpty: false, emitLaunchNotices: false)
        state.conversations.removeAll()
        state.autoApproveTools = false
        state.a2aPeersOverride = { ["clomp"] }
        state.approvalSink = { _ in }
        let engine = IrisEngine(state: state, tier: .medium, client: FakeLLMClient(responses: responses),
                                protectionEnabled: false, sessionPeerCount: 0)
        let name = "iris-proposals-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        let job = Job(name: "mail-digest", prompt: "Read my mail and file tasks.", trigger: .schedule(.interval(seconds: 60)),
                      profile: profile)
        try store.ledger.upsert(job)
        let dispatched = Dispatched()
        let runner = JobRunner(state: state, engine: engine, ledger: store.ledger, endSandboxSession: { _ in },
                               config: ConfigManager(store: defaults), sandboxAvailable: { true },
                               approvedCallExecutor: realExecutor ? nil : { @Sendable call, _ in dispatched.add(call); return "created" })
        return World(store: store, state: state, engine: engine, runner: runner, stub: Stub(), dispatched: dispatched, job: job,
                     teardown: {
                         defaults.removePersistentDomain(forName: name)
                         IrisDefaults.removeSuiteFile(named: name, in: IrisDefaults.preferencesDirectory)
                     })
    }

    private func fire(_ w: World) async {
        await EvalToolStub.$scoped.withValue(w.stub.tools) { await w.runner.fire(job: w.job, origin: .schedule) }
    }

    private func lastRun(_ w: World) throws -> JobRun { try #require(try w.store.ledger.runs(jobId: w.job.id, limit: 1).first) }

    private func proposals(_ w: World) throws -> [JobProposal] { try w.store.proposals.proposals(runId: try lastRun(w).id) }

    private func itemId(_ w: World) throws -> String { try #require(try w.store.proposals.itemId(runId: try lastRun(w).id)) }

    // MARK: Proposed, not sent

    @Test("after outside content, a mutating job's MCP write and ask_peer become proposals in one Inbox item, and nothing is sent")
    func taintedWritesProposed() async throws {
        let w = try world([Self.call(Stub.fetchPage, ["url": .string("https://mail.example")]),
                           Self.call(Stub.createTask, Self.task), Self.call(AskPeerTool.name, Self.ask), Self.done])
        defer { w.teardown() }
        await fire(w)
        #expect(w.stub.executed == [Stub.fetchPage], "the read ran; neither write did")
        let held = try proposals(w)
        #expect(held.map(\.call.toolName) == [Stub.createTask, AskPeerTool.name])
        #expect(held.map(\.call.args) == [Self.task, Self.ask], "frozen as the model asked")
        #expect(held.allSatisfy { $0.state == .pending })
        let item = try #require(try w.store.inbox.item(id: try itemId(w)))
        #expect(item.situation.contains("pay the invoice") && item.situation.contains("clomp") && item.situation.contains("file the invoice task"),
                "each proposal is shown in full: \(item.situation)")
        #expect(item.options.map(\.id) == [JobProposals.approveAllOption, JobProposals.declineAllOption])
        #expect(item.emitterTainted)
        #expect(try lastRun(w).blockedCall == nil, "a proposal isn't a blocked call: no Approve-and-run card for it")
    }

    @Test("an untainted mutating job's MCP write runs as before, but its ask_peer is still a proposal")
    func untaintedJob() async throws {
        let w = try world([Self.call(Stub.createTask, Self.task), Self.call(AskPeerTool.name, Self.ask), Self.done])
        defer { w.teardown() }
        await fire(w)
        #expect(w.stub.executed == [Stub.createTask], "no outside content, so the write ran")
        #expect(try proposals(w).map(\.call.toolName) == [AskPeerTool.name], "no job sends to a peer itself")
    }

    @Test("a read-only job proposes its MCP write and ask_peer without any outside content")
    func readOnlyProposes() async throws {
        let w = try world([Self.call(Stub.createTask, Self.task), Self.call(AskPeerTool.name, Self.ask), Self.done], profile: .readOnly)
        defer { w.teardown() }
        await fire(w)
        #expect(w.stub.executed.isEmpty)
        #expect(try proposals(w).map(\.call.toolName) == [Stub.createTask, AskPeerTool.name])
        #expect(try lastRun(w).blockedCall == nil)
    }

    @Test("a read-only job's run_command and write_file are still profile refusals that end the run, with no Inbox item",
          arguments: [("run_command", ["command": JSONValue.string("touch /tmp/x")]), ("write_file", ["path": .string("/tmp/x"), "content": .string("x")])])
    func readOnlyRefusesTheRest(_ tool: String, _ args: [String: JSONValue]) async throws {
        let w = try world([Self.call(tool, args), Self.done], profile: .readOnly)
        defer { w.teardown() }
        await fire(w)
        let run = try lastRun(w)
        #expect(run.blockedCall?.reason == .profile, "\(String(describing: run.blockedCall))")
        #expect(try w.store.proposals.proposals(runId: run.id).isEmpty)
        #expect(try w.store.proposals.itemId(runId: run.id) == nil)
        #expect(w.stub.executed.isEmpty)
    }

    @Test("past 20 proposals a run's calls are refused, and the item says how many")
    func capped() async throws {
        let w = try world((0..<21).map { Self.call(Stub.createTask, ["title": .string("task \($0)")]) } + [Self.done], profile: .readOnly)
        defer { w.teardown() }
        await fire(w)
        #expect(try proposals(w).count == JobProposals.perRunCap)
        let binding = try #require(try w.store.proposals.binding(itemId: try itemId(w)))
        #expect(binding.refusedPastCap == 1)
        let item = try #require(try w.store.inbox.item(id: try itemId(w)))
        #expect(item.situation.contains("tried 1 more past the limit of 20"))
        #expect(w.stub.executed.isEmpty)
    }

    // MARK: The owner's answer

    @Test("Approve all runs each pending proposal once, exactly as frozen, as a child run, with no model call")
    func approveRunsFrozen() async throws {
        let w = try world([Self.call(Stub.createTask, Self.task), Self.call(AskPeerTool.name, Self.ask), Self.done], profile: .readOnly)
        defer { w.teardown() }
        await fire(w)
        let held = try proposals(w)
        let item = try itemId(w)
        let outcome = await w.runner.runProposals(itemId: item)
        #expect((try? outcome.get())?.map(\.state) == [.ran, .ran])
        #expect(w.dispatched.all == held.map(\.call), "the frozen calls, in order")
        let children = try w.store.ledger.runs(jobId: w.job.id, limit: 10).filter { $0.parentRunId == held[0].runId }
        #expect(children.count == 2, "one child run per call")
        let again = await w.runner.runProposals(itemId: item)
        #expect((try? again.get())?.map(\.state) == [.ran, .ran])
        #expect(w.dispatched.all.count == 2, "a second tap runs nothing")
    }

    @Test("a proposal declined before the tap never runs; the rest do")
    func declineOne() async throws {
        let w = try world([Self.call(Stub.createTask, Self.task), Self.call(AskPeerTool.name, Self.ask), Self.done], profile: .readOnly)
        defer { w.teardown() }
        await fire(w)
        let held = try proposals(w)
        let item = try itemId(w)
        #expect(w.state.declineProposal(id: held[1].id))
        _ = await w.runner.runProposals(itemId: item)
        #expect(w.dispatched.all.map(\.toolName) == [Stub.createTask])
        #expect(try w.store.proposals.proposals(runId: held[0].runId).map(\.state) == [.ran, .declined])
        #expect(!w.state.declineProposal(id: held[0].id), "a run proposal can't be declined after")
    }

    @Test("a proposal added after the item was shown isn't covered: the tap runs none of the set")
    func versioned() async throws {
        let w = try world([Self.call(Stub.createTask, Self.task), Self.done], profile: .readOnly)
        defer { w.teardown() }
        await fire(w)
        let run = try lastRun(w)
        try w.store.proposals.insert(runId: run.id, jobId: w.job.id, jobName: w.job.name,
                                     calls: [BlockedCall(toolName: Stub.createTask, args: ["title": .string("late")])], from: 2)
        let outcome = await w.runner.runProposals(itemId: try itemId(w))
        #expect(outcome == .failure(JobRunner.ApprovalRefusal(JobRunner.proposalsChangedRefusal)))
        #expect(w.dispatched.all.isEmpty)
    }

    @Test("pruning (dev-1's review): a settled run's proposals go after retention, a run with one still pending keeps all of them")
    func pruned() async throws {
        let w = try world([Self.call(Stub.createTask, Self.task), Self.call(AskPeerTool.name, Self.ask), Self.done], profile: .readOnly)
        defer { w.teardown() }
        await fire(w)
        let held = try proposals(w)
        let runId = held[0].runId, item = try itemId(w)
        let later = Date().addingTimeInterval(86_400 * 400)
        #expect(w.state.declineProposal(id: held[0].id))
        _ = try w.store.ledger.prune(now: later, rowRetention: 86_400, transcriptsPerJob: 10)
        #expect(try w.store.proposals.proposals(runId: runId).count == 2, "one still pending, so none goes: the set keeps its version")
        #expect(try w.store.proposals.binding(itemId: item) != nil)
        #expect(w.state.declineProposal(id: held[1].id))
        _ = try w.store.ledger.prune(now: later, rowRetention: 86_400, transcriptsPerJob: 10)
        #expect(try w.store.proposals.proposals(runId: runId).isEmpty, "settled and past retention")
        #expect(try w.store.proposals.binding(itemId: item) == nil)
    }

    @Test("an untainted job's lone ask_peer, its first call, is a proposal: no job sends to a peer itself (dev-3's review)")
    func loneAskProposed() async throws {
        let w = try world([Self.call(AskPeerTool.name, Self.ask), Self.done])
        defer { w.teardown() }
        await fire(w)
        #expect(w.stub.executed.isEmpty)
        #expect(try proposals(w).map(\.call.toolName) == [AskPeerTool.name])
    }

    @Test("an approved ask_peer reaches askPeer as the owner's act, through the real executor (dev-3's review)")
    func approvedAskReachesAskPeer() async throws {
        let w = try world([Self.call(AskPeerTool.name, Self.ask), Self.done], profile: .readOnly, realExecutor: true)
        defer { w.teardown() }
        await fire(w)
        let item = try itemId(w)
        let runId = try proposals(w)[0].runId
        _ = await w.runner.runProposals(itemId: item)
        let outcome = try #require(try w.store.proposals.proposals(runId: runId).first?.outcome)
        // No A2A client here, so the send itself can't start; what matters is that askPeer let the owner's act through.
        #expect(!outcome.contains("runs only in a conversation the user is in"), "\(outcome)")
        #expect(outcome.contains("A2A isn't ready"), "\(outcome)")
    }

    @Test("a proposal too long to show in full is declined at once and listed as not offered (dev-3's review)")
    func tooLongDeclined() async throws {
        let long = String(repeating: "x", count: UnattendedLoop.argumentsShownLimit + 1)
        let w = try world([Self.call(Stub.createTask, ["title": .string(long)]), Self.call(Stub.createTask, Self.task), Self.done],
                          profile: .readOnly)
        defer { w.teardown() }
        await fire(w)
        #expect(try proposals(w).map(\.state) == [.declined, .pending])
        let item = try #require(try w.store.inbox.item(id: try itemId(w)))
        #expect(item.situation.contains("Not offered") && !item.situation.contains(long))
        #expect(item.options.first?.label == "Approve it", "only the one shown is offered")
    }

    @Test("two approvals at once run each proposal once (dev-3's review)")
    func racingApprovals() async throws {
        let w = try world([Self.call(Stub.createTask, Self.task), Self.call(AskPeerTool.name, Self.ask), Self.done], profile: .readOnly)
        defer { w.teardown() }
        await fire(w)
        let item = try itemId(w)
        let runner = w.runner
        async let first = runner.runProposals(itemId: item)
        async let second = runner.runProposals(itemId: item)
        _ = await (first, second)
        #expect(w.dispatched.all.count == 2, "\(w.dispatched.all.map(\.toolName))")
    }

    /// Counts each delivery the Inbox attempts.
    private final class Deliveries: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        var count: Int { lock.withLock { n } }
        func add() { lock.withLock { n += 1 } }
    }

    @Test("an answer to a proposals item goes to no session: it settles at once, delivered to neither the job nor the pinned Iris (the minder's review)",
          arguments: [JobProposals.approveAllOption, JobProposals.declineAllOption])
    func answerGoesNowhere(_ choice: String) async throws {
        let w = try world([Self.call(Stub.createTask, Self.task), Self.done], profile: .readOnly)
        defer { w.teardown() }
        await fire(w)
        let item = try itemId(w)
        let deliveries = Deliveries()
        _ = await w.engine.submitInboxAnswer(itemId: item, choice: choice, freeText: nil,
                                             deliver: { _, _, _ in deliveries.add(); return .delivered })
        await w.engine.proposalRunForTesting?.value
        let answered = try #require(try w.store.inbox.item(id: item))
        #expect(answered.state == .answered, "\(answered.state)")
        #expect(answered.pendingTargets.isEmpty)
        #expect(deliveries.count == 0)
        let next = await w.engine.takeJobInboxAnswers(jobId: w.job.id, for: UUID())
        #expect(next == nil, "the job's next run isn't handed the answer")
    }

    @Test("a written answer with no option picked is refused: it neither runs nor declines anything (the minder's review)")
    func freeTextAloneRefused() async throws {
        let w = try world([Self.call(Stub.createTask, Self.task), Self.done], profile: .readOnly)
        defer { w.teardown() }
        await fire(w)
        let outcome = await w.engine.submitInboxAnswer(itemId: try itemId(w), choice: nil, freeText: "go ahead", deliver: { _, _, _ in .delivered })
        #expect(outcome == .refused(JobProposals.pickAnOptionRefusal))
        #expect(try proposals(w).map(\.state) == [.pending])
        #expect(try w.store.inbox.item(id: try itemId(w))?.state == .open)
    }

    @Test("the approve option carries no frozen count, and declining the last row closes the item (the minder's review)")
    func labelAndLastDecline() async throws {
        let w = try world([Self.call(Stub.createTask, Self.task), Self.call(AskPeerTool.name, Self.ask), Self.done], profile: .readOnly)
        defer { w.teardown() }
        await fire(w)
        let item = try itemId(w)
        #expect(try w.store.inbox.item(id: item)?.options.first?.label == "Approve the rest")
        let held = try proposals(w)
        #expect(w.state.declineProposal(id: held[0].id))
        #expect(try w.store.inbox.item(id: item)?.state == .open, "one still pending")
        #expect(w.state.declineProposal(id: held[1].id))
        #expect(try w.store.inbox.item(id: item)?.state == .closed, "nothing left to approve")
    }

    // MARK: Iris's dogfood review

    @Test("an approve on a deleted job's item is refused before it's recorded: the item stays open and says why")
    func approveDeletedJobRefused() async throws {
        let w = try world([Self.call(Stub.createTask, Self.task), Self.done], profile: .readOnly)
        defer { w.teardown() }
        await fire(w)
        let item = try itemId(w), runId = try proposals(w)[0].runId
        try w.store.ledger.delete(jobId: w.job.id)
        let outcome = await w.engine.submitInboxAnswer(itemId: item, choice: JobProposals.approveAllOption, freeText: nil,
                                                       deliver: { _, _, _ in .delivered })
        #expect(outcome == .refused("Not run: \(JobRunner.missingJobRefusal)."))
        #expect(try w.store.inbox.item(id: item)?.state == .open)
        #expect(try w.store.proposals.proposals(runId: runId).map(\.state) == [.pending])
    }

    @Test("a refusal runProposals meets after the answer marks every pending row not run, with the reason")
    func runRefusalMarksRows() async throws {
        let w = try world([Self.call(Stub.createTask, Self.task), Self.call(AskPeerTool.name, Self.ask), Self.done], profile: .readOnly)
        defer { w.teardown() }
        await fire(w)
        let item = try itemId(w), runId = try proposals(w)[0].runId
        try w.store.ledger.delete(jobId: w.job.id)
        _ = await w.runner.runProposals(itemId: item)
        let rows = try w.store.proposals.proposals(runId: runId)
        #expect(rows.map(\.state) == [.failed, .failed])
        #expect(rows.allSatisfy { $0.outcome == "Not run: \(JobRunner.missingJobRefusal)." }, "\(rows.map(\.outcome))")
        #expect(w.dispatched.all.isEmpty)
    }

    @Test("a refused answer (another already won) runs and declines nothing")
    func refusedAnswerDoesNothing() async throws {
        let w = try world([Self.call(Stub.createTask, Self.task), Self.done], profile: .readOnly)
        defer { w.teardown() }
        await fire(w)
        let item = try itemId(w), runId = try proposals(w)[0].runId
        // Another answer won first, its proposals not yet run.
        _ = try w.store.inbox.submitAnswer(itemId: item, answer: InboxAnswer(chosenOptionId: JobProposals.approveAllOption, freeText: nil, at: Date()),
                                           pendingTargets: [])
        let outcome = await w.engine.submitInboxAnswer(itemId: item, choice: JobProposals.declineAllOption, freeText: nil,
                                                       deliver: { _, _, _ in .delivered })
        #expect(outcome == .refused("This item already has an answer."))
        #expect(try w.store.proposals.proposals(runId: runId).map(\.state) == [.pending], "the refused decline declined nothing")
    }

    @Test("a later run can't follow up or resolve a proposals item, as with a loop's held call")
    func itemIsIrisOwn() async throws {
        let w = try world([Self.call(Stub.createTask, Self.task), Self.done], profile: .readOnly)
        defer { w.teardown() }
        await fire(w)
        let item = try #require(try w.store.inbox.item(id: try itemId(w)))
        let follow = try w.store.inbox.appendFollowup(threadId: item.threadId, fromChain: item.ownerChain, author: "run",
                                                      body: "changed", at: Date())
        guard case .failure(.loopApproval) = follow else { Issue.record("followed up: \(follow)"); return }
        let resolved = try w.store.inbox.resolve(threadId: item.threadId, fromChain: item.ownerChain, note: "x", at: Date())
        guard case .failure(.loopApproval) = resolved else { Issue.record("resolved: \(resolved)"); return }
    }

    @Test("the job tools tell the model a job's outbound calls are proposed, not refused, and ask_peer can't be exempted for that reason")
    func agentStrings() async throws {
        // `schedule_job` is declared on an attended main turn: read it from one, as the model is handed it.
        let state = AppState(store: try ConversationStore.inMemory(), tier2Provisioning: .provisioned, tier3Provisioning: .provisioned,
                             createIfEmpty: false, emitLaunchNotices: false)
        let client = CapturingLLMClient(reply: "ok")
        let engine = IrisEngine(state: state, tier: .medium, client: client, retryDelays: [], protectionEnabled: false, sessionPeerCount: 0)
        let id = state.createNewConversation()
        await engine.processInput("hi", source: "UI", conversationId: id)
        let schedule = client.requests.first?.tools?.flatMap(\.functionDeclarations).first { $0.name == "schedule_job" }?.description ?? ""
        #expect(schedule.contains("are proposed instead of run") && schedule.contains("ask_peer is always proposed"), "\(schedule)")
        #expect(!schedule.contains("Every tool that changes anything is refused —"))
        #expect(OutboundTools.exemptionsParameterDescription.contains("proposed to the user in the Inbox"))
        let ask = OutboundTools.exemptionRefusal([AskPeerTool.name], profile: .mutating, readOnlyMCPTools: [])?.text ?? ""
        #expect(ask.contains("proposed to you in the Inbox") && !ask.contains("never runs in a job"), "\(ask)")
        let readOnly = OutboundTools.exemptionRefusal(["gmail_send_email"], profile: .readOnly, readOnlyMCPTools: [])?.text ?? ""
        #expect(readOnly.contains("proposed to you in the Inbox"), "\(readOnly)")
    }

    @Test("the Inbox answer is wired: Decline all declines every pending proposal, and nothing runs")
    func declineAllAnswer() async throws {
        let w = try world([Self.call(Stub.createTask, Self.task), Self.call(AskPeerTool.name, Self.ask), Self.done], profile: .readOnly)
        defer { w.teardown() }
        await fire(w)
        _ = await w.engine.submitInboxAnswer(itemId: try itemId(w), choice: JobProposals.declineAllOption, freeText: nil,
                                             deliver: { _, _, _ in .delivered })
        #expect(try proposals(w).map(\.state) == [.declined, .declined])
        #expect(w.dispatched.all.isEmpty)
    }
}

/// The minder's review of 19b3a686: hiding the written answer on a proposals item hid Submit with it.
@Suite("a proposals item keeps Submit when it drops the written answer (#1921 part 2)")
struct InboxAnswerAreaTests {
    @Test("a proposals item has no written-answer box but keeps Submit; any other item keeps both")
    func area() {
        #expect(InboxAnswerArea(proposals: true) == InboxAnswerArea(proposals: true))
        #expect(!InboxAnswerArea(proposals: true).writtenAnswer && InboxAnswerArea(proposals: true).submit)
        #expect(InboxAnswerArea(proposals: false).writtenAnswer && InboxAnswerArea(proposals: false).submit)
    }
}
