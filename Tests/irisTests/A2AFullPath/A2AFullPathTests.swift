import Foundation
import Testing
@testable import IrisKit

/// #1729 S2: the whole a2a path between two Iris principals over real loopback sockets: `iris-a` asks, the gateway
/// delivers to `iris`'s inbox, B acks, runs the task on a scripted model and answers with a signed status, and A
/// verifies it. A fault proxy sits between B and the gateway, since what failed live was below every URLProtocol mock:
/// an inbox flow that died without a FIN.
@MainActor
@Suite("a2a full path over loopback sockets (#1729 S2)", .serialized, .timeLimit(.minutes(5)))
struct A2AFullPathTests {
    typealias Box = A2AInboxTests.Box

    /// The whole world for one scenario. Torn down by `close()`, bounded so a stuck read can't hold the run.
    @MainActor
    final class World {
        let root: URL
        let aKey = IrisSigningKey(), bKey = IrisSigningKey()
        /// The fake, or romar's real gateway when `IRIS_A2A_GATEWAY_BIN` and `IRIS_A2A_NATS_BIN` are set.
        let gateway: any A2AGatewayFixture
        /// The fake, for what only it can stage or count; nil against the real gateway.
        let fake: FakeA2AGateway?
        let proxy: LoopbackFaultProxy
        /// The TLS + h2 front between the fault proxy and the gateway, when `IRIS_A2A_H2_PROXY_BIN` is set.
        let h2: A2AH2Front?
        let state: AppState
        let inbox: A2AInbox
        let runner: A2ATaskRunner
        let model = A2APeerTaskTests.Recorder([GeminiResponse(candidates: [Candidate(content: Content(role: "model",
                                                                    parts: [Part(text: "pong")]))], usageMetadata: nil)])
        let statuses = Box<[A2AInbox.Status]>([])
        let tasksHanded = Box<[String]>([])
        let suite = "iris-a2a-full-\(UUID().uuidString)"
        private let aRegistry: PeerKeyRegistry
        private let bRegistry: PeerKeyRegistry
        /// B's idle bound: under the fake's 0.2 s keepalive, or romar's 15 s.
        static var idle: Double { RealA2AGateway.isEnabled ? 20 : 1.5 }
        var idle: Double { Self.idle }
        /// How long a wait for B to notice a dead flow and come back may take.
        var noticeWithin: Double { Self.idle + 4.5 }
        static let aToken = "token-a-\(UUID().uuidString)", bToken = "token-b-\(UUID().uuidString)"

        init(ackWindow: Double = 5) throws {
            root = URL(fileURLWithPath: IrisPaths.realPath(NSTemporaryDirectory())).appendingPathComponent("iris-a2a-full-\(UUID().uuidString)")
            let project = root.appendingPathComponent("project")
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
            let tokens = [Self.aToken: "iris-a", Self.bToken: "iris"]
            if RealA2AGateway.isEnabled {
                gateway = try RealA2AGateway(tokens: tokens)
                fake = nil
            } else {
                let fake = try FakeA2AGateway(tokens: tokens)
                fake.ackWindow = ackWindow
                gateway = fake
                self.fake = fake
            }
            // The real gateway's ack window is romar's 5 s.
            let window = fake == nil ? 5 : ackWindow
            h2 = A2AH2Front.isEnabled ? try A2AH2Front(upstreamPort: gateway.port) : nil
            // B → fault proxy (TCP) → [TLS + h2 front] → gateway; A asks the gateway directly.
            proxy = try LoopbackFaultProxy(upstreamPort: h2?.tlsPort ?? gateway.port)

            // A: the asker. Its registry pins B's key.
            aRegistry = PeerKeyRegistry(paths: IrisPaths(root: root.appendingPathComponent("a/.iris")))
            try aRegistry.enroll(RegisteredKey(profile: "iris", keyId: "iris", publicKey: bKey.publicKeyWireString))

            // B: the inbox, on an app state of its own, with a scripted model and a judge that approves.
            state = AppState(store: try ConversationStore.inMemory(), tier2Provisioning: .provisioned, tier3Provisioning: .provisioned,
                             createIfEmpty: false, emitLaunchNotices: false)
            let paths = IrisPaths(root: root.appendingPathComponent("b/.iris"))
            state.permissions = PermissionManager(paths: paths, identity: .dev, release: paths)
            state.autoApproveTools = true
            state.vibecopEnabledOverride = false
            let config = ConfigManager(store: UserDefaults(suiteName: suite)!)
            state.fleetJudgeConfig = { config }
            state.fleetJudgeFactory = { _ in
                .success(FleetJudge.Live(engine: A2APeerTaskTests.Judge("APPROVE"), provider: .gemini, model: "gemini-4-hydrogen", thinkingLevel: "medium"))
            }
            let store = AccessProfileStore(paths: paths)
            try A2APeerGrants.set(.init(tools: ["read_file"], roots: [.init(path: IrisPaths.realPath(project.path), readOnly: true)]),
                                  principal: "iris-a", store: store, writer: AccessProfileWriter(paths: paths), rootRefusal: { _, _ in nil }).get()
            bRegistry = PeerKeyRegistry(paths: paths)
            try bRegistry.enroll(RegisteredKey(profile: "iris-a", keyId: "iris-a", publicKey: aKey.publicKeyWireString))

            let base = URL(string: "\(h2 == nil ? "http" : "https")://127.0.0.1:\(proxy.port)")!
            let transport = A2ATransport(baseURL: base, bearerToken: Self.bToken, session: h2?.session() ?? URLSession(configuration: .ephemeral))
            let handed = tasksHanded
            let inbox = A2AInbox(transport: transport, principal: "iris", signingKey: { [bKey] in bKey }, registry: bRegistry,
                                 seenSet: CallSeenSet(), pause: { _ in try await Task.sleep(nanoseconds: 100_000_000) },
                                 onTask: { _, _ in })
            if let h2 { inbox.makeStreamSession = { h2.session() } }
            // Short bounds, so a dead flow shows within seconds: idle 1.5 s, a heartbeat every 0.5 s. The real gateway
            // sends its keepalive every 15 s (romar's SSEKeepaliveInterval), so against it the bound is 20 s.
            inbox.limits.idleSeconds = Self.idle
            inbox.limits.heartbeatSeconds = 0.5
            inbox.limits.backoffSeconds = [0.1]
            inbox.limits.ackWindowSeconds = min(window + 0.5, 5)
            let runner = A2ATaskRunner(state: state) { [weak inbox] route, state, text, final in
                guard let inbox else { return .failed }
                return await inbox.post(route, state: state, text: text, final: final)
            }
            runner.limits.pollSeconds = 0.1
            let scratch = root.appendingPathComponent("Caches/a2a"), model = model
            runner.startTask = { state, peer, text, skipped in
                state.startA2ATask(peer: peer, text: text, skippedParts: skipped, scratchRoot: scratch, store: store, client: model)
            }
            inbox.onTask = { [runner] held, route in
                handed.mutate { $0.append(route.taskId) }
                await runner.accept(held, route: route)
            }
            inbox.activeTaskIds = runner.activeTaskIds
            let statuses = statuses
            inbox.onStatus = { status in statuses.mutate { $0.append(status) } }
            self.inbox = inbox
            self.runner = runner
            inbox.start()
        }

        /// Where B reaches the gateway: through the fault proxy, over TLS when the h2 front is on.
        var bBase: URL { URL(string: "\(h2 == nil ? "http" : "https")://127.0.0.1:\(proxy.port)")! }
        func bSession() -> URLSession { h2?.session() ?? URLSession(configuration: .ephemeral) }

        /// B's live inbox flow at the proxy. Over h2 it's B's one connection, heartbeats and all, since TLS hides the
        /// request line.
        func inboxLinks() -> [LoopbackFaultProxy.Link] {
            (h2 == nil ? proxy.links(startingWith: "GET /v1/agents/iris/inbox") : proxy.links(startingWith: "")).filter { !$0.isStalled }
        }

        /// Another inbox on B's own token and key: a second holder, as a second Iris on the same principal would be.
        func secondInbox(onStatus: @escaping @Sendable (A2AInbox.Status) -> Void) -> A2AInbox {
            let transport = A2ATransport(baseURL: bBase, bearerToken: Self.bToken, session: bSession())
            let other = A2AInbox(transport: transport, principal: "iris", signingKey: { [bKey] in bKey }, registry: bRegistry,
                                 seenSet: CallSeenSet(), pause: { _ in try await Task.sleep(nanoseconds: 100_000_000) },
                                 onTask: { _, _ in })
            other.limits = inbox.limits
            if let h2 { other.makeStreamSession = { h2.session() } }
            other.onStatus = onStatus
            other.start()
            return other
        }

        func asker(idleSeconds: Double = 5, graceSeconds: Double = 30) -> A2AClient {
            let transport = A2ATransport(baseURL: URL(string: "http://127.0.0.1:\(gateway.port)")!, bearerToken: Self.aToken,
                                         session: URLSession(configuration: .ephemeral))
            var client = A2AClient(transport: transport, principal: "iris-a", signingKey: { [aKey] in aKey }, registry: aRegistry)
            client.limits.idleSeconds = idleSeconds
            client.limits.graceSeconds = graceSeconds
            client.pause = { _ in try await Task.sleep(nanoseconds: 100_000_000) }
            return client
        }

        /// Asks B and returns every verified envelope A read, or the error its stream ended with.
        func ask(_ text: String, deadlineSeconds: Double = 60, graceSeconds: Double = 30,
                 within seconds: Double = 20) async throws -> Result<[A2AEnvelope], Error> {
            let client = asker(graceSeconds: graceSeconds)
            let call = Task<Result<[A2AEnvelope], Error>, Never> {
                var seen: [A2AEnvelope] = []
                do {
                    for try await envelope in client.stream(to: "iris", .init(parts: [.text(text)], deadlineSeconds: deadlineSeconds)) {
                        seen.append(envelope)
                    }
                    return .success(seen)
                } catch { return .failure(error) }
            }
            // A bound that passes is a failure like any other, so the world is still closed (and its gateway's log read).
            do { return try await value(of: call, within: seconds) } catch {
                call.cancel()
                return .failure(error)
            }
        }

        var status: A2AInbox.Status? { statuses.value.last }
        /// Whether B retried since `mark` (a count of statuses taken before the fault): `.retrying` is the last status
        /// for only the backoff and the connect, which a poll can miss.
        func retried(since mark: Int) -> Bool {
            statuses.value.dropFirst(mark).contains { if case .retrying = $0 { return true } else { return false } }
        }
        var isConnected: Bool { if case .connected = status { return true } else { return false } }
        /// How many times B's inbox has come up: a reconnect is a second.
        var connects: Int { statuses.value.filter { if case .connected = $0 { return true } else { return false } }.count }

        func close() async {
            proxy.releaseAll()
            let inbox = inbox
            _ = try? await value(of: Task { await inbox.stop(signOff: false) }, within: 5)
            gateway.close()
            h2?.close()
            proxy.stop()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            IrisDefaults.removeSuiteFile(named: suite, in: IrisDefaults.preferencesDirectory)
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func waitFor(_ what: @autoclosure () -> String, within seconds: Double = 10, _ done: () -> Bool,
                         sourceLocation: SourceLocation = #_sourceLocation) async throws {
        // One read decides both: a predicate over B's last status can be true and then false 0.1 s later (#1742).
        let deadline = TestClock.deadline(seconds)
        var happened = done()
        while !happened, TestClock.now() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
            happened = done()
        }
        if !happened { Issue.record("waited \(seconds) s: \(what())", sourceLocation: sourceLocation) }
    }

    private static func finalState(_ envelopes: [A2AEnvelope]) -> (state: String, text: String?)? {
        guard case .statusUpdate(let update)? = envelopes.last?.payload else { return nil }
        let text = update.status.message?.parts.compactMap { if case .text(let t) = $0 { t } else { nil } }.first
        return (update.status.state, text)
    }

    // MARK: Scenarios

    @Test("ask, deliver, run, answer, verify: A reads B's signed completed with the model's reply, delivered and acked once")
    func happyPath() async throws {
        let w = try World()
        try await waitFor("B's inbox connected (statuses \(w.statuses.value.suffix(4)))") { w.isConnected }
        let result = try await w.ask("ping")
        await w.close()
        guard case .success(let envelopes) = result else {
            Issue.record("A's stream failed: \(result); B handed \(w.tasksHanded.value), statuses \(w.statuses.value.suffix(4))")
            return
        }
        #expect(Self.finalState(envelopes)?.state == "completed")
        #expect(Self.finalState(envelopes)?.text == "pong")
        #expect(w.tasksHanded.value.count == 1)
        if let fake = w.fake {
            let taskId = try #require(fake.taskIds.first)
            #expect(fake.deliveries(of: taskId) == 1 && fake.acks(of: taskId) == 1)
            #expect(w.tasksHanded.value == [taskId])
            // romar's agreement check passed, and A read past the gateway's attested echo to the answer (#1739).
            #expect(fake.droppedForAgreement.isEmpty)
            #expect(fake.task(taskId)?.events.first == FakeA2AGateway.submittedEcho(taskId: taskId))
        }
    }

    /// The live bug (#1732): the inbox's flow died with no FIN, the read never woke, and B stayed "open" with heartbeats
    /// keeping it online. The proxy stalls the inbox's connection both ways and closes nothing. On main before #1732 this
    /// hung in 13 of 20 runs at a 6 s bound, and 3 of 6 never recovered in 120 s, so it runs ten times here: each must
    /// leave "connected" within the idle bound and reconnect.
    @Test("a blackholed inbox flow, ten times over: each time B leaves open within its idle bound and reconnects, and a task after is delivered exactly once")
    func blackholedInbox() async throws {
        let w = try World()
        try await waitFor("B's inbox connected (statuses \(w.statuses.value.suffix(4)))") { w.isConnected }
        // Ten cycles on the fake; two against the real gateway, whose 15 s keepalive makes each one 20 s.
        for cycle in 1...(w.fake == nil ? 2 : 10) {
            let before = w.connects
            // Over h2 TLS hides which connection is the stream's (#1732 gives the stream a session of its own, beside the
            // heartbeats' and acks'), so all of B's go dead together, and come back once B has reconnected.
            let links = w.inboxLinks()
            #expect(w.h2 == nil ? links.count == 1 : !links.isEmpty, "cycle \(cycle): B's live flows")
            let mark = w.statuses.value.count
            links.forEach { $0.stall() }
            // Idle bound 1.5 s, plus slack for the retry to be reported and the reconnect.
            try await waitFor("cycle \(cycle): B to leave connected after the flow went dead", within: w.noticeWithin) {
                w.retried(since: mark)
            }
            try await waitFor("cycle \(cycle): B to reconnect on a new flow", within: w.noticeWithin) { w.connects > before && w.isConnected }
            if w.h2 != nil { links.forEach { $0.release() } }
        }
        let result = try await w.ask("ping")
        await w.close()
        guard case .success(let envelopes) = result else { Issue.record("A's stream failed: \(result)"); return }
        #expect(Self.finalState(envelopes)?.state == "completed")
        #expect(w.tasksHanded.value.count == 1, "exactly once")
        if let fake = w.fake, let taskId = fake.taskIds.first { #expect(fake.deliveries(of: taskId) == 1) }
    }

    @Test("a gateway restart: every flow ends with a FIN, B reconnects to the new listener, and a task after is answered")
    func gatewayRestart() async throws {
        let w = try World()
        try await waitFor("B's inbox connected (statuses \(w.statuses.value.suffix(4)))") { w.isConnected }
        let mark = w.statuses.value.count
        w.gateway.stopListening()
        try await waitFor("B to notice the restart", within: w.noticeWithin) { w.retried(since: mark) }
        try w.gateway.restart()
        try await waitFor("B to reconnect to the restarted gateway", within: w.noticeWithin) { w.connects >= 2 && w.isConnected }
        let result = try await w.ask("ping")
        await w.close()
        guard case .success(let envelopes) = result else { Issue.record("A's stream failed: \(result)"); return }
        #expect(Self.finalState(envelopes)?.state == "completed")
        #expect(w.tasksHanded.value.count == 1)
    }

    /// Fake only: the real gateway can't be told to hold a delivery past its deadline.
    @Test("an expired deadline: a task that reaches B after it is acked and answered with a signed rejected, and never runs",
          .enabled(if: !RealA2AGateway.isEnabled))
    func expiredDeadline() async throws {
        let w = try World()
        try await waitFor("B's inbox connected (statuses \(w.statuses.value.suffix(4)))") { w.isConnected }
        try #require(w.fake).deliveryDelay = 2.5
        let result = try await w.ask("ping", deadlineSeconds: 2)
        await w.close()
        guard case .success(let envelopes) = result else { Issue.record("A's stream failed: \(result)"); return }
        #expect(Self.finalState(envelopes)?.state == "rejected", "\(envelopes.map(\.payload))")
        #expect(w.tasksHanded.value.isEmpty, "nothing ran")
        #expect(w.model.requests.isEmpty)
    }

    /// romar's `handleIrisAckTimeout`: an ack that's late fails the task to its sender and signs the inbox off, and the
    /// gateway never redelivers. B must notice the server's close and reconnect for the next task.
    /// Fake only. Over h2 the proxy can't pick the ack out by its request line, which TLS hides. On the real gateway the
    /// ack window is its own 5 s, not `ackWindow`, and B sends the ack on a connection already open, so stalling new
    /// links never delays it (#1743's run: A read `completed`).
    @Test("an ack that lands after the window: the task fails to A (an unsigned hint, so its ask runs to its bound), the gateway closes B's inbox, B reconnects, and a later task is delivered",
          .enabled(if: !A2AH2Front.isEnabled && !RealA2AGateway.isEnabled))
    func ackAfterTimeout() async throws {
        let w = try World(ackWindow: 1)
        try await waitFor("B's inbox connected (statuses \(w.statuses.value.suffix(4)))") { w.isConnected }
        w.proxy.stallNewLinks { $0.hasPrefix("POST /v1/agents/iris/tasks/") && $0.contains("/ack ") }
        // The fake's failure is unsigned, so since #1761 it's a hint: A's ask runs to its own (short) bound and names it.
        let first = try await w.ask("ping", deadlineSeconds: 3, graceSeconds: 0.5)
        guard case .failure(let error) = first, case A2AStreamError.timedOut(_, let claim)? = error as? A2AStreamError else {
            Issue.record("A should end at its bound, naming the gateway's unverified failure: \(first)")
            await w.close()
            return
        }
        #expect(claim?.state == "failed" && claim?.isFinal == true)
        try await waitFor("B to reconnect after the gateway's sign-off", within: w.noticeWithin) { w.connects >= 2 && w.isConnected }
        w.proxy.stallNewLinks(where: nil)
        w.proxy.releaseAll()
        let second = try await w.ask("ping again")
        await w.close()
        guard case .success(let envelopes) = second else { Issue.record("A's second stream failed: \(second)"); return }
        #expect(Self.finalState(envelopes)?.state == "completed")
        #expect(w.tasksHanded.value.count == 1, "the late task never ran, and only the later one did")
        if let fake = w.fake {
            let firstTask = fake.taskIds.first { fake.task($0)?.events.count == 1 }
            #expect(firstTask.map { fake.deliveries(of: $0) } == 1, "never redelivered")
        }
    }

    /// The read from before a reconnect must never hand B a task (#1732's fence). The task is written while B's flow is
    /// stalled, so its bytes wait in that dead flow; B reconnects, which closes the old stream at the gateway, as romar's
    /// does; then the proxy releases the old flow, and the stale reader wakes holding the task. Fake only: the real
    /// gateway delivers through its own consumer, and its timing over the stall can't be pinned.
    @Test("a stale reader that wakes after a reconnect hands on nothing; the next task is delivered once",
          .enabled(if: !RealA2AGateway.isEnabled && !A2AH2Front.isEnabled))
    func staleReader() async throws {
        let w = try World(ackWindow: 10)
        try await waitFor("B's inbox connected (statuses \(w.statuses.value.suffix(4)))") { w.isConnected }
        let fake = try #require(w.fake)
        let old = w.proxy.links(startingWith: "GET /v1/agents/iris/inbox")
        old.forEach { $0.stall() }
        // Never answered (B mustn't run it), so not awaited: cancelled below.
        let client = w.asker()
        let stale = Task { for try await _ in client.stream(to: "iris", .init(parts: [.text("stale")])) {} }
        try await waitFor("the gateway to write the task into the stalled flow") { fake.taskIds.count == 1 && fake.deliveries(of: fake.taskIds[0]) == 1 }
        try await waitFor("B to reconnect on a new flow", within: w.noticeWithin) { w.connects >= 2 && w.isConnected }
        old.forEach { $0.release() }
        try await Task.sleep(nanoseconds: 1_500_000_000)
        let staleTask = fake.taskIds[0]
        #expect(fake.acks(of: staleTask) == 0 && w.tasksHanded.value.isEmpty, "the stale read handed on nothing")
        stale.cancel()
        let result = try await w.ask("ping")
        await w.close()
        guard case .success(let envelopes) = result else { Issue.record("A's stream failed: \(result)"); return }
        #expect(Self.finalState(envelopes)?.state == "completed")
        #expect(w.tasksHanded.value.count == 1, "only the live task ran")
    }

    /// romar's `handleIrisInboxGet` cancels the old inbox when the same token opens another. Two holders (B twice) must
    /// each see their stream closed, report it and reconnect: a visible flap with both counts rising, never one side
    /// silently "open".
    @Test("a second inbox on the same token closes the first: both holders flap visibly, each reconnecting, neither silently open")
    func secondHolderReplacesFirst() async throws {
        let w = try World()
        try await waitFor("B's inbox connected (statuses \(w.statuses.value.suffix(4)))") { w.isConnected }
        let otherStatuses = Box<[A2AInbox.Status]>([])
        let other = w.secondInbox { status in otherStatuses.mutate { $0.append(status) } }
        func connects(_ s: [A2AInbox.Status]) -> Int { s.filter { if case .connected = $0 { return true } else { return false } }.count }
        func retried(_ s: [A2AInbox.Status]) -> Bool { s.contains { if case .retrying = $0 { return true } else { return false } } }
        try await waitFor("both holders to flap", within: w.noticeWithin) {
            connects(w.statuses.value) >= 3 && connects(otherStatuses.value) >= 3 && retried(w.statuses.value) && retried(otherStatuses.value)
        }
        _ = try? await value(of: Task { await other.stop(signOff: false) }, within: 5)
        // B alone, proved rather than read off its last status: when the second holder's open came last, B still says
        // connected until it reads its close, and an ask then goes to the stopped holder's stream, unacked; the gateway's
        // unsigned failure is a hint (#1761), so A runs to its bound (#1889). Kill B's flow, see B leave connected, then
        // wait for a connect after that: a stream B opened after every open the second holder made. The mark is taken
        // from the same read that sees B connected, so B's next status is the retry this waits for (dev-2's review).
        var mark = 0, before = 0
        try await waitFor("B connected once the second holder stopped", within: w.noticeWithin) {
            let seen = w.statuses.value
            mark = seen.count
            before = seen.filter { if case .connected = $0 { return true } else { return false } }.count
            if case .connected? = seen.last { return true } else { return false }
        }
        let links = w.inboxLinks()
        links.forEach { $0.stall() }
        try await waitFor("B to leave connected after its flow went dead", within: w.noticeWithin) { w.retried(since: mark) }
        try await waitFor("B to reconnect on a flow of its own, holding the inbox alone", within: w.noticeWithin) {
            w.connects > before && w.isConnected
        }
        if w.h2 != nil { links.forEach { $0.release() } }
        let result = try await w.ask("ping")
        await w.close()
        guard case .success(let envelopes) = result else { Issue.record("A's stream failed: \(result)"); return }
        #expect(Self.finalState(envelopes)?.state == "completed")
    }

    /// h2 only: what fits "heartbeats kept Iris online" best. The inbox STREAM goes quiet while its connection lives on,
    /// carrying the heartbeats. B must still leave "connected" within its idle bound, open a fresh stream, and get the
    /// next task once.
    @Test("a dead inbox stream on a live h2 connection: heartbeats keep flowing, yet B leaves open, reopens the stream, and a task after is delivered once",
          .enabled(if: A2AH2Front.isEnabled))
    func deadStreamLiveConnection() async throws {
        let w = try World()
        try await waitFor("B's inbox connected (statuses \(w.statuses.value.suffix(4)))") { w.isConnected }
        let h2 = try #require(w.h2)
        let before = w.connects, beats = w.fake?.heartbeatCount("iris") ?? 0, mark = w.statuses.value.count
        h2.stallInbox()
        try await waitFor("B to leave connected while its connection lives", within: w.noticeWithin) { w.retried(since: mark) }
        if let fake = w.fake { #expect(fake.heartbeatCount("iris") > beats, "the heartbeats kept flowing on the same connection") }
        try await waitFor("B to reopen its inbox stream", within: w.noticeWithin) { w.connects > before && w.isConnected }
        let result = try await w.ask("ping")
        await w.close()
        guard case .success(let envelopes) = result else { Issue.record("A's stream failed: \(result)"); return }
        #expect(Self.finalState(envelopes)?.state == "completed")
        #expect(w.tasksHanded.value.count == 1)
    }
}
