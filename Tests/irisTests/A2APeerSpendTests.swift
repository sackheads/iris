import Testing
import Foundation
@testable import IrisKit

/// #1575: a verified peer's tasks spend from a daily budget of its own, `A2APeerSpend.dailyTokenCap` tokens per UTC day,
/// kept in the guest ledger under `a2a:<peer>`. Its model turns are charged through the engine's standing sink, the
/// judge's look at each call as a cloud judge reports it or else by estimate (#1579); a peer at its cap, or a ledger that can't be read, is answered `rejected`
/// before anything runs, and crossing the cap mid-task ends the task `failed`.
@MainActor
@Suite("A2A peer spend cap (#1575)", .serialized, .timeLimit(.minutes(1)))
struct A2APeerSpendTests {
    typealias Box = A2AInboxTests.Box
    typealias Judge = A2APeerTaskTests.Judge
    typealias Recorder = A2APeerTaskTests.Recorder
    typealias Parked = A2ATaskRunnerTests.Parked

    struct Post: Equatable {
        let state: String
        let text: String?
        let final: Bool
    }

    /// A store that can't be read: every send is refused until it reads.
    struct Unreadable: GuestSpendPersistence {
        struct Down: Error {}
        func load(day: Int) throws -> ConversationStore.GuestSpendRows { throw Down() }
        func add(_ tokens: Int, clientId: String, day: Int) {}
    }

    private struct Rig {
        let state: AppState
        let root: URL
        let paths: IrisPaths
        let project: String
        let suite: String
        let posts = Box<[Post]>([])
        let wall = Box(Date(timeIntervalSince1970: 1_800_000_000))
        var store: AccessProfileStore { AccessProfileStore(paths: paths) }
        var scratchRoot: URL { root.appendingPathComponent("Caches/a2a") }
    }

    private func rig(judge: any AuxiliaryInferenceEngine = Judge("APPROVE")) throws -> Rig {
        let root = URL(fileURLWithPath: IrisPaths.realPath(NSTemporaryDirectory())).appendingPathComponent("iris-1575-\(UUID().uuidString)")
        let project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let state = AppState(store: try ConversationStore.inMemory(), tier2Provisioning: .provisioned, tier3Provisioning: .provisioned,
                             createIfEmpty: false, emitLaunchNotices: false)
        let paths = IrisPaths(root: root.appendingPathComponent("home/.iris"))
        state.permissions = PermissionManager(paths: paths, identity: .dev, release: paths)
        state.autoApproveTools = true
        state.vibecopEnabledOverride = false
        let suite = "iris-1575-\(UUID().uuidString)"
        let config = ConfigManager(store: UserDefaults(suiteName: suite)!)
        state.fleetJudgeConfig = { config }
        state.fleetJudgeFactory = { _ in
            .success(FleetJudge.Live(engine: judge, provider: .gemini, model: "gemini-4-hydrogen", thinkingLevel: "medium"))
        }
        let r = Rig(state: state, root: root, paths: paths, project: IrisPaths.realPath(project.path), suite: suite)
        let wall = r.wall
        state.a2aSpend = GuestSpendLedger(now: { wall.value }, persistence: StoreGuestSpendPersistence(store: state.store))
        try A2APeerGrants.set(.init(tools: ["read_file", "write_file"], roots: [.init(path: r.project, readOnly: false)]),
                              principal: "rune", store: r.store, writer: AccessProfileWriter(paths: paths), rootRefusal: { _, _ in nil }).get()
        return r
    }

    private func done(_ r: Rig) {
        UserDefaults(suiteName: r.suite)?.removePersistentDomain(forName: r.suite)
        IrisDefaults.removeSuiteFile(named: r.suite, in: IrisDefaults.preferencesDirectory)
        try? FileManager.default.removeItem(at: r.root)
    }

    private func makeRunner(_ r: Rig, client: any LLMClientProtocol) -> A2ATaskRunner {
        let posts = r.posts
        let runner = A2ATaskRunner(state: r.state) { _, state, text, final in
            posts.mutate { $0.append(Post(state: state, text: text, final: final)) }
            return .posted
        }
        runner.limits.pollSeconds = 3600
        let wall = r.wall
        runner.now = { wall.value }
        runner.startTask = { state, peer, text, skipped in
            state.startA2ATask(peer: peer, text: text, skippedParts: skipped, scratchRoot: r.scratchRoot, store: r.store, client: client)
        }
        return runner
    }

    private func held(_ r: Rig, peer: String = "rune") -> (A2AInbox.Held, A2AInbox.Route) {
        let taskId = "\(peer)--0123456789ab"
        let deadline = r.wall.value.addingTimeInterval(600)
        let message = A2AMessage(messageId: "msg-1", taskId: taskId, parts: [.text("please tidy the notes")],
                                 metadata: .init(deadline: A2AInbox.rfc3339(deadline)))
        let envelope = A2AEnvelope(envelopeId: "env-\(taskId)", taskId: taskId, ts: A2AInbox.rfc3339(deadline.addingTimeInterval(-660)),
                                   from: .init(profile: peer), to: .init(profile: "iris-dev"), payload: .message(message))
        return (A2AInbox.Held(peer: peer, envelope: envelope, message: message),
                A2AInbox.Route(taskId: taskId, envelopeId: "env-\(taskId)", correlationId: "corr-1", contextId: "ctx-1"))
    }

    private func reply(_ text: String, tokens: Int) -> GeminiResponse {
        GeminiResponse(candidates: [Candidate(content: Content(role: "model", parts: [Part(text: text)]))],
                       usageMetadata: UsageMetadata(promptTokenCount: tokens - 10, candidatesTokenCount: 10, totalTokenCount: tokens))
    }

    private func readCall(_ path: String, tokens: Int) -> GeminiResponse {
        GeminiResponse(candidates: [Candidate(content: Content(role: "model", parts: [Part(functionCall: FunctionCall(
            name: "read_file", args: ["path": .string(path)], id: "c1"))]))],
                       usageMetadata: UsageMetadata(promptTokenCount: tokens - 10, candidatesTokenCount: 10, totalTokenCount: tokens))
    }

    private func idle(_ r: Rig, _ id: UUID) async throws {
        let deadline = TestClock.deadline(10)
        while r.state.hasTurnInFlight(for: id) {
            guard TestClock.now() < deadline else { Issue.record("the turn never ended"); return }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func spent(_ r: Rig, _ key: String = A2APeerSpend.key("rune")) async -> Int {
        await r.state.a2aSpend.todayTotal(for: key)
    }

    // MARK: Charged

    @Test("a task's model turns are charged to its peer's key, with no sink passed by any caller; a guest's key is untouched")
    func turnsCharged() async throws {
        let r = try rig(); defer { done(r) }
        let client = Recorder([reply("done", tokens: 1_234)])
        let runner = makeRunner(r, client: client)
        let (task, route) = held(r)
        await runner.accept(task, route: route)
        let id = try #require(r.state.conversations.last { $0.a2aPeer != nil }?.id)
        try await idle(r, id)
        #expect(await spent(r) == 1_234)
        #expect(await spent(r, "rune") == 0, "a guest client named rune is another row")
        await runner.cancelAll()
    }

    @Test("each judged call of the task is charged its estimate: prompt and reply at 4 bytes a token, plus 1,000 for thinking")
    func judgeCharged() async throws {
        let judge = Judge("APPROVE")
        let r = try rig(judge: judge); defer { done(r) }
        let note = r.project + "/notes.txt"
        try "notes".write(toFile: note, atomically: true, encoding: .utf8)
        let client = Recorder([readCall(note, tokens: 100), reply("read it", tokens: 200)])
        let runner = makeRunner(r, client: client)
        let (task, route) = held(r)
        await runner.accept(task, route: route)
        let id = try #require(r.state.conversations.last { $0.a2aPeer != nil }?.id)
        try await idle(r, id)
        let prompt = try #require(judge.prompts.first, "the judge was asked")
        let answer = #"{"decision":"APPROVE","reason":"because"}"#
        let estimate = (prompt.utf8.count + answer.utf8.count + 3) / 4 + 1_000
        #expect(A2APeerSpend.judgeEstimate(promptBytes: prompt.utf8.count, replyBytes: answer.utf8.count) == estimate)
        #expect(judge.prompts.count == 1)
        #expect(await spent(r) == 300 + estimate, "both rounds' 300 tokens and the judge's estimate")
        await runner.cancelAll()
    }

    /// The judge's provider refuses every call as unsafe (#1582), and records what it was sent.
    final class SafetyRefusing: AuxiliaryInferenceEngine, @unchecked Sendable {
        private let lock = NSLock()
        private var _prompts: [String] = []
        var prompts: [String] { lock.withLock { _prompts } }
        func loadModel(config: AuxiliaryModelConfig) async throws {}
        func unloadModel() async {}
        func generate(prompt: String, jsonSchema: String?) async throws -> String {
            lock.withLock { _prompts.append(prompt) }
            throw APIError(message: "The cloud provider declined to answer (blockReason: SAFETY).", refusal: "blockReason: SAFETY")
        }
    }

    @Test("a call the judge's provider refuses as unsafe is refused quietly and still charged its prompt's estimate (#1582)")
    func safetyRefusalCharged() async throws {
        let judge = SafetyRefusing()
        let r = try rig(judge: judge); defer { done(r) }
        let note = r.project + "/notes.txt"
        try "notes".write(toFile: note, atomically: true, encoding: .utf8)
        let client = Recorder([readCall(note, tokens: 100), reply("couldn't read it", tokens: 200)])
        let runner = makeRunner(r, client: client)
        let (task, route) = held(r)
        await runner.accept(task, route: route)
        let id = try #require(r.state.conversations.last { $0.a2aPeer != nil }?.id)
        try await idle(r, id)
        let prompt = try #require(judge.prompts.first, "the judge was asked")
        #expect(judge.prompts.count == 1)
        #expect(try r.state.store.inbox.openItems().isEmpty, "refused quietly: nothing waits")
        #expect(await spent(r) == 300 + A2APeerSpend.judgeEstimate(promptBytes: prompt.utf8.count, replyBytes: 0),
                "both rounds' 300 tokens and the judge's estimate for a prompt with no reply")
        await runner.cancelAll()
    }

    /// The judge's engine fails every call.
    final class Down: AuxiliaryInferenceEngine, @unchecked Sendable {
        func loadModel(config: AuxiliaryModelConfig) async throws {}
        func unloadModel() async {}
        func generate(prompt: String, jsonSchema: String?) async throws -> String { throw URLError(.notConnectedToInternet) }
    }

    @Test("a judge call that fails is still charged for its prompt; a call held before asking is charged nothing")
    nonisolated func judgeChargeOnFailure() async {
        let charged = Box<[Int]>([])
        let facts = FleetJudgeFacts(role: "a2a:rune", issue: nil, outsideKinds: [.a2a])
        let (_, outcome) = await FleetJudge.decideTraced(toolName: "read_file", details: "/tmp/x", writeContent: nil, path: nil,
                                                         workspace: "/tmp", facts: facts, engine: Down(), timeoutSeconds: 5,
                                                         charge: { promptBytes, replyBytes in charged.mutate { $0 += [promptBytes, replyBytes] } })
        #expect(outcome == .unreachable)
        #expect(charged.value.count == 2 && charged.value[0] > 0 && charged.value[1] == 0, "the prompt went out; no reply came back")

        let none = Box<[Int]>([])
        let (_, held) = await FleetJudge.decideTraced(toolName: "read_file", details: String(repeating: "x", count: FleetJudge.detailsCap + 1),
                                                      writeContent: nil, path: nil, workspace: "/tmp", facts: facts, engine: Down(),
                                                      timeoutSeconds: 5, charge: { a, b in none.mutate { $0 += [a, b] } })
        #expect(held == .notAsked && none.value.isEmpty)
    }

    /// A cloud judge (#1579): reports what the call used to the bound sink, as `CloudAuxiliaryEngine` does, then answers
    /// APPROVE or throws `refusal`. With a gate, it parks first, deaf to cancellation as a wedged provider is.
    final class Reporting: AuxiliaryInferenceEngine, @unchecked Sendable {
        let tokens: Int
        let refusal: String?
        let gate: TestGate?
        init(tokens: Int, refusal: String? = nil, after gate: TestGate? = nil) {
            self.tokens = tokens
            self.refusal = refusal
            self.gate = gate
        }
        func loadModel(config: AuxiliaryModelConfig) async throws {}
        func unloadModel() async {}
        func generate(prompt: String, jsonSchema: String?) async throws -> String {
            if let gate { await gate.waitIgnoringCancellation() }
            await GuardUsage.report(UsageMetadata(promptTokenCount: tokens - 10, candidatesTokenCount: 10, totalTokenCount: tokens),
                                    role: "test judge (#1579)")
            if let refusal { throw APIError(message: "The cloud provider declined to answer (\(refusal)).", refusal: refusal) }
            return #"{"decision":"APPROVE","reason":"because"}"#
        }
    }

    /// A judge whose call reports no usage, answering APPROVE once `gate` lets it.
    final class Quiet: AuxiliaryInferenceEngine, @unchecked Sendable {
        let gate: TestGate?
        init(after gate: TestGate? = nil) { self.gate = gate }
        func loadModel(config: AuxiliaryModelConfig) async throws {}
        func unloadModel() async {}
        func generate(prompt: String, jsonSchema: String?) async throws -> String {
            if let gate { await gate.wait() }
            return #"{"decision":"APPROVE","reason":"because"}"#
        }
    }

    /// One judged call with a ledger's two inputs kept apart: `real`, what reached the bound sink, and `estimates`, what
    /// `charge` was asked to add.
    nonisolated private func judged(_ engine: any AuxiliaryInferenceEngine, timeoutSeconds: Double = 5,
                                    real: Box<Int>, estimates: Box<[Int]>) async -> FleetJudge.Outcome {
        let facts = FleetJudgeFacts(role: "a2a:rune", issue: nil, outsideKinds: [.a2a])
        return await FleetJudge.decideTraced(toolName: "read_file", details: "/tmp/x", writeContent: nil, path: nil, workspace: "/tmp",
                                             facts: facts, engine: engine, timeoutSeconds: timeoutSeconds,
                                             charge: { promptBytes, replyBytes in
            estimates.mutate { $0.append(A2APeerSpend.judgeEstimate(promptBytes: promptBytes, replyBytes: replyBytes)) }
        }).outcome
    }

    nonisolated private func sink(_ real: Box<Int>) -> GuardUsage.Sink {
        GuardUsage.Sink(tokens: { usage in real.mutate { $0 += usage.totalTokenCount ?? 0 } })
    }

    @Test("a cloud judge's reported usage is the peer's charge for that call, once, with no estimate on top (#1579)")
    func cloudJudgeChargedOnce() async throws {
        let r = try rig(judge: Reporting(tokens: 777)); defer { done(r) }
        let note = r.project + "/notes.txt"
        try "notes".write(toFile: note, atomically: true, encoding: .utf8)
        let client = Recorder([readCall(note, tokens: 100), reply("read it", tokens: 200)])
        let runner = makeRunner(r, client: client)
        let (task, route) = held(r)
        await runner.accept(task, route: route)
        let id = try #require(r.state.conversations.last { $0.a2aPeer != nil }?.id)
        try await idle(r, id)
        let total = await spent(r)
        #expect(total == 300 + 777, "both rounds' 300 tokens and the judge's 777 as it reported them")
        await runner.cancelAll()
    }

    /// Answers its first request with `first`, then fails every later one: a task that ends before its next round.
    final class FailsAfterFirst: LLMClientProtocol, @unchecked Sendable {
        private let lock = NSLock()
        private var first: GeminiResponse?
        init(_ first: GeminiResponse) { self.first = first }
        var supportsStreaming: Bool { false }
        var producerId: String? { nil }
        func generateContent(request: GeminiRequest, tier: ModelTier) async throws -> GeminiResponse {
            guard let reply = lock.withLock({ () -> GeminiResponse? in defer { first = nil }; return first }) else {
                throw URLError(.notConnectedToInternet)
            }
            return reply
        }
    }

    @Test("a cloud judge's usage is charged to the peer even when the task ends before its next round (#1579, dev-1's review)")
    func cloudJudgeChargedWithNoNextRound() async throws {
        let r = try rig(judge: Reporting(tokens: 777)); defer { done(r) }
        let note = r.project + "/notes.txt"
        try "notes".write(toFile: note, atomically: true, encoding: .utf8)
        let runner = makeRunner(r, client: FailsAfterFirst(readCall(note, tokens: 100)))
        let (task, route) = held(r)
        await runner.accept(task, route: route)
        let id = try #require(r.state.conversations.last { $0.a2aPeer != nil }?.id)
        try await idle(r, id)
        let total = await spent(r)
        #expect(total == 100 + 777, "the one round's 100 tokens and the judge's 777, with no round after the call to carry them")
        await runner.cancelAll()
    }

    @Test("the estimate is charged exactly when the call reported no usage, refused or not (#1579)",
          arguments: [(tokens: 777, refusal: nil, outcome: FleetJudge.Outcome.verdict),
                      (tokens: 777, refusal: "blockReason: SAFETY", outcome: .safetyRefused),
                      (tokens: 777, refusal: "finishReason: RECITATION", outcome: .refused),
                      (tokens: 0, refusal: nil, outcome: .verdict),
                      (tokens: 0, refusal: "blockReason: SAFETY", outcome: .safetyRefused)])
    nonisolated func estimateOnlyWithoutUsage(_ row: (tokens: Int, refusal: String?, outcome: FleetJudge.Outcome)) async {
        let real = Box(0), estimates = Box<[Int]>([])
        let engine: any AuxiliaryInferenceEngine = row.tokens > 0
            ? Reporting(tokens: row.tokens, refusal: row.refusal)
            : (row.refusal == nil ? Quiet() as any AuxiliaryInferenceEngine : SafetyRefusing())
        let outcome = await GuardUsage.$sink.withValue(sink(real)) {
            await judged(engine, real: real, estimates: estimates)
        }
        #expect(outcome == row.outcome)
        #expect(real.value == row.tokens)
        #expect(estimates.value.count == (row.tokens > 0 ? 0 : 1))
    }

    @Test("a judge's usage that reaches no sink isn't charged anywhere, so the call is charged its estimate (#1579)")
    nonisolated func unboundUsageEstimated() async {
        let real = Box(0), estimates = Box<[Int]>([])
        let outcome = await judged(Reporting(tokens: 777), real: real, estimates: estimates)
        #expect(outcome == .verdict)
        #expect(estimates.value.count == 1)
    }

    @Test("two judged calls at once under one sink, one reporting and one not: the real usage plus one estimate (#1579)")
    nonisolated func concurrentCallsKeepTheirOwnFlag() async {
        let real = Box(0), estimates = Box<[Int]>([])
        let gate = TestGate()
        await GuardUsage.$sink.withValue(sink(real)) {
            // The quiet call is asked first and answers last, after the reporting call has reported and been charged.
            async let quiet = judged(Quiet(after: gate), real: real, estimates: estimates)
            let loud = await judged(Reporting(tokens: 777), real: real, estimates: estimates)
            gate.open()
            #expect(loud == .verdict)
            #expect(await quiet == .verdict)
        }
        #expect(real.value == 777)
        #expect(estimates.value.count == 1, "the quiet call's estimate, and none for the call that reported")
    }

    @Test("usage reported after the judge timed out is still charged: an over-charge (estimate and real), never an under-charge (#1579)")
    nonisolated func lateReportOverCharges() async throws {
        let real = Box(0), estimates = Box<[Int]>([])
        let gate = TestGate()
        let outcome = await GuardUsage.$sink.withValue(sink(real)) {
            await judged(Reporting(tokens: 777, after: gate), timeoutSeconds: 0.05, real: real, estimates: estimates)
        }
        #expect(outcome == .timedOut)
        #expect(estimates.value.count == 1, "nothing was reported by the deadline")
        gate.open()
        let deadline = TestClock.deadline(10)
        while real.value == 0, TestClock.now() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(real.value == 777, "the abandoned call's report still reaches the sink it was bound to")
    }

    @Test("the day's count is kept in the store under the peer's key, so a restart doesn't refill it")
    func survivesRestart() async throws {
        let r = try rig(); defer { done(r) }
        await r.state.a2aSpend.add(42, for: A2APeerSpend.key("rune"))
        let wall = r.wall
        let after = GuestSpendLedger(now: { wall.value }, persistence: StoreGuestSpendPersistence(store: r.state.store))
        #expect(await after.todayTotal(for: "a2a:rune") == 42)
    }

    // MARK: Refused before running

    @Test("a peer at its cap is answered rejected naming the cap, and nothing runs; another peer is not affected")
    func overCapRejected() async throws {
        let r = try rig(); defer { done(r) }
        await r.state.a2aSpend.add(A2APeerSpend.dailyTokenCap, for: A2APeerSpend.key("rune"))
        let client = Recorder([reply("x", tokens: 10)])
        let runner = makeRunner(r, client: client)
        let (task, route) = held(r)
        await runner.accept(task, route: route)
        #expect(r.posts.value == [Post(state: "rejected",
                                       text: "This peer has used its daily budget of 500,000 tokens. Nothing ran; it resets at 00:00 UTC.",
                                       final: true)])
        #expect(r.state.conversations.allSatisfy { $0.a2aPeer == nil }, "no task conversation")
        #expect(client.requests.isEmpty && runner.runningTaskId == nil)
        #expect(await r.state.a2aSpendCheck(peer: "kyber") == .within)
    }

    @Test("one token under the cap still runs")
    func underCapRuns() async throws {
        let r = try rig(); defer { done(r) }
        await r.state.a2aSpend.add(A2APeerSpend.dailyTokenCap - 1, for: A2APeerSpend.key("rune"))
        let runner = makeRunner(r, client: Recorder([reply("x", tokens: 10)]))
        let (task, route) = held(r)
        await runner.accept(task, route: route)
        #expect(r.posts.value.first?.state == "working")
        await runner.cancelAll()
    }

    @Test("a ledger that can't be read is answered rejected, and nothing runs")
    func unreadableRejected() async throws {
        let r = try rig(); defer { done(r) }
        r.state.a2aSpend = GuestSpendLedger(persistence: Unreadable())
        let client = Recorder([reply("x", tokens: 10)])
        let runner = makeRunner(r, client: client)
        let (task, route) = held(r)
        await runner.accept(task, route: route)
        #expect(r.posts.value == [Post(state: "rejected", text: "Iris can't check this peer's budget right now, so nothing ran.", final: true)])
        #expect(client.requests.isEmpty && runner.runningTaskId == nil)
    }

    /// The `nth` budget check parks on `gate`; the others answer at once.
    private func parkCheck(_ runner: A2ATaskRunner, on gate: TestGate, nth: Int = 1) {
        let calls = Box(0)
        runner.spendCheck = { state, peer in
            calls.mutate { $0 += 1 }
            if calls.value == nth { await gate.wait() }
            return await state.a2aSpendCheck(peer: peer)
        }
    }

    private func held(_ r: Rig, taskId: String) -> (A2AInbox.Held, A2AInbox.Route) {
        let (task, route) = held(r)
        let message = A2AMessage(messageId: "msg-\(taskId)", taskId: taskId, parts: task.message.parts, metadata: task.message.metadata)
        let envelope = A2AEnvelope(envelopeId: "env-\(taskId)", taskId: taskId, ts: task.envelope.ts, from: task.envelope.from,
                                   to: task.envelope.to, payload: .message(message))
        return (A2AInbox.Held(peer: task.peer, envelope: envelope, message: message),
                A2AInbox.Route(taskId: taskId, envelopeId: "env-\(taskId)", correlationId: route.correlationId, contextId: route.contextId))
    }

    @Test("a task that started while another's budget check was waiting makes that one busy: one task runs, one conversation (fork 2a)")
    func busyAfterTheCheck() async throws {
        let r = try rig(); defer { done(r) }
        let parked = Parked()
        let runner = makeRunner(r, client: parked)
        let gate = TestGate()
        parkCheck(runner, on: gate)
        let (first, firstRoute) = held(r, taskId: "rune--aaaaaaaaaaaa")
        let (second, secondRoute) = held(r, taskId: "rune--bbbbbbbbbbbb")
        let waiting = Task { await runner.accept(first, route: firstRoute) }
        try await gate.waitForArrivals(1)
        await runner.accept(second, route: secondRoute)
        #expect(runner.runningTaskId == secondRoute.taskId)
        gate.open()
        _ = try await value(of: waiting, within: 10)
        #expect(r.posts.value.last == Post(state: "rejected", text: "Iris is busy with another task; nothing ran. Try again later.", final: true))
        #expect(r.state.conversations.filter { $0.a2aPeer != nil }.count == 1, "only the second's conversation")
        #expect(runner.runningTaskId == secondRoute.taskId, "the running task is untouched")
        await runner.cancelAll()
        parked.gate.open()
    }

    @Test("an inbox that closed while a task's budget check was waiting answers it rejected, and nothing runs")
    func closingAfterTheCheck() async throws {
        let r = try rig(); defer { done(r) }
        let client = Recorder([reply("x", tokens: 10)])
        let runner = makeRunner(r, client: client)
        let gate = TestGate()
        parkCheck(runner, on: gate)
        let (task, route) = held(r)
        let waiting = Task { await runner.accept(task, route: route) }
        try await gate.waitForArrivals(1)
        runner.stopAccepting()
        gate.open()
        _ = try await value(of: waiting, within: 10)
        #expect(r.posts.value == [Post(state: "rejected", text: "Iris stopped taking tasks; nothing ran.", final: true)])
        #expect(r.state.conversations.allSatisfy { $0.a2aPeer == nil } && client.requests.isEmpty)
    }

    // MARK: Mid-task

    @Test("crossing the cap mid-task ends it failed, naming the cap, and stops its turn")
    func crossingMidTaskFails() async throws {
        let r = try rig(); defer { done(r) }
        let parked = Parked()
        let runner = makeRunner(r, client: parked)
        let (task, route) = held(r)
        await runner.accept(task, route: route)
        let id = try #require(r.state.conversations.last { $0.a2aPeer != nil }?.id)
        await runner.tick()
        #expect(r.posts.value.count == 1, "under the cap, a tick changes nothing")
        await r.state.a2aSpend.add(A2APeerSpend.dailyTokenCap, for: A2APeerSpend.key("rune"))
        await runner.tick()
        #expect(r.posts.value.last == Post(state: "failed",
                                           text: "This peer has used its daily budget of 500,000 tokens. The task was stopped there.",
                                           final: true))
        #expect(runner.runningTaskId == nil && r.state.a2aEngines[id] == nil)
        parked.gate.open()
    }

    @Test("a cancel that lands while a tick's budget check waits ends the task once; the tick posts nothing after it")
    func cancelDuringTheCheck() async throws {
        let r = try rig(judge: Judge("ESCALATE")); defer { done(r) }
        let note = r.project + "/notes.txt"
        try "notes".write(toFile: note, atomically: true, encoding: .utf8)
        let runner = makeRunner(r, client: Recorder([readCall(note, tokens: 10), reply("waiting", tokens: 10)]))
        let gate = TestGate()
        parkCheck(runner, on: gate, nth: 2)   // the first is accept's
        let (task, route) = held(r)
        await runner.accept(task, route: route)
        let id = try #require(r.state.conversations.last { $0.a2aPeer != nil }?.id)
        try await idle(r, id)
        #expect(r.state.a2aTaskHasOpenHold(id), "the call waits for the owner")
        let ticking = Task { await runner.tick() }   // reads the hold, then parks on the check
        try await gate.waitForArrivals(1)
        await runner.cancel(taskId: route.taskId, peer: "rune")
        gate.open()
        _ = try await value(of: ticking, within: 10)
        #expect(r.posts.value == [Post(state: "working", text: nil, final: false),
                                  Post(state: "canceled", text: "Canceled at the peer's request.", final: true)],
                "no input-required from the stale read after the final")
    }

    @Test("a task already settled when the cap is crossed completes with its reply")
    func settledCompletes() async throws {
        let r = try rig(); defer { done(r) }
        let runner = makeRunner(r, client: Recorder([reply("the answer", tokens: 10)]))
        let (task, route) = held(r)
        await runner.accept(task, route: route)
        let id = try #require(r.state.conversations.last { $0.a2aPeer != nil }?.id)
        try await idle(r, id)
        await r.state.a2aSpend.add(A2APeerSpend.dailyTokenCap, for: A2APeerSpend.key("rune"))
        await runner.tick()
        await runner.tick()
        #expect(r.posts.value.last == Post(state: "completed", text: "the answer", final: true))
    }

    // MARK: Shown

    @Test("the Settings line reads the day's spend against the cap, and says so when it can't be read")
    func todayLine() {
        #expect(A2APeerSpend.todayLine(spent: 0) == "Today: 0 of 500,000 tokens.")
        #expect(A2APeerSpend.todayLine(spent: 12_345) == "Today: 12,345 of 500,000 tokens.")
        #expect(A2APeerSpend.todayLine(spent: GuestSpendLedger.spentForTheDay) == "Today: its spend can't be read, so its tasks are refused.")
    }
}
