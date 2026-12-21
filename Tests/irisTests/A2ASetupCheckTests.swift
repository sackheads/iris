import Foundation
import Testing
@testable import IrisKit

/// #1749: the two setup mistakes from the #1729 live check are named in Settings and `iris --a2a-status`: a second app
/// holding this principal's inbox, and a token whose principal isn't the one Iris signs as. Detection and wording only;
/// against a local fake gateway, never the live one.
@Suite("A2A setup mistakes are named (#1749)", .timeLimit(.minutes(1)))
struct A2ASetupCheckTests {
    private struct World {
        let root: URL
        let iris = IrisSigningKey()
        let peer = IrisSigningKey()
        let registry: PeerKeyRegistry
        init() throws {
            root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("iris-a2a-setup-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            registry = PeerKeyRegistry(paths: IrisPaths(root: root))
            try registry.enroll(RegisteredKey(profile: "clomp", keyId: "clomp", publicKey: peer.publicKeyWireString))
        }
        func done() { try? FileManager.default.removeItem(at: root) }

        func inbox(session: URLSession = URLSession(configuration: .ephemeral)) -> A2AInbox {
            A2AInbox(transport: A2ATransport(baseURL: URL(string: "https://gateway.test")!, bearerToken: "t", session: session),
                     principal: "iris-dev", signingKey: { [iris] in iris }, registry: registry, seenSet: CallSeenSet(),
                     pause: { _ in try await Task.sleep(nanoseconds: 20_000_000) })
        }
    }

    /// A peer's task to Iris, signed by `key` as clomp.
    private static func delivery(_ key: IrisSigningKey, to: String = "iris-dev",
                                 envelopeId: String = "env-\(UUID().uuidString.lowercased())") throws -> String {
        let taskId = "clomp--0123456789abcdef"
        let envelope = A2AEnvelope(envelopeId: envelopeId, correlationId: "corr-1", taskId: taskId, contextId: "ctx-1",
                                   ts: A2AInbox.rfc3339(Date()), from: .init(session: "clomp", profile: "clomp"), to: .init(profile: to),
                                   payload: .message(A2AMessage(messageId: "msg-1", taskId: taskId, parts: [.text("hello")],
                                                                metadata: .init(deadline: A2AInbox.rfc3339(Date().addingTimeInterval(300))))))
        let parts = PeerSigner(key: key).sign(envelopeBytes: try envelope.signedBytes(), principal: "clomp", keyId: nil)
        return String(decoding: try A2AWireFrame.bytes(for: parts), as: UTF8.self)
    }

    /// A gateway that answers every inbox GET with `inbox` and every POST 200.
    private static func gateway(inbox: @escaping @Sendable () -> (Int, String)) -> (session: URLSession, remove: () -> Void) {
        MockURLProtocol.scopedSession { request in
            func reply(_ status: Int, _ type: String, _ body: String) -> (HTTPURLResponse, Data) {
                (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": type])!, Data(body.utf8))
            }
            guard request.httpMethod == "GET" else { return reply(200, "application/json", #"{"ok":true}"#) }
            let (status, body) = inbox()
            return reply(status, status == 200 ? "text/event-stream" : "application/json", body)
        }
    }

    /// One delivery through `handle`, its follow-up (the ack, any answer) awaited within a bound.
    private func deliver(_ inbox: A2AInbox, _ frame: String) async throws {
        if let followUp = await inbox.handle(frame) { _ = try await value(of: followUp, within: 10) }
    }

    /// Fails the test at its bound: a wait that ran out would otherwise let the expectations after it pass vacuously.
    private func waitFor(_ done: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let deadline = TestClock.deadline(10)
        var happened = done()
        while !happened, TestClock.now() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
            happened = done()
        }
        if !happened { Issue.record("waited 10 s and it never happened", sourceLocation: sourceLocation) }
    }

    // MARK: A second holder

    @Test("a steady run of short clean closes is the second-holder signature, worded for either app's window")
    func steadyRun() {
        #expect(A2ASetupCheck.secondHolder(closes: [15, 16, 15, 15], healthy: 60, floor: 5, principal: "iris-dev")
                == "Another app may be holding iris-dev's inbox: the gateway closed this one 4 times in a row, each about 15 s after it opened. Only one app can hold it: turn off Accept tasks from peers in whichever one shouldn't receive iris-dev's tasks.")
        #expect(A2ASetupCheck.secondHolder(closes: [40, 3, 15, 16, 15, 15], healthy: 60, floor: 5, principal: "iris-dev") != nil, "the last four decide")
    }

    /// The planner's #1749 ask: the floor and the band rest on the cadence measured on 12-14 (15-16 s, two apps at the
    /// same version), which is the last reconnect wait. A change to the backoff that moves it out of them fails here.
    @Test("two holders' steady cadence, the last reconnect wait plus a connect, makes the signature; the ramp before it doesn't")
    func tiedToTheBackoff() {
        let limits = A2AInbox.Limits()
        let steady = limits.backoffSeconds.last!
        #expect(steady >= limits.secondHolderMinSeconds && steady + 1 < limits.healthySeconds)
        #expect(A2ASetupCheck.secondHolder(closes: [steady, steady + 1, steady, steady + 1], healthy: limits.healthySeconds,
                                           floor: limits.secondHolderMinSeconds, principal: "iris-dev") != nil)
        #expect(A2ASetupCheck.secondHolder(closes: limits.backoffSeconds, healthy: limits.healthySeconds,
                                           floor: limits.secondHolderMinSeconds, principal: "iris-dev") == nil, "the ramp up to it is irregular")
    }

    @Test("a single close, too few, irregular, long, instant or spread-out closes stay quiet", arguments: [
        [15.0], [15, 16, 15], [5, 30, 12, 50], [15, 15, 15, 19], [61, 61, 61, 61], [0.1, 0.1, 0.1, 0.1], [4, 5, 5, 5], [15, 15, 15, 60],
    ])
    func quiet(_ closes: [Double]) {
        #expect(A2ASetupCheck.secondHolder(closes: closes, healthy: 60, floor: 5, principal: "iris-dev") == nil)
    }

    /// The minder's #1758 review: a break restarts the count but leaves the note up, so a blip between two holders doesn't
    /// look like the problem going away; only a healthy connection clears it.
    @Test("a close with an error, a watchdog drop or an unroutable delivery restarts the count; only a healthy close clears the note")
    func runBreaks() throws {
        let w = try World(); defer { w.done() }
        let inbox = w.inbox()
        for _ in 0..<4 { inbox.noteClose(lasted: 15, unroutable: false) }
        #expect(inbox.stats.snapshot.secondHolder != nil)
        inbox.noteClose(lasted: nil, unroutable: false)
        #expect(inbox.stats.snapshot.secondHolder != nil, "a blip between two holders leaves the note up")
        inbox.noteClose(lasted: 15, unroutable: true)
        #expect(inbox.stats.snapshot.secondHolder != nil, "so does an unroutable delivery")
        inbox.noteClose(lasted: 60, unroutable: false)
        #expect(inbox.stats.snapshot.secondHolder == nil, "a healthy connection ends it")

        for lasted in [15.0, 15, nil, 15, 15] { inbox.noteClose(lasted: lasted, unroutable: false) }
        #expect(inbox.stats.snapshot.secondHolder == nil, "closes with an error among them never raise it")

        let fresh = w.inbox()
        for _ in 0..<3 { fresh.noteClose(lasted: 15, unroutable: false) }
        fresh.noteClose(lasted: 15, unroutable: true)
        #expect(fresh.stats.snapshot.secondHolder == nil, "the gateway signing Iris off for an unroutable delivery isn't a second holder")
        for _ in 0..<3 { fresh.noteClose(lasted: 15, unroutable: false) }
        #expect(fresh.stats.snapshot.secondHolder == nil, "the count starts again after the break")
        fresh.noteClose(lasted: 15, unroutable: false)
        #expect(fresh.stats.snapshot.secondHolder != nil)
    }

    @Test("a connection open as long as a healthy one clears the note, and the run starts over")
    func healthyClears() throws {
        let w = try World(); defer { w.done() }
        let inbox = w.inbox()
        for _ in 0..<4 { inbox.noteClose(lasted: 15, unroutable: false) }
        inbox.noteOpen(for: 59)
        #expect(inbox.stats.snapshot.secondHolder != nil, "not yet a healthy connection")
        inbox.noteOpen(for: 60)
        #expect(inbox.stats.snapshot.secondHolder == nil)
        for _ in 0..<3 { inbox.noteClose(lasted: 15, unroutable: false) }
        #expect(inbox.stats.snapshot.secondHolder == nil, "the closes before the healthy connection no longer count")
    }

    /// An inbox stream that stays open: it answers the GET with a stream and its first line, then sends a line each time
    /// the test pushes one, and never finishes. Every POST (the heartbeat) gets 200.
    final class HeldOpen: URLProtocol, @unchecked Sendable {
        private static let lock = NSLock()
        nonisolated(unsafe) private static var streams: [String: HeldOpen] = [:]
        static let header = "X-Iris-Held-Scope"

        static func session() -> (session: URLSession, scope: String, remove: () -> Void) {
            let scope = UUID().uuidString
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [HeldOpen.self]
            config.httpAdditionalHeaders = [header: scope]
            return (URLSession(configuration: config), scope, { _ = lock.withLock { streams.removeValue(forKey: scope) } })
        }

        /// Sends `line` on the scope's open stream; false while none is open.
        static func push(_ line: String, scope: String) -> Bool {
            guard let stream = lock.withLock({ streams[scope] }) else { return false }
            stream.client?.urlProtocol(stream, didLoad: Data(line.utf8))
            return true
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}

        override func startLoading() {
            guard request.httpMethod == "GET" else {
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data(#"{"ok":true}"#.utf8))
                client?.urlProtocolDidFinishLoading(self)
                return
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(": connected\n\n".utf8))
            if let scope = request.value(forHTTPHeaderField: Self.header) { Self.lock.withLock { Self.streams[scope] = self } }
        }
    }

    /// The overseer's ask for M9: the clearing that happens while the connection is still open, through the run loop, on
    /// an injected clock, so the minute passes in a moment.
    @Test("through the run loop: a connection still open after a healthy minute clears the note")
    func healthyClearsWhileOpen() async throws {
        let w = try World(); defer { w.done() }
        let held = HeldOpen.session(); defer { held.remove() }
        let now = Box(0.0)
        let inbox = w.inbox(session: held.session)
        inbox.clock = UptimeClock { now.value }
        inbox.limits.idleSeconds = 1_000_000
        inbox.start()
        try await waitFor { inbox.stats.snapshot.state == "open" }
        // After the run started, which clears any earlier inbox's note.
        for _ in 0..<4 { inbox.noteClose(lasted: 15, unroutable: false) }
        #expect(inbox.stats.snapshot.secondHolder != nil)

        now.value = 59
        try await waitFor { HeldOpen.push(": keepalive\n\n", scope: held.scope) }
        try await waitFor { inbox.stats.snapshot.linesThisConnection >= 2 }
        #expect(inbox.stats.snapshot.secondHolder != nil, "59 s isn't a healthy connection yet")

        now.value = 60
        #expect(HeldOpen.push(": keepalive\n\n", scope: held.scope))
        try await waitFor { inbox.stats.snapshot.secondHolder == nil }
        #expect(inbox.stats.snapshot.state == "open", "cleared while the stream is still open, not by its end")
        await inbox.stop(signOff: false)
    }

    final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: T
        init(_ value: T) { stored = value }
        var value: T {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }

    @Test("through the run loop: clean closes name a second holder; error drops never do")
    func throughTheLoop() async throws {
        let w = try World(); defer { w.done() }
        // The fake gateway closes each stream as soon as it opens, so the floor comes off for this test.
        let closing = Self.gateway { (200, ": connected\n\n: keepalive\n\n") }; defer { closing.remove() }
        let inbox = w.inbox(session: closing.session)
        inbox.limits.backoffSeconds = [0]
        inbox.limits.secondHolderMinSeconds = 0
        inbox.start()
        try await waitFor { inbox.stats.snapshot.secondHolder != nil }
        await inbox.stop(signOff: false)
        let lines = A2AStats.lines(inbox.stats.snapshot)
        #expect(lines.first?.hasPrefix("Setup: Another app may be holding iris-dev's inbox") == true, "\(lines)")

        let failing = Self.gateway { (500, #"{"error":"boom"}"#) }; defer { failing.remove() }
        let other = w.inbox(session: failing.session)
        other.limits.backoffSeconds = [0]
        other.limits.secondHolderMinSeconds = 0
        other.start()
        try await waitFor { other.stats.snapshot.reconnects >= 6 }
        await other.stop(signOff: false)
        #expect(other.stats.snapshot.secondHolder == nil, "an HTTP error each time is no clean close")
    }

    // MARK: A token for another principal

    @Test("recipient_mismatch on consecutive deliveries names both principals; one alone, or an interrupted run, doesn't")
    func recipientMismatch() async throws {
        let w = try World(); defer { w.done() }
        let gateway = Self.gateway { (200, "") }; defer { gateway.remove() }
        let inbox = w.inbox(session: gateway.session)
        try await deliver(inbox, try Self.delivery(w.peer, to: "iris"))
        #expect(inbox.stats.snapshot.principalMismatch == nil, "one misaddressed delivery is a routine refusal")
        try await deliver(inbox, try Self.delivery(IrisSigningKey()))
        try await deliver(inbox, try Self.delivery(w.peer, to: "iris"))
        #expect(inbox.stats.snapshot.principalMismatch == nil, "another refusal between them breaks the run")
        try await deliver(inbox, try Self.delivery(w.peer, to: "iris"))
        #expect(inbox.stats.snapshot.principalMismatch
                == "Deliveries to this inbox are addressed to iris, but this Iris signs as iris-dev, so each is refused (recipient_mismatch). The gateway token is probably iris's: use the gateway token issued for iris-dev, or a Principal that matches the token, which every peer then has to add again.")
        #expect(A2AStats.setupLines(inbox.stats.snapshot).count == 1)

        try await deliver(inbox, try Self.delivery(w.peer))
        #expect(inbox.stats.snapshot.principalMismatch == nil, "a verified delivery shows the setup is right")
    }

    @Test("an addressee that isn't a principal name is never shown")
    func oddAddressee() {
        let note = A2ASetupCheck.recipientMismatch(addressedTo: "Iris Dev\u{202E}", principal: "iris-dev")
        #expect(note.contains("addressed to another principal") && note.contains("isn't iris-dev's") && !note.contains("\u{202E}"))
    }

    @Test("a 403 naming a principal stops the inbox with the setup error; other refusals keep their own words")
    func forbidden() async throws {
        let message = "forbidden: token is not authorized for /v1/agents/iris/*"
        #expect(A2ASetupCheck.forbidden(A2AError.http(status: 403, message: message), principal: "iris-dev")
                == "The gateway refused this token for this inbox (HTTP 403: \(message)). This Iris signs as iris-dev, and the token is for another principal or has no inbox rights for iris-dev: use a gateway token issued for iris-dev with inbox rights, or a Principal that matches the token, which every peer then has to add again.")
        // Not romar's body: a near spelling gets no note rather than the wrong one (#1809).
        #expect(A2ASetupCheck.forbidden(A2AError.http(status: 403, message: "token is not authorized for /v1/agents/iris"), principal: "iris-dev") == nil)
        // The gateway's other 403s that mention a principal, for which the token advice is wrong (the minder).
        #expect(A2ASetupCheck.forbidden(A2AError.http(status: 403, message: "executor principals are not gateway-managed"), principal: "iris-dev") == nil)
        #expect(A2ASetupCheck.forbidden(A2AError.http(status: 403, message: "taskId does not belong to principal iris"), principal: "iris-dev") == nil)
        #expect(A2ASetupCheck.forbidden(A2AError.http(status: 403, message: "forbidden: missing read scope for clomp"), principal: "iris-dev") == nil)
        #expect(A2ASetupCheck.forbidden(A2AError.http(status: 401, message: "unauthorized: /v1/agents/iris"), principal: "iris-dev") == nil)

        let w = try World(); defer { w.done() }
        let gateway = Self.gateway { (403, #"{"error":"\#(message)"}"#) }; defer { gateway.remove() }
        let inbox = w.inbox(session: gateway.session)
        inbox.start()
        try await waitFor { inbox.stats.snapshot.state == "failed" }
        let s = inbox.stats.snapshot
        #expect(s.principalMismatch?.hasPrefix("The gateway refused this token for this inbox (HTTP 403") == true, "\(s)")
        #expect(s.lastError == s.principalMismatch, "the stopped inbox says the same")
        await inbox.stop(signOff: false)
    }

    /// #1809: the two bodies, quoted from romar's `gateway/server/iris_relay.go` (b0b7d158), so a romar rewording fails
    /// here instead of falling through to no note:
    ///   writeHTTPError(w, http.StatusForbidden, "principal not provisioned for an inbox")
    ///   writeHTTPError(w, http.StatusForbidden, "forbidden: token is not authorized for /v1/agents/"+principal+"/*")
    @Test("the matched 403 bodies are romar's, word for word")
    func romarBodies() {
        #expect(A2ASetupCheck.notProvisionedBody == "principal not provisioned for an inbox")
        #expect(A2ASetupCheck.notAuthorizedPrefix + "iris-dev" + "/*" == "forbidden: token is not authorized for /v1/agents/iris-dev/*")
    }

    @Test("a principal with no inbox at the gateway is told how to get one or to turn Accept tasks from peers off, not to change its token")
    func notProvisioned() async throws {
        let message = "principal not provisioned for an inbox"
        let note = A2ASetupCheck.forbidden(A2AError.http(status: 403, message: message), principal: "iris-dev")
        #expect(note == "The gateway has no inbox for iris-dev (HTTP 403: principal not provisioned for an inbox), so this Iris can't accept tasks from peers there. To accept them, ask the gateway's operator to provision an inbox for iris-dev, then turn Accept tasks from peers off and on to retry. If you don't want an inbox, turn Accept tasks from peers off; asks still go out.")
        #expect(note?.contains("token") == false)
        #expect(A2ASetupCheck.forbidden(A2AError.http(status: 401, message: message), principal: "iris-dev") == nil)

        let w = try World(); defer { w.done() }
        let gateway = Self.gateway { (403, #"{"error":"\#(message)"}"#) }; defer { gateway.remove() }
        let inbox = w.inbox(session: gateway.session)
        inbox.start()
        try await waitFor { inbox.stats.snapshot.state == "failed" }
        let s = inbox.stats.snapshot
        #expect(s.principalMismatch == note, "\(s)")
        #expect(s.lastError == note, "the stopped inbox says the same")
        await inbox.stop(signOff: false)
    }

    /// dev-2's #1758 review: Settings hands every inbox the same stats, so a note from an earlier inbox (a 403 the owner
    /// has since fixed) must not stay on the next one that opens fine.
    @Test("a new inbox's run starts with no note from an earlier inbox on the same stats")
    func notesDontOutliveTheirInbox() async throws {
        let w = try World(); defer { w.done() }
        let shared = A2AStats()
        let refusing = Self.gateway { (403, #"{"error":"forbidden: token is not authorized for /v1/agents/iris/*"}"#) }
        defer { refusing.remove() }
        let first = w.inbox(session: refusing.session)
        first.stats = shared
        first.start()
        try await waitFor { shared.snapshot.state == "failed" }
        await first.stop(signOff: false)
        shared.update { $0.secondHolder = "a note from before" }
        #expect(shared.snapshot.principalMismatch != nil)

        let fixed = HeldOpen.session(); defer { fixed.remove() }
        let second = w.inbox(session: fixed.session)
        second.stats = shared
        second.start()
        try await waitFor { shared.snapshot.state == "open" }
        #expect(shared.snapshot.principalMismatch == nil && shared.snapshot.secondHolder == nil, "\(shared.snapshot)")
        await second.stop(signOff: false)
    }

    // MARK: The status file

    @Test("a status file written before #1749 still reads, and the CLI puts a setup line first")
    func statusFile() throws {
        var contents = A2AStatusFile.Contents(pid: 1, updatedAt: Date(timeIntervalSince1970: 1_800_000_000), stats: .init())
        var json = try JSONSerialization.jsonObject(with: A2AStatusFile.encoder().encode(contents)) as! [String: Any]
        var stats = json["stats"] as! [String: Any]
        #expect(stats["secondHolder"] == nil && stats["principalMismatch"] == nil, "nil isn't written")
        stats.removeValue(forKey: "secondHolder")
        json["stats"] = stats
        let old = try A2AStatusFile.decoder().decode(A2AStatusFile.Contents.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(old.stats.secondHolder == nil && old.stats.principalMismatch == nil)

        contents.stats.secondHolder = "Another app may be holding this principal's inbox."
        let rendered = A2AStatusCLI.render(contents).split(separator: "\n")
        #expect(rendered.count > 1 && rendered[1] == "Setup: Another app may be holding this principal's inbox.", "\(rendered)")
    }
}
