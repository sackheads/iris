import Foundation
import Testing
@testable import IrisKit

/// #931 B1: the inbox in the app: the Settings flag opens and closes it, with its task runner (B2b-2).
/// A local fake gateway only, never the live one.
@MainActor
@Suite("A2A inbox in the app (#931 B1)", .timeLimit(.minutes(1)))
struct A2AInboxWiringTests {
    private func appState() throws -> AppState {
        AppState(store: try ConversationStore.inMemory(), tier2Provisioning: .provisioned, tier3Provisioning: .provisioned,
                 createIfEmpty: false, emitLaunchNotices: false)
    }

    private func config() -> (ConfigManager, () -> Void) {
        let name = "iris-a2a-inbox-\(UUID().uuidString)"
        let store = UserDefaults(suiteName: name)!
        // An in-memory guarded item: the flag is a guarded setting, and a test must never write the real one.
        let config = ConfigManager(store: store, guardedSecrets: KeychainManager(serviceSuffix: ".test-\(UUID().uuidString)", inMemory: true))
        return (config, {
            store.removePersistentDomain(forName: name)
            IrisDefaults.removeSuiteFile(named: name, in: IrisDefaults.preferencesDirectory)
        })
    }

    @Test("the inbox opens only when the flag is on, closes with a sign-off when it's turned off, and a bad setup shows why")
    func flagOpensAndCloses() async throws {
        let state = try appState()
        let (config, done) = config(); defer { done() }
        let deletes = A2AInboxTests.Box(0)
        /// For each inbox (told apart by the token the factory gives it), how many DELETEs had landed at its first GET.
        let deletesAtFirstGet = A2AInboxTests.Box<[String: Int]>([:])
        let scoped = MockURLProtocol.scopedSession { request in
            if request.httpMethod == "DELETE" { deletes.mutate { $0 += 1 } }
            if request.httpMethod == "GET", let token = request.value(forHTTPHeaderField: "Authorization") {
                let seen = deletes.value
                deletesAtFirstGet.mutate { if $0[token] == nil { $0[token] = seen } }
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!,
                    Data(": connected\n\n".utf8))
        }
        defer { scoped.remove() }
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("iris-a2a-wiring-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        state.a2aPaths = IrisPaths(root: root)
        let made = A2AInboxTests.Box(0)
        state.makeA2AInbox = { _ in
            made.mutate { $0 += 1 }
            return A2AInbox(transport: A2ATransport(baseURL: URL(string: "https://gateway.test")!, bearerToken: "t\(made.value)", session: scoped.session),
                            principal: "iris-dev", signingKey: { IrisSigningKey() }, registry: PeerKeyRegistry(paths: IrisPaths(root: root)),
                            seenSet: CallSeenSet(), pause: { _ in try await Task.sleep(nanoseconds: 20_000_000) }, onTask: { _, _ in })
        }

        state.syncA2AInbox(config: config)
        #expect(state.a2aInbox == nil && made.value == 0, "off by default: nothing made, nothing opened")

        config.a2aAcceptInbound = true
        state.syncA2AInbox(config: config)
        state.syncA2AInbox(config: config)
        let started = TestClock.deadline(10)
        while state.a2aInbox?.isRunning != true, TestClock.now() < started { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect(state.a2aInbox?.isRunning == true && made.value == 1, "on: one inbox, opened once")
        #expect(state.a2aTaskRunner != nil, "the runner comes with the inbox (B2b-2)")
        #expect(state.a2aInbox?.activeTaskIds() == [], "the heartbeat reads the runner, which runs nothing yet")

        // An unroutable delivery is counted where Settings shows it (#1529's ruling).
        state.a2aInbox?.onUnroutable("no task id the gateway could have routed")
        let counted = TestClock.deadline(10)
        while state.a2aInboxUnroutable == 0, TestClock.now() < counted { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect(state.a2aInboxUnroutable == 1)
        #expect(A2AGatewaySection.describe(unroutable: 1).contains("1 delivery Iris couldn't read"))

        config.a2aAcceptInbound = false
        state.syncA2AInbox(config: config)
        #expect(state.a2aInbox == nil && state.a2aInboxStatus == .stopped)
        #expect(state.a2aTaskRunner == nil, "and goes with it")
        let deadline = TestClock.deadline(10)
        while deletes.value == 0, TestClock.now() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect(deletes.value == 1, "turning it off signs off at the gateway")

        // Off and straight back on: the new inbox opens only after the old one's sign-off, so that DELETE can't land
        // after the new GET and sign it off (dev-1).
        config.a2aAcceptInbound = true
        state.syncA2AInbox(config: config)
        config.a2aAcceptInbound = false
        state.syncA2AInbox(config: config)
        config.a2aAcceptInbound = true
        state.syncA2AInbox(config: config)
        let reopened = TestClock.deadline(10)
        while deletesAtFirstGet.value["Bearer t3"] == nil, TestClock.now() < reopened { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect((deletesAtFirstGet.value["Bearer t3"] ?? 0) >= 2, "the third inbox opened only after the second's sign-off: \(deletesAtFirstGet.value)")
        // The old close's stop() runs after its sign-off and must not cancel the new inbox's status-file timer, or a
        // quiet, healthy inbox reads stale (dev-3's #1745 review).
        #expect(state.a2aStatusFile?.isTicking == true, "the reopened inbox's status file is still on its timer")
        state.closeA2AInbox(signOff: false)

        // Rapid on, off, on, off, on with no awaits between: a close racing a deferred start must not leave an earlier
        // inbox running, orphaned with nobody holding it (dev-1, dev-2). Only the last stays open.
        let factory = state.makeA2AInbox
        let all = A2AInboxTests.Box<[A2AInbox]>([])
        state.makeA2AInbox = { s in let inbox = try factory(s); all.mutate { $0.append(inbox) }; return inbox }
        for on in [true, false, true, false, true] {
            config.a2aAcceptInbound = on
            state.syncA2AInbox(config: config)
        }
        let settled = TestClock.deadline(10)
        while all.value.last?.isRunning != true, TestClock.now() < settled { try await Task.sleep(nanoseconds: 20_000_000) }
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(all.value.count == 3)
        #expect(all.value.dropLast().allSatisfy { !$0.isRunning }, "no earlier inbox is left running")
        #expect(all.value.last?.isRunning == true && state.a2aInbox === all.value.last)
        // That row can't force the bad interleaving (the main actor runs those tasks in order in practice), so the guard
        // is pinned directly: a start for an inbox that's no longer current does nothing (dev-1, dev-2).
        let stale = try factory(state)
        state.startA2AInboxIfCurrent(stale)
        #expect(!stale.isRunning, "a stale inbox isn't started")
        state.closeA2AInbox(signOff: false)
        state.makeA2AInbox = factory

        state.makeA2AInbox = { _ in throw A2AError.notConfigured("gateway URL") }
        config.a2aAcceptInbound = true
        state.syncA2AInbox(config: config)
        #expect(state.a2aInbox == nil)
        #expect(state.a2aInboxStatus == .failed(A2AError.notConfigured("gateway URL").errorDescription ?? ""))
    }

    @Test("turning the inbox off answers the running task canceled before the sign-off, so the gateway's disconnect isn't all the peer hears (B2b-2, fork 3a)")
    func toggleOffCancelsFirst() async throws {
        let state = try appState()
        let (config, cleanup) = self.config(); defer { cleanup() }
        let calls = A2AInboxTests.Box<[String]>([])
        let scoped = MockURLProtocol.scopedSession { request in
            calls.mutate { $0.append("\(request.httpMethod ?? "") \(request.url?.path ?? "")") }
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!,
                    Data(": connected\n\n".utf8))
        }
        defer { scoped.remove() }
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("iris-a2a-wiring-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        state.makeA2AInbox = { _ in
            A2AInbox(transport: A2ATransport(baseURL: URL(string: "https://gateway.test")!, bearerToken: "t", session: scoped.session),
                     principal: "iris-dev", signingKey: { IrisSigningKey() }, registry: PeerKeyRegistry(paths: IrisPaths(root: root)),
                     seenSet: CallSeenSet(), pause: { _ in try await Task.sleep(nanoseconds: 20_000_000) }, onTask: { _, _ in })
        }
        config.a2aAcceptInbound = true
        state.syncA2AInbox(config: config)
        let runner = try #require(state.a2aTaskRunner)
        runner.limits.pollSeconds = 3600
        // A task that's "running": no engine needed for this row, only the runner's own record of it.
        let conversation = state.createNewConversation(a2aPeer: "rune", title: "A2A task from rune", select: false)
        runner.startTask = { _, _, _, _ in .started(conversation) }
        let message = A2AMessage(messageId: "msg-1", taskId: "rune--0123456789ab", parts: [.text("go")],
                                 metadata: .init(deadline: A2AInbox.rfc3339(Date().addingTimeInterval(600))))
        let envelope = A2AEnvelope(envelopeId: "env-1", taskId: "rune--0123456789ab", ts: A2AInbox.rfc3339(Date()),
                                   from: .init(profile: "rune"), to: .init(profile: "iris-dev"), payload: .message(message))
        await runner.accept(A2AInbox.Held(peer: "rune", envelope: envelope, message: message),
                            route: .init(taskId: "rune--0123456789ab", envelopeId: "env-1", correlationId: nil, contextId: nil))
        #expect(runner.runningTaskId == "rune--0123456789ab")

        config.a2aAcceptInbound = false
        state.syncA2AInbox(config: config)
        let deadline = TestClock.deadline(10)
        while !calls.value.contains("DELETE /v1/agents/iris/inbox"), TestClock.now() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        let events = calls.value.indices.filter { calls.value[$0] == "POST /v1/agents/iris/tasks/rune--0123456789ab/events" }
        let delete = try #require(calls.value.firstIndex(of: "DELETE /v1/agents/iris/inbox"))
        #expect(events.count == 2, "working, then canceled: \(calls.value)")
        #expect(events.allSatisfy { $0 < delete }, "both before the sign-off")
        #expect(runner.runningTaskId == nil)
    }

    @Test("once turned off and signed off, the inbox and its runner are freed: neither keeps the other alive (#1578)")
    func closeFreesInboxAndRunner() async throws {
        let state = try appState()
        let (config, cleanup) = self.config(); defer { cleanup() }
        let calls = A2AInboxTests.Box<[String]>([])
        let scoped = MockURLProtocol.scopedSession { request in
            calls.mutate { $0.append("\(request.httpMethod ?? "") \(request.url?.path ?? "")") }
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!,
                    Data(": connected\n\n".utf8))
        }
        defer { scoped.remove() }
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("iris-a2a-wiring-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        state.makeA2AInbox = { _ in
            A2AInbox(transport: A2ATransport(baseURL: URL(string: "https://gateway.test")!, bearerToken: "t", session: scoped.session),
                     principal: "iris-dev", signingKey: { IrisSigningKey() }, registry: PeerKeyRegistry(paths: IrisPaths(root: root)),
                     seenSet: CallSeenSet(), pause: { _ in try await Task.sleep(nanoseconds: 20_000_000) }, onTask: { _, _ in })
        }
        config.a2aAcceptInbound = true
        state.syncA2AInbox(config: config)
        weak let inbox = state.a2aInbox
        weak let runner = state.a2aTaskRunner
        #expect(inbox != nil && runner != nil)
        var deadline = TestClock.deadline(10)
        while !calls.value.contains("GET /v1/agents/iris/inbox"), TestClock.now() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }

        config.a2aAcceptInbound = false
        state.syncA2AInbox(config: config)
        deadline = TestClock.deadline(10)
        while inbox != nil || runner != nil, TestClock.now() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect(calls.value.contains("DELETE /v1/agents/iris/inbox"))
        #expect(inbox == nil, "the inbox outlived its close")
        #expect(runner == nil, "the runner outlived its close")
    }
}

/// #931 B1: who can open the inbox. A scan of the sources, off the main actor.
@Suite("only the app shell and Settings open Iris's A2A inbox (#931 B1)")
struct A2AInboxReachTests {
    private static let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Sources/IrisKit")

    /// The source files where `pattern` (a regular expression) matches, by name.
    private static func files(matching pattern: String) throws -> [String] {
        let enumerator = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)
        var hits: [String] = []
        while let url = enumerator?.nextObject() as? URL {
            guard url.pathExtension == "swift", let text = try? String(contentsOf: url, encoding: .utf8),
                  text.range(of: pattern, options: .regularExpression) != nil else { continue }
            hits.append(url.lastPathComponent)
        }
        return hits.sorted()
    }

    @Test("the inbox is made only in AppState, and opened only at launch, by Settings' toggle and on wake; no tool reaches it")
    func onlyTheShell() throws {
        // Whole names only: `syncA2AInbox(` isn't a construction, nor a raw-value line a setting.
        #expect(try Self.files(matching: #"(?<![A-Za-z0-9_])A2AInbox\("#) == ["AppState.swift"], "constructed only by liveA2AInbox")
        #expect(try Self.files(matching: #"(?<![A-Za-z0-9_])syncA2AInbox\("#) == ["AppState.swift", "LaunchGate+App.swift", "SettingsView.swift"])
        #expect(try Self.files(matching: #"\.a2aAcceptInbound = "#) == ["A2AGatewaySection.swift", "ConfigManager.swift"], "set by Settings' toggle and the load")
        for file in ["ToolExecutor.swift", "iris.swift", "SubagentManager.swift", "MCPProviderServer.swift"] {
            let text = (try? String(contentsOf: Self.sources.appendingPathComponent(file), encoding: .utf8)) ?? ""
            #expect(!text.contains("A2AInbox") && !text.contains("a2aAcceptInbound"), "\(file)")
        }
    }
}
