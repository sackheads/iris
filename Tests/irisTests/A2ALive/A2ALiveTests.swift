import CryptoKit
import Foundation
import Testing
@testable import IrisKit

/// #1799: the a2a path against the separate test gateway (#1729 S3), never production. Opt-in on `IRIS_A2A_LIVE=1`, so
/// CI and a plain `swift test` skip it; settings come from the environment only (`A2ALiveConfig`). Both sides are
/// principals the gateway relays for (`iris` answers, the peer principal asks): an ask to a principal with no consumer
/// behind it waits out its deadline on gateway v0.1.3 (romar#602), and is refused at once with -32006 from romar#603. Each side signs with a fresh key, pinned by the other.
/// The client and inbox pieces are `A2AFullPathTests.World`'s, pointed at the live gateway.
@MainActor
@Suite("a2a against the live test gateway (#1799, opt-in)", .serialized, .timeLimit(.minutes(5)),
       .enabled(if: A2ALiveConfig.isEnabled()))
struct A2ALiveTests {
    typealias Box = A2AInboxTests.Box

    static let loaded = A2ALiveConfig.load()

    /// The settings, or a failure naming only the variable or path at fault.
    static func config() throws -> A2ALiveConfig {
        switch loaded {
        case .success(let config): return config
        case .failure(let refusal):
            Issue.record("the live suite refused to start: \(refusal)")
            throw refusal
        }
    }

    /// The gateway's keepalive is 15 s (romar's SSEKeepaliveInterval), so B's idle bound is 20.
    static let idle: Double = 20

    @MainActor
    final class World {
        let config: A2ALiveConfig
        let root: URL
        let aKey = IrisSigningKey(), bKey = IrisSigningKey()
        let aRegistry: PeerKeyRegistry
        let bRegistry: PeerKeyRegistry
        let model = A2APeerTaskTests.Recorder([GeminiResponse(candidates: [Candidate(content: Content(role: "model",
                                                                    parts: [Part(text: "pong")]))], usageMetadata: nil)])
        let statuses = Box<[A2AInbox.Status]>([])
        let tasksHanded = Box<[String]>([])
        let suite = "iris-a2a-live-\(UUID().uuidString)"
        private(set) var inbox: A2AInbox?
        private var runner: A2ATaskRunner?
        private var state: AppState?

        init(_ config: A2ALiveConfig) throws {
            self.config = config
            root = URL(fileURLWithPath: IrisPaths.realPath(NSTemporaryDirectory())).appendingPathComponent("iris-a2a-live-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root.appendingPathComponent("project"), withIntermediateDirectories: true)
            aRegistry = PeerKeyRegistry(paths: IrisPaths(root: root.appendingPathComponent("a/.iris")))
            try aRegistry.enroll(RegisteredKey(profile: config.inboxPrincipal, keyId: config.inboxPrincipal, publicKey: bKey.publicKeyWireString))
            bRegistry = PeerKeyRegistry(paths: IrisPaths(root: root.appendingPathComponent("b/.iris")))
            try bRegistry.enroll(RegisteredKey(profile: config.peerPrincipal, keyId: config.peerPrincipal, publicKey: aKey.publicKeyWireString))
        }

        func transport(_ token: A2ALiveToken) -> A2ATransport {
            A2ATransport(baseURL: config.url, bearerToken: token.secret, session: URLSession(configuration: .ephemeral))
        }

        /// B: `iris`'s inbox on a state of its own, a scripted model that answers "pong" and a judge that approves.
        func startInbox() throws {
            let state = AppState(store: try ConversationStore.inMemory(), tier2Provisioning: .provisioned, tier3Provisioning: .provisioned,
                                 createIfEmpty: false, emitLaunchNotices: false)
            let paths = IrisPaths(root: root.appendingPathComponent("b/.iris"))
            state.permissions = PermissionManager(paths: paths, identity: .dev, release: paths)
            state.autoApproveTools = true
            state.vibecopEnabledOverride = false
            let settings = ConfigManager(store: UserDefaults(suiteName: suite)!)
            state.fleetJudgeConfig = { settings }
            state.fleetJudgeFactory = { _ in
                .success(FleetJudge.Live(engine: A2APeerTaskTests.Judge("APPROVE"), provider: .gemini, model: "gemini-4-hydrogen", thinkingLevel: "medium"))
            }
            let store = AccessProfileStore(paths: paths)
            let project = root.appendingPathComponent("project")
            try A2APeerGrants.set(.init(tools: ["read_file"], roots: [.init(path: IrisPaths.realPath(project.path), readOnly: true)]),
                                  principal: config.peerPrincipal, store: store, writer: AccessProfileWriter(paths: paths), rootRefusal: { _, _ in nil }).get()
            let inbox = A2AInbox(transport: transport(config.inbox), principal: config.inboxPrincipal, signingKey: { [bKey] in bKey },
                                 registry: bRegistry, seenSet: CallSeenSet(), pause: { _ in try await Task.sleep(nanoseconds: 100_000_000) },
                                 onTask: { _, _ in })
            inbox.limits.idleSeconds = A2ALiveTests.idle
            inbox.limits.heartbeatSeconds = 5
            inbox.limits.backoffSeconds = [0.5]
            let runner = A2ATaskRunner(state: state) { [weak inbox] route, state, text, final in
                guard let inbox else { return .failed }
                return await inbox.post(route, state: state, text: text, final: final)
            }
            runner.limits.pollSeconds = 0.1
            let scratch = root.appendingPathComponent("Caches/a2a"), model = model, handed = tasksHanded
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
            self.state = state
            self.inbox = inbox
            self.runner = runner
            inbox.start()
        }

        /// An asker on `token`, signing as `principal`, with the gateway's key pinned when there's a usable one.
        func asker(_ token: A2ALiveToken, as principal: String) -> A2AClient {
            var client = A2AClient(transport: transport(token), principal: principal, signingKey: { [aKey] in aKey }, registry: aRegistry)
            client.limits.idleSeconds = A2ALiveTests.idle
            client.pause = { _ in try await Task.sleep(nanoseconds: 250_000_000) }
            if case .success(let key) = config.gatewayKey { client.gatewayKey = { key } }
            return client
        }

        /// The peer asks `iris`: every verified envelope it read, or the error its stream ended with.
        func ask(_ text: String, deadlineSeconds: Double = 60, within seconds: Double = 90) async throws -> Result<[A2AEnvelope], Error> {
            let client = asker(config.peer, as: config.peerPrincipal)
            let addressee = config.inboxPrincipal
            let call = Task<Result<[A2AEnvelope], Error>, Never> {
                var seen: [A2AEnvelope] = []
                do {
                    for try await envelope in client.stream(to: addressee, .init(parts: [.text(text)], deadlineSeconds: deadlineSeconds)) {
                        seen.append(envelope)
                    }
                    return .success(seen)
                } catch { return .failure(error) }
            }
            do { return try await value(of: call, within: seconds) } catch {
                call.cancel()
                return .failure(error)
            }
        }

        var isConnected: Bool { if case .connected = statuses.value.last { return true } else { return false } }
        var connects: Int { statuses.value.filter { if case .connected = $0 { return true } else { return false } }.count }
        func retried(since mark: Int) -> Bool {
            statuses.value.dropFirst(mark).contains { if case .retrying = $0 { return true } else { return false } }
        }

        /// Signs B off, so the next scenario's probe finds the inbox free.
        func close() async {
            if let inbox { _ = try? await value(of: Task { await inbox.stop(signOff: true) }, within: 10) }
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            IrisDefaults.removeSuiteFile(named: suite, in: IrisDefaults.preferencesDirectory)
            try? FileManager.default.removeItem(at: root)
        }
    }

    enum InboxHolder: Equatable { case free, held, unknown(String) }

    /// Whether anything holds `iris`'s inbox, from the gateway's own answer to a heartbeat: 409 `InboxStreamNotConnected`
    /// when no stream is attached, 200 when one is. A holder that just signed off can take a moment to go, so a 200 is
    /// asked again for up to `seconds` before it counts. The probe is a real heartbeat, so it also refreshes a holder's
    /// liveness at the gateway while it asks: a dead holder stays "held" for as long as the probe retries, and the
    /// scenario fails rather than runs. That's the safe way round (dev-1).
    static func inboxHolder(_ world: World, within seconds: Double = 10) async -> InboxHolder {
        let transport = world.transport(world.config.inbox)
        let deadline = TestClock.deadline(seconds)
        var last = InboxHolder.unknown("no answer")
        repeat {
            let probe = Task<InboxHolder, Never> {
                do {
                    switch try await transport.postAgent(["heartbeat"], body: A2AInbox.heartbeatBody([]), timeout: 10) {
                    case .conflict(A2AInbox.streamNotConnected): return .free
                    case .conflict(let why): return .unknown("heartbeat 409 \(why)")
                    case .ok: return .held
                    }
                } catch { return .unknown(A2AError.shown("\(error)")) }
            }
            last = (try? await value(of: probe, within: 15)) ?? .unknown("the heartbeat didn't answer within 15 s")
            if last == .free { return .free }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        } while TestClock.now() < deadline
        return last
    }

    /// The precondition for every scenario that addresses `iris`: nothing else holds its inbox, or a task could go to it
    /// and the scenario would pass or fail for the wrong reason.
    static func requireInboxFree(_ world: World, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        switch await inboxHolder(world) {
        case .free: return
        case .held:
            Issue.record("something else holds the iris inbox on the test gateway; stop it and run again", sourceLocation: sourceLocation)
        case .unknown(let why):
            Issue.record("couldn't tell whether something else holds the iris inbox on the test gateway (\(why)); not run", sourceLocation: sourceLocation)
        }
        throw CancellationError()
    }

    private func waitFor(_ what: @autoclosure () -> String, within seconds: Double, _ done: () -> Bool,
                         sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let deadline = TestClock.deadline(seconds)
        var happened = done()
        while !happened, TestClock.now() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
            happened = done()
        }
        if !happened {
            Issue.record("waited \(seconds) s: \(what())", sourceLocation: sourceLocation)
            throw CancellationError()
        }
    }

    private static func finalState(_ envelopes: [A2AEnvelope]) -> (state: String, text: String?)? {
        guard case .statusUpdate(let update)? = envelopes.last?.payload else { return nil }
        let text = update.status.message?.parts.compactMap { if case .text(let t) = $0 { t } else { nil } }.first
        return (update.status.state, text)
    }

    // MARK: Scenarios

    @Test("ask and answer between two relay principals: the peer reads iris's signed completed with the model's reply, handed to B once")
    func roundTrip() async throws {
        let sleep = A2ALiveSleepWatch()
        defer { sleep.recordIfSlept() }
        let w = try World(Self.config())
        try await Self.requireInboxFree(w)
        try w.startInbox()
        do {
            try await waitFor("B's inbox connected (statuses \(w.statuses.value.suffix(4)))", within: 30) { w.isConnected }
        } catch { await w.close(); throw error }
        let result = try await w.ask("ping")
        await w.close()
        guard case .success(let envelopes) = result else {
            Issue.record("the ask failed: \(result); B handed \(w.tasksHanded.value.count), statuses \(w.statuses.value.suffix(4))")
            return
        }
        #expect(Self.finalState(envelopes)?.state == "completed")
        #expect(Self.finalState(envelopes)?.text == "pong")
        #expect(w.tasksHanded.value.count == 1)
    }

    /// The ask goes to `iris` with nothing holding its inbox: the gateway ends it at once with its own signed failure,
    /// which the peer verifies under the pinned gateway key. Without a usable key this fails: the unsigned path would
    /// otherwise stand in for the signature check, and the ask would only run to its bound.
    @Test("an offline relay principal: the ask ends with the gateway's signed IrisOffline, verified under the pinned gateway key")
    func offlinePeer() async throws {
        let sleep = A2ALiveSleepWatch()
        defer { sleep.recordIfSlept() }
        let config = try Self.config()
        if case .failure(let refusal) = config.gatewayKey {
            Issue.record("the offline scenario needs the gateway key: \(refusal)")
            return
        }
        let w = try World(config)
        try await Self.requireInboxFree(w)
        let result = try await w.ask("anyone there?", deadlineSeconds: 60, within: 45)
        await w.close()
        guard case .failure(let error) = result, case A2AStreamError.gatewayFailed(let reason)? = error as? A2AStreamError else {
            Issue.record("expected the gateway's signed IrisOffline, got \(result)")
            return
        }
        #expect(reason == "IrisOffline")
    }

    @Test("an ask whose token lacks submit scope for iris is refused 403, naming the scope")
    func noSubmitScope() async throws {
        let sleep = A2ALiveSleepWatch()
        defer { sleep.recordIfSlept() }
        let config = try Self.config()
        let w = try World(config)
        try await Self.requireInboxFree(w)
        let client = w.asker(config.noSubmit, as: config.noSubmitPrincipal)
        let addressee = config.inboxPrincipal
        let call = Task<Error?, Never> {
            do { _ = try await client.send(to: addressee, .init(parts: [.text("ping")], deadlineSeconds: 30)); return nil } catch { return error }
        }
        let error = try await value(of: call, within: 30)
        await w.close()
        guard case A2AError.http(let status, let message)? = error as? A2AError else {
            Issue.record("expected HTTP 403, got \(error.map { "\($0)" } ?? "an accepted ask")")
            return
        }
        #expect(status == 403)
        #expect(message.contains("submit"), "the refusal names the missing scope: \(message)")
    }

    @Test("an expired token is refused 401")
    func expiredToken() async throws {
        let sleep = A2ALiveSleepWatch()
        defer { sleep.recordIfSlept() }
        let config = try Self.config()
        let w = try World(config)
        try await Self.requireInboxFree(w)
        let client = w.asker(config.expired, as: config.peerPrincipal)
        let addressee = config.inboxPrincipal
        let call = Task<Error?, Never> {
            do { _ = try await client.send(to: addressee, .init(parts: [.text("ping")], deadlineSeconds: 30)); return nil } catch { return error }
        }
        let error = try await value(of: call, within: 30)
        await w.close()
        guard case A2AError.http(let status, _)? = error as? A2AError else {
            Issue.record("expected HTTP 401, got \(error.map { "\($0)" } ?? "an accepted ask")")
            return
        }
        #expect(status == 401)
    }

    /// The live twin of `A2AFullPathTests.secondHolderReplacesFirst`: a second GET on iris's token replaces B's inbox,
    /// as romar's `handleIrisInboxGet` cancels the old one. The second holder reads until its stream opens and is then
    /// closed for good, so B must reconnect once and stay up, and a task after is handed over once. (A dropped flow,
    /// a blackhole with no FIN, is `A2AFullPathTests`' alone: it needs the fault proxy on the path.)
    @Test("inbox replaced by a second holder: B's stream is closed, B reconnects once and stays up, and a task after is handed over once")
    func inboxReplacedBySecondHolder() async throws {
        let sleep = A2ALiveSleepWatch()
        defer { sleep.recordIfSlept() }
        let w = try World(Self.config())
        try await Self.requireInboxFree(w)
        try w.startInbox()
        // Held out here so a failure ends it too: left reading, it would keep iris's inbox into the next scenario, whose
        // precondition would then blame "something else" (dev-1).
        var holder: Task<Void, Never>?
        do {
            try await waitFor("B's inbox connected (statuses \(w.statuses.value.suffix(4)))", within: 30) { w.isConnected }
            let mark = w.statuses.value.count, before = w.connects
            // The second holder: one read of iris's inbox on the same token, ended once it's open.
            let second = w.transport(w.config.inbox)
            let opened = Box(false)
            let oneShot = Task<Void, Never> {
                do {
                    for try await event in second.inboxEvents(idleSeconds: A2ALiveTests.idle) where event.event == A2ATransport.openEvent {
                        opened.mutate { $0 = true }
                        return
                    }
                } catch {}
            }
            holder = oneShot
            try await waitFor("the second holder's stream to open", within: 30) { opened.value }
            _ = try await value(of: oneShot, within: 10)
            try await waitFor("B to see its stream closed", within: 30) { w.retried(since: mark) }
            try await waitFor("B to reconnect", within: 30) { w.connects > before && w.isConnected }
            // Steady: no second holder is left to take it back, so B stays up through a keepalive or two. Well past the
            // idle bound, so a drop for silence lands inside the window rather than at its edge (dev-3, dev-1).
            let settled = w.statuses.value.count
            try await Task.sleep(nanoseconds: UInt64((A2ALiveTests.idle + 15) * 1_000_000_000))
            #expect(!w.retried(since: settled), "B flapped after reconnecting: \(w.statuses.value.suffix(6))")
            #expect(w.isConnected)
        } catch {
            holder?.cancel()
            await w.close()
            throw error
        }
        let result = try await w.ask("ping")
        await w.close()
        guard case .success(let envelopes) = result else { Issue.record("the ask failed: \(result)"); return }
        #expect(Self.finalState(envelopes)?.state == "completed")
        #expect(w.tasksHanded.value.count == 1, "handed over once")
    }
}
