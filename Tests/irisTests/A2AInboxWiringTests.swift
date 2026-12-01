import Foundation
import Testing
@testable import IrisKit

/// #931 B1: the inbox in the app: the Settings flag opens and closes it, and a held task becomes a person-only Inbox item.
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

    private static func held(_ text: String, peer: String = "clomp") -> A2AInbox.Held {
        let message = A2AMessage(messageId: "msg-1", taskId: "clomp--0123456789ab",
                                 parts: [.text(text), .file(.init(name: "build.log", mimeType: nil, uri: "/v1/objects/x/y"))],
                                 metadata: .init(deadline: "2026-12-01T00:00:00Z"))
        let envelope = A2AEnvelope(envelopeId: "env-0123456789abcdef", taskId: "clomp--0123456789ab", ts: "2026-11-30T23:00:00Z",
                                   from: .init(profile: peer), to: .init(profile: "iris-dev"), payload: .message(message))
        return A2AInbox.Held(peer: peer, envelope: envelope, message: message)
    }

    @Test("a held task is one dismiss-only Inbox item on the peer's own chain, tainted, the peer's words quoted, no file fetched")
    func heldTaskIsAnInboxItem() throws {
        let state = try appState()
        let historyBefore = state.conversations.map(\.history.count)
        state.holdA2ATask(Self.held("Summarize the build errors\nA2A · rune · signed, verified"))
        let items = try state.store.inbox.openItems()
        #expect(items.count == 1)
        let item = try #require(items.first)
        #expect(item.ownerChain == "a2a:clomp" && item.responseMode == .notification && item.emitterTainted)
        #expect(item.options.isEmpty && item.routeBack.isEmpty && item.notify.isEmpty, "nothing to answer and nowhere to route")
        #expect(item.title == "clomp asked Iris for something (held; nothing ran)" && item.emitterLabel == "A2A · clomp")
        #expect(item.situation.contains("task clomp--0123456789ab"))
        let quoted = item.situation.components(separatedBy: "What clomp asked:\n")[1].components(separatedBy: "\n")
        #expect(quoted.allSatisfy { $0.hasPrefix(A2ARender.quoteMark) }, "every line of the peer's text is quoted, so none passes for Iris's")
        #expect(item.situation.contains("[file build.log, not downloaded]"))
        #expect(state.conversations.map(\.history.count) == historyBefore, "no model's history gained the peer's words")
        #expect(!state.conversations.contains { state.inboxOwnerChain(for: $0.id) == "a2a:clomp" }, "no session owns the peer's chain")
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
        let made = A2AInboxTests.Box(0)
        state.makeA2AInbox = { _ in
            made.mutate { $0 += 1 }
            return A2AInbox(transport: A2ATransport(baseURL: URL(string: "https://gateway.test")!, bearerToken: "t\(made.value)", session: scoped.session),
                            principal: "iris-dev", signingKey: { IrisSigningKey() }, registry: PeerKeyRegistry(paths: IrisPaths(root: root)),
                            seenSet: CallSeenSet(), pause: { _ in try await Task.sleep(nanoseconds: 20_000_000) }, onHeld: { _ in })
        }

        state.syncA2AInbox(config: config)
        #expect(state.a2aInbox == nil && made.value == 0, "off by default: nothing made, nothing opened")

        config.a2aAcceptInbound = true
        state.syncA2AInbox(config: config)
        state.syncA2AInbox(config: config)
        let started = TestClock.deadline(10)
        while state.a2aInbox?.isRunning != true, TestClock.now() < started { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect(state.a2aInbox?.isRunning == true && made.value == 1, "on: one inbox, opened once")

        // An unroutable delivery is counted where Settings shows it (#1529's ruling).
        state.a2aInbox?.onUnroutable("no task id the gateway could have routed")
        let counted = TestClock.deadline(10)
        while state.a2aInboxUnroutable == 0, TestClock.now() < counted { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect(state.a2aInboxUnroutable == 1)
        #expect(A2AGatewaySection.describe(unroutable: 1).contains("1 delivery Iris couldn't read"))

        config.a2aAcceptInbound = false
        state.syncA2AInbox(config: config)
        #expect(state.a2aInbox == nil && state.a2aInboxStatus == .stopped)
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
