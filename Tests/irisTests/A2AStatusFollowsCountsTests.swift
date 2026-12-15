import Foundation
import Testing
@testable import IrisKit

/// #1747: the app's status file follows each delivery decision and each final state at once, not at its next 30 s tick,
/// so `iris --a2a-status` read right after a task shows it. A local fake gateway only, never the live one.
@MainActor
@Suite("A2A status file follows deliveries and answers (#1747)", .timeLimit(.minutes(1)))
struct A2AStatusFollowsCountsTests {
    private func snapshot(at url: URL) -> A2AStats.Snapshot? {
        guard let data = FileManager.default.contents(atPath: url.path),
              let contents = try? A2AStatusFile.decoder().decode(A2AStatusFile.Contents.self, from: data) else { return nil }
        return contents.stats
    }

    /// Polls until `done`, failing the test at 5 s, well inside the writer's 30 s tick.
    private func waitFor(_ done: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let deadline = TestClock.deadline(5)
        var happened = done()
        while !happened, TestClock.now() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
            happened = done()
        }
        if !happened { Issue.record("waited 5 s and it never happened", sourceLocation: sourceLocation) }
    }

    @Test("a held delivery and its final state each reach the status file before any tick; nothing else writes it meanwhile")
    func deliveryAndAnswerWriteAtOnce() async throws {
        let state = AppState(store: try ConversationStore.inMemory(), tier2Provisioning: .provisioned, tier3Provisioning: .provisioned,
                             createIfEmpty: false, emitLaunchNotices: false)
        let name = "iris-a2a-counts-\(UUID().uuidString)"
        let store = UserDefaults(suiteName: name)!
        defer {
            store.removePersistentDomain(forName: name)
            IrisDefaults.removeSuiteFile(named: name, in: IrisDefaults.preferencesDirectory)
        }
        let config = ConfigManager(store: store, guardedSecrets: KeychainManager(serviceSuffix: ".test-\(UUID().uuidString)", inMemory: true))
        let gets = A2AInboxTests.Box(0)
        // The stream opens and ends once; the inbox's next try waits an hour, so no state change writes the file after.
        let scoped = MockURLProtocol.scopedSession { request in
            if request.httpMethod == "GET" { gets.mutate { $0 += 1 } }
            let type = request.httpMethod == "GET" ? "text/event-stream" : "application/json"
            let body = request.httpMethod == "GET" ? ": connected\n\n" : #"{"ok":true}"#
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": type])!, Data(body.utf8))
        }
        defer { scoped.remove() }
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("iris-a2a-counts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        state.a2aPaths = IrisPaths(root: root)
        state.makeA2AInbox = { _ in
            A2AInbox(transport: A2ATransport(baseURL: URL(string: "https://gateway.test")!, bearerToken: "t", session: scoped.session),
                     principal: "iris-dev", signingKey: { IrisSigningKey() }, registry: PeerKeyRegistry(paths: IrisPaths(root: root)),
                     seenSet: CallSeenSet(), pause: { _ in try await Task.sleep(nanoseconds: 3_600_000_000_000) }, onTask: { _, _ in })
        }
        config.a2aAcceptInbound = true
        state.syncA2AInbox(config: config)
        defer { config.a2aAcceptInbound = false; state.syncA2AInbox(config: config) }
        let inbox = try #require(state.a2aInbox)
        let runner = try #require(state.a2aTaskRunner)
        runner.limits.pollSeconds = 3600
        // A task that's "running": no engine needed, only the runner's own record of it.
        let conversation = state.createNewConversation(a2aPeer: "rune", title: "A2A task from rune", select: false)
        runner.startTask = { _, _, _, _ in .started(conversation) }

        let file = state.a2aPaths.a2aStatusFile
        try await waitFor { gets.value == 1 && snapshot(at: file) != nil }
        // Past the open and the stream's end, then the control: with nothing decided or answered, nothing writes it.
        try await Task.sleep(nanoseconds: 300_000_000)
        try FileManager.default.removeItem(at: file)
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(snapshot(at: file) == nil, "written with nothing decided or answered: the check below would prove nothing")

        let route = A2AInbox.Route(taskId: "rune--0123456789ab", envelopeId: "env-1", correlationId: nil, contextId: nil)
        let message = A2AMessage(messageId: "msg-1", taskId: route.taskId, parts: [.text("go")],
                                 metadata: .init(deadline: A2AInbox.rfc3339(Date().addingTimeInterval(600))))
        let envelope = A2AEnvelope(envelopeId: "env-1", taskId: route.taskId, ts: A2AInbox.rfc3339(Date()),
                                   from: .init(profile: "rune"), to: .init(profile: "iris-dev"), payload: .message(message))
        await inbox.act(on: .held(A2AInbox.Held(peer: "rune", envelope: envelope, message: message), route))?.value
        try await waitFor { snapshot(at: file)?.tasksDelivered == 1 }
        // Running, not refused: a refusal's final state would write the file too, and hide a delivery that didn't.
        #expect(runner.runningTaskId == route.taskId)
        #expect(snapshot(at: file)?.finalStates.isEmpty == true)

        try FileManager.default.removeItem(at: file)
        #expect(await inbox.post(route, state: "completed", text: "done", final: true) == .posted)
        try await waitFor { snapshot(at: file)?.finalStates["completed"] == 1 }
    }
}
