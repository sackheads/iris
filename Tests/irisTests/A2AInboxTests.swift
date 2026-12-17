import Foundation
import CryptoKit
import Testing
@testable import IrisKit

/// #931 B1: Iris's inbox at the gateway, against a local fake gateway, never the live one. Nothing a peer sends runs.
@Suite("A2A inbox (#931 B1)", .timeLimit(.minutes(1)))
struct A2AInboxTests {
    final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: T
        init(_ value: T) { stored = value }
        var value: T {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
        func mutate(_ change: (inout T) -> Void) { lock.withLock { change(&stored) } }
    }

    private struct World {
        let root: URL
        let iris = IrisSigningKey()
        let peer = IrisSigningKey()
        let registry: PeerKeyRegistry
        init() throws {
            root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("iris-a2a-inbox-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            registry = PeerKeyRegistry(paths: IrisPaths(root: root))
            try registry.enroll(RegisteredKey(profile: "clomp", keyId: "clomp", publicKey: peer.publicKeyWireString))
        }
        func done() { try? FileManager.default.removeItem(at: root) }

        func inbox(session: URLSession = URLSession(configuration: .ephemeral), seen: SeenSetStore = CallSeenSet(),
                   held: Box<[A2AInbox.Held]> = Box([]), routes: Box<[A2AInbox.Route]> = Box([])) -> A2AInbox {
            // A short real pause, so a test whose gateway closes at once doesn't spin on reconnects.
            A2AInbox(transport: A2ATransport(baseURL: URL(string: "https://gateway.test")!, bearerToken: "t", session: session),
                     principal: "iris-dev", signingKey: { [iris] in iris }, registry: registry, seenSet: seen,
                     pause: { _ in try await Task.sleep(nanoseconds: 20_000_000) },
                     onTask: { h, r in held.mutate { $0.append(h) }; routes.mutate { $0.append(r) } })
        }
    }

    /// A peer's task to Iris, signed by `key` as `from`.
    private static func delivery(_ key: IrisSigningKey, from: String = "clomp", to: String = "iris-dev", taskId: String = "clomp--0123456789abcdef",
                                 envelopeId: String = "env-\(UUID().uuidString.lowercased())", text: String = "summarize the build errors",
                                 payload: A2APayload? = nil) throws -> String {
        let deadline = A2AInbox.rfc3339(Date().addingTimeInterval(300))
        let envelope = A2AEnvelope(envelopeId: envelopeId, correlationId: "corr-1", taskId: taskId, contextId: "ctx-1",
                                   ts: A2AInbox.rfc3339(Date()), from: .init(session: from, profile: from), to: .init(profile: to),
                                   payload: payload ?? .message(A2AMessage(messageId: "msg-1", taskId: taskId, parts: [.text(text)],
                                                                           metadata: .init(deadline: deadline))))
        let parts = PeerSigner(key: key).sign(envelopeBytes: try envelope.signedBytes(), principal: from, keyId: nil)
        return String(decoding: try A2AWireFrame.bytes(for: parts), as: UTF8.self)
    }

    // MARK: Deciding one delivery

    @Test("a verified task is held, its replay is a duplicate, and a forged, unsigned or misaddressed one is refused for its reason")
    func decisions() throws {
        let w = try World(); defer { w.done() }
        let inbox = w.inbox()
        let good = try Self.delivery(w.peer, envelopeId: "env-good-0123456789ab")
        guard case .held(let held, _) = inbox.decide(good) else { Issue.record("not held: \(inbox.decide(good))"); return }
        #expect(held.peer == "clomp" && held.message.parts == [.text("summarize the build errors")])
        #expect(inbox.decide(good) == .duplicate(.init(taskId: "clomp--0123456789abcdef", envelopeId: "env-good-0123456789ab",
                                                       correlationId: "corr-1", contextId: "ctx-1")),
                "the seen-set was written by the first decision")

        func refusedReason(_ frame: String) -> String? {
            if case .refused(_, let reason) = inbox.decide(frame) { return reason } else { return nil }
        }
        #expect(refusedReason(try Self.delivery(IrisSigningKey())) == "invalid_signature", "signed with a key the registry doesn't pin")
        #expect(refusedReason(try Self.delivery(w.peer, to: "someone-else")) == "recipient_mismatch")
        let status = A2APayload.statusUpdate(A2AStatusUpdate(taskId: "clomp--0123456789abcdef", status: A2AStatus(state: "completed"), isFinal: true))
        #expect(refusedReason(try Self.delivery(w.peer, payload: status)) == "channel_kind_mismatch", "an event isn't a task")
        let flat = #"{"envelopeId":"env-flat","taskId":"clomp--0123456789abcdef","from":{"profile":"clomp"},"kind":"message","payload":{}}"#
        #expect(refusedReason(flat) == "unsigned or malformed frame", "an unsigned frame is refused, never read as unsigned (F4)")
        if case .unroutable = inbox.decide("not json") {} else { Issue.record("garbage should be unroutable") }
        if case .unroutable = inbox.decide(#"{"envelopeId":"e","taskId":"../x"}"#) {} else { Issue.record("a bad task id can't be acked") }
    }

    @Test("a task id is routable only in the gateway's own grammar (romar ValidSubjectToken: a DNS-1123 label) (dev-2)")
    func taskIdGrammar() {
        func routable(_ taskId: String) -> Bool {
            A2AInbox.route(ofDelivery: Data(#"{"envelopeId":"env-0123456789abcdef","taskId":"\#(taskId)"}"#.utf8)) != nil
        }
        #expect(routable("clomp--a1b2c3d4e5f60718293a4b5c") && routable(String(repeating: "a", count: 63)))
        for bad in [String(repeating: "a", count: 64), "Clomp--abc", "-clomp", "clomp-", "clomp.x", "clomp_x", ""] {
            #expect(!routable(bad), "\(bad)")
        }
    }

    @Test("the task id is the one Go's encoding/json reads: any key equal under Go's folding, the last one winning (dev-2)")
    func goRouting() throws {
        func taskId(_ json: String) -> String? { A2AInbox.route(ofDelivery: Data(json.utf8))?.taskId }
        let env = #""envelopeId":"env-0123456789abcdef""#
        #expect(taskId(#"{"taskId":"y-task",\#(env),"TaskId":"x-task"}"#) == "x-task", "a case variant after the key wins")
        #expect(taskId(#"{"taskId":"y-task",\#(env),"taskId":"x-task"}"#) == "x-task", "a duplicate: the last one")
        #expect(taskId(#"{"taskid":"x-task","ENVELOPEID":"env-0123456789abcdef"}"#) == "x-task", "lowercase alone still routes")
        #expect(taskId("{\"tas\u{212A}Id\":\"x-task\",\(env)}") == "x-task", "the Kelvin sign folds to K, as in Go")
        #expect(taskId("{\"ta\u{17F}kId\":\"x-task\",\(env)}") == "x-task", "the long s folds to S")
        #expect(taskId(#"{"ta\u0073kId":"x-task",\#(env)}"#) == "x-task", "an escaped key is matched unescaped")
        #expect(taskId(#"{"taskId":7,\#(env)}"#) == nil && taskId(#"{"task_id":"x-task",\#(env)}"#) == nil)
        #expect(taskId(#"{"taskId":"x-task",\#(env),"TaskId":null}"#) == "x-task", "a null after it leaves Go's field as it was (dev-1)")
        // A detached frame's outer key is matched the same way, and its inner envelope routes.
        let inner = Data(#"{"TASKID":"x-task",\#(env)}"#.utf8).base64EncodedString()
        #expect(taskId(#"{"identity":{},"EnvelopeBytes":"\#(inner)"}"#) == "x-task")
        #expect(taskId("{\"identity\":{},\"envelopeByte\u{17F}\":\"\(inner)\"}") == "x-task", "the long s in the outer key, too (dev-1)")
        #expect(taskId(#"{"envelopeBytes":"","taskId":"flat-task",\#(env)}"#) == "flat-task", "an empty envelopeBytes is a flat frame, as isDetachedFrame says")
    }

    @Test("what Go accepts, Iris routes: a lone surrogate or invalid UTF-8 anywhere, deep nesting, a base64 with line breaks (#1529 ruling)")
    func goLeniency() throws {
        func taskId(_ bytes: [UInt8]) -> String? { A2AInbox.route(ofDelivery: Data(bytes))?.taskId }
        func taskId(_ json: String) -> String? { taskId(Array(json.utf8)) }
        let env = #""envelopeId":"env-0123456789abcdef""#
        #expect(taskId(#"{"note":"\ud800 alone","taskId":"x-task",\#(env)}"#) == "x-task", "a lone surrogate in a skipped string")
        #expect(taskId(#"{"note":["\udc00"],"taskId":"x-task",\#(env)}"#) == "x-task", "and one inside a skipped value")
        #expect(taskId(#"{"n\ud800te":"x","taskId":"x-task",\#(env)}"#) == "x-task", "and one in a key")
        let invalid = Array(#"{"note":""#.utf8) + [0xFF, 0xC3] + Array(#"","taskId":"x-task",\#(env)}"#.utf8)
        #expect(taskId(invalid) == "x-task", "invalid UTF-8 becomes U+FFFD, as in Go")
        let deep = String(repeating: "[", count: 9_999) + String(repeating: "]", count: 9_999)
        #expect(taskId(#"{"note":\#(deep),"taskId":"x-task",\#(env)}"#) == "x-task", "9,999 levels deep, skipped without recursion")
        let tooDeep = String(repeating: "[", count: 10_001) + String(repeating: "]", count: 10_001)
        #expect(taskId(#"{"note":\#(tooDeep),"taskId":"x-task",\#(env)}"#) == nil, "past Go's limit Go fails too, and the gateway drops it")
        let inner = Data(#"{"taskId":"x-task",\#(env)}"#.utf8).base64EncodedString()
        let wrapped = String(inner.prefix(8)) + "\\r\\n" + String(inner.dropFirst(8))
        #expect(taskId(#"{"identity":{},"envelopeBytes":"\#(wrapped)"}"#) == "x-task", "base64.StdEncoding skips \\r and \\n")
        let spaced = String(inner.prefix(8)) + " " + String(inner.dropFirst(8))
        #expect(taskId(#"{"identity":{},"envelopeBytes":"\#(spaced)"}"#) == nil, "but nothing else, as in Go")
    }

    @Test("a signed task with a lone surrogate deep in its text is routed and acked, as Go reads it, and refused, not held (dev-2)")
    func loneSurrogateInText() async throws {
        let w = try World(); defer { w.done() }
        // Swift strings can't hold a lone surrogate, so the signed bytes are edited: the text becomes `\ud800`.
        let placeholder = "SURROGATE-PLACEHOLDER"
        let deadline = A2AInbox.rfc3339(Date().addingTimeInterval(300))
        let envelope = A2AEnvelope(envelopeId: "env-surrogate-01234567", correlationId: "corr-1", taskId: "clomp--jjjjjjjjjjjj",
                                   ts: A2AInbox.rfc3339(Date()), from: .init(session: "clomp", profile: "clomp"), to: .init(profile: "iris-dev"),
                                   payload: .message(A2AMessage(messageId: "msg-1", taskId: "clomp--jjjjjjjjjjjj", parts: [.text(placeholder)],
                                                                metadata: .init(deadline: deadline))))
        let bytes = String(decoding: try envelope.signedBytes(), as: UTF8.self).replacingOccurrences(of: placeholder, with: #"\ud800"#)
        let frame = String(decoding: try A2AWireFrame.bytes(for: PeerSigner(key: w.peer).sign(envelopeBytes: Data(bytes.utf8),
                                                                                               principal: "clomp", keyId: nil)), as: UTF8.self)
        let gateway = Gateway(deliveries: [frame])
        let scoped = MockURLProtocol.scopedSession { try gateway.handle($0) }; defer { scoped.remove() }
        let held = Box<[A2AInbox.Held]>([])
        let inbox = w.inbox(session: scoped.session, held: held)
        inbox.start()
        try await waitFor { gateway.calls.contains("POST /v1/agents/iris/tasks/clomp--jjjjjjjjjjjj/events") }
        await inbox.stop(signOff: false)
        #expect(gateway.calls.contains("POST /v1/agents/iris/tasks/clomp--jjjjjjjjjjjj/ack"), "acked under the task Go routed")
        #expect(held.value.isEmpty, "a text Iris can't decode isn't held")
    }

    @Test("a gateway that keeps closing the inbox is backed off to the cap and shown; a connection that lasted resets it (#1529 ruling)")
    func backoffGrowsAndShows() {
        #expect(A2AInbox.nextAttempt(after: 0, lasted: nil, healthy: 60) == 1)
        #expect(A2AInbox.nextAttempt(after: 1, lasted: 3, healthy: 60) == 2, "open a few seconds, then signed off: one more drop")
        #expect(A2AInbox.nextAttempt(after: 3, lasted: 59.9, healthy: 60) == 4)
        #expect(A2AInbox.nextAttempt(after: 5, lasted: 60, healthy: 60) == 1, "a connection that held resets the count")
        #expect(A2AInbox.dropNote("the gateway closed the inbox", drops: 3) == "the gateway closed the inbox; 3 drops in a row")
        #expect(A2AInbox.dropNote("the gateway closed the inbox", drops: 1) == "the gateway closed the inbox")
    }

    @Test("an unroutable delivery is reported and never acked or answered; the inbox reads on (#1529 ruling)")
    func unroutableIsReported() async throws {
        let w = try World(); defer { w.done() }
        let gateway = Gateway(deliveries: ["not json at all", try Self.delivery(w.peer, taskId: "clomp--iiiiiiiiiiii")])
        let scoped = MockURLProtocol.scopedSession { try gateway.handle($0) }; defer { scoped.remove() }
        let held = Box<[A2AInbox.Held]>([])
        let reported = Box<[String]>([])
        let inbox = w.inbox(session: scoped.session, held: held)
        inbox.onUnroutable = { why in reported.mutate { $0.append(why) } }
        inbox.start()
        try await waitFor { held.value.count == 1 }
        await inbox.stop(signOff: false)
        #expect(reported.value == ["no task id the gateway could have routed"])
        #expect(gateway.calls.filter { $0.hasPrefix("POST") && !$0.hasSuffix("/heartbeat") }.allSatisfy { $0.contains("clomp--iiiiiiiiiiii") },
                "nothing was acked or answered for the unroutable frame")
    }

    @Test("a verified cancel carries the peer that signed it, and one whose own task id isn't the routed one is refused (dev-1's #1577 review)")
    func cancelCarriesPeer() throws {
        let w = try World(); defer { w.done() }
        let good = try Self.delivery(w.peer, taskId: "clomp--aaaaaaaaaaaa", payload: .cancel)
        guard case .cancel(let route, let peer) = w.inbox().decide(good) else { Issue.record("not a cancel"); return }
        #expect(route.taskId == "clomp--aaaaaaaaaaaa" && peer == "clomp")
        let envelope = A2AEnvelope(envelopeId: "env-cancel-twoids-01", correlationId: "corr-1", taskId: "clomp--aaaaaaaaaaaa",
                                   ts: A2AInbox.rfc3339(Date()), from: .init(session: "clomp", profile: "clomp"), to: .init(profile: "iris-dev"),
                                   payload: .cancel)
        var bytes = String(decoding: try envelope.signedBytes(), as: UTF8.self)
        bytes.removeLast()
        bytes += #","TaskID":"rune--bbbbbbbbbbbb"}"#
        let frame = String(decoding: try A2AWireFrame.bytes(for: PeerSigner(key: w.peer).sign(envelopeBytes: Data(bytes.utf8),
                                                                                               principal: "clomp", keyId: nil)), as: UTF8.self)
        let decided = w.inbox().decide(frame)
        guard case .refused(let refusedRoute, let reason) = decided else { Issue.record("\(decided)"); return }
        #expect(refusedRoute.taskId == "rune--bbbbbbbbbbbb" && reason == "a task id the gateway didn't route",
                "a cancel signed for one task can't be routed to another")
    }

    @Test("a signed task whose own task id isn't the one the gateway routed is refused, and acked under the gateway's (dev-2)")
    func signedTwoTaskIds() throws {
        let w = try World(); defer { w.done() }
        let deadline = A2AInbox.rfc3339(Date().addingTimeInterval(300))
        let envelope = A2AEnvelope(envelopeId: "env-twoids-0123456789", correlationId: "corr-1", taskId: "clomp--aaaaaaaaaaaa",
                                   ts: A2AInbox.rfc3339(Date()), from: .init(session: "clomp", profile: "clomp"), to: .init(profile: "iris-dev"),
                                   payload: .message(A2AMessage(messageId: "msg-1", taskId: "clomp--aaaaaaaaaaaa", parts: [.text("hi")],
                                                                metadata: .init(deadline: deadline))))
        var bytes = String(decoding: try envelope.signedBytes(), as: UTF8.self)
        bytes.removeLast()
        bytes += #","TaskID":"clomp--bbbbbbbbbbbb"}"#
        let frame = String(decoding: try A2AWireFrame.bytes(for: PeerSigner(key: w.peer).sign(envelopeBytes: Data(bytes.utf8),
                                                                                               principal: "clomp", keyId: nil)), as: UTF8.self)
        let decided = w.inbox().decide(frame)
        guard case .refused(let route, _) = decided else { Issue.record("\(decided)"); return }
        #expect(route.taskId == "clomp--bbbbbbbbbbbb", "the gateway routed the last folded key, so that's the task to ack")
    }

    @Test("an undecided frame's retries stop within the budget from its arrival, leaving the ack its time (dev-2)")
    func undecidedBudget() async throws {
        final class Counting: SeenSetStore, @unchecked Sendable {
            let admits = Box(0)
            func admit(peer: String, envelopeId: String, retainUntil: Date, maxPerPeer: Int, now: Date) throws -> AdmitResult {
                admits.mutate { $0 += 1 }
                throw SeenSetStoreError.unavailable
            }
        }
        let w = try World(); defer { w.done() }
        let seen = Counting()
        let time = Box(100.0)
        let inbox = A2AInbox(transport: A2ATransport(baseURL: URL(string: "https://gateway.test")!, bearerToken: "t",
                                                     session: URLSession(configuration: .ephemeral)),
                             principal: "iris-dev", signingKey: { [iris = w.iris] in iris }, registry: w.registry, seenSet: seen,
                             pause: { s in time.mutate { $0 += s } }, onTask: { _, _ in })
        inbox.clock = UptimeClock { time.value }
        inbox.limits.undecidedRetries = 10
        inbox.limits.undecidedPauseSeconds = 0.4
        inbox.limits.undecidedBudgetSeconds = 1.5
        inbox.limits.ackWindowSeconds = 0   // no ack is sent: this row counts the checks only
        await inbox.handle(try Self.delivery(w.peer))?.value
        #expect(seen.admits.value == 4, "the first check, then 3 retries 0.4 s apart: a 4th would end past 1.5 s")
    }

    @Test("a defect in Iris's own call to the verifier is reported and never acked (dev-2)")
    func defectNotAcked() async throws {
        let w = try World(); defer { w.done() }
        let gateway = Gateway(deliveries: [])
        let scoped = MockURLProtocol.scopedSession { try gateway.handle($0) }; defer { scoped.remove() }
        let reported = Box<[String]>([])
        let inbox = w.inbox(session: scoped.session)
        inbox.onDefect = { m in reported.mutate { $0.append(m) } }
        #expect(await inbox.act(on: .defect("inbox carried an outstanding request")) == nil)
        #expect(reported.value == ["inbox carried an outstanding request"])
        #expect(gateway.calls.isEmpty, "no ack, no answer")
    }

    @Test("an unreadable seen-set leaves a delivery undecided, never held")
    func undecided() throws {
        struct Down: SeenSetStore {
            func admit(peer: String, envelopeId: String, retainUntil: Date, maxPerPeer: Int, now: Date) throws -> AdmitResult {
                throw SeenSetStoreError.unavailable
            }
        }
        let w = try World(); defer { w.done() }
        let decided = w.inbox(seen: Down()).decide(try Self.delivery(w.peer))
        if case .undecided(_, let reason) = decided { #expect(reason == "seen_set_unavailable") } else { Issue.record("\(decided)") }
    }

    // MARK: Through a fake gateway

    /// Serves one inbox stream of `deliveries`, then closes; records every other call.
    final class Gateway: @unchecked Sendable {
        let deliveries: [String]
        let ackStatus: Int
        let inboxStatus: Int
        /// A heartbeat's answer: 200, or this status with `heartbeatError` as the gateway's `error` (#1734).
        let heartbeatStatus: Int
        let heartbeatError: String
        private let lock = NSLock()
        private var _calls: [String] = []
        private var _bodies: [String: [Data]] = [:]
        private var _inboxGets = 0
        var calls: [String] { lock.withLock { _calls } }
        var inboxGets: Int { lock.withLock { _inboxGets } }
        func bodies(_ path: String) -> [Data] { lock.withLock { _bodies[path] ?? [] } }

        init(deliveries: [String], ackStatus: Int = 200, inboxStatus: Int = 200, heartbeatStatus: Int = 200, heartbeatError: String = "") {
            self.deliveries = deliveries; self.ackStatus = ackStatus; self.inboxStatus = inboxStatus
            self.heartbeatStatus = heartbeatStatus; self.heartbeatError = heartbeatError
        }

        func handle(_ request: URLRequest) throws -> (HTTPURLResponse, Data) {
            let path = request.url?.path ?? ""
            let method = request.httpMethod ?? "GET"
            lock.withLock {
                _calls.append("\(method) \(path)")
                _bodies[path, default: []].append(request.bodyData ?? Data())
                if method == "GET" { _inboxGets += 1 }
            }
            func reply(_ status: Int, _ type: String, _ body: String) -> (HTTPURLResponse, Data) {
                (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": type])!, Data(body.utf8))
            }
            if method == "GET" {
                guard inboxStatus == 200 else { return reply(inboxStatus, "application/json", #"{"error":"unauthorized"}"#) }
                let once = lock.withLock { _inboxGets == 1 }
                let events = once ? deliveries.map { "event: task-delivery\ndata: \($0)\n\n" }.joined() : ""
                return reply(200, "text/event-stream", ": connected\n\n: keepalive\n\n" + events)
            }
            if path.hasSuffix("/heartbeat"), heartbeatStatus != 200 {
                return reply(heartbeatStatus, "application/json", #"{"error":""# + heartbeatError + #""}"#)
            }
            if path.hasSuffix("/ack"), ackStatus != 200 { return reply(ackStatus, "application/json", #"{"error":"TaskAlreadyTerminal"}"#) }
            return reply(200, "application/json", #"{"ok":true}"#)
        }
    }

    /// Fails the test at its bound: a wait that ran out would otherwise let the expectations after it pass vacuously.
    private func waitFor(_ done: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let deadline = TestClock.deadline(10)
        // Asked once per poll: a predicate over moving state can be true once and false a moment later.
        var happened = done()
        while !happened, TestClock.now() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
            happened = done()
        }
        if !happened { Issue.record("waited 10 s and it never happened", sourceLocation: sourceLocation) }
    }

    @Test("a verified task is acked, then handed on with its route and never answered by the inbox; a forged one is acked and refused; a posted status verifies as the peer checks it")
    func endToEnd() async throws {
        let w = try World(); defer { w.done() }
        let gateway = Gateway(deliveries: [try Self.delivery(w.peer, taskId: "clomp--aaaaaaaaaaaa"),
                                           try Self.delivery(IrisSigningKey(), taskId: "clomp--bbbbbbbbbbbb")])
        let scoped = MockURLProtocol.scopedSession { try gateway.handle($0) }; defer { scoped.remove() }
        let held = Box<[A2AInbox.Held]>([])
        let routes = Box<[A2AInbox.Route]>([])
        let inbox = w.inbox(session: scoped.session, held: held, routes: routes)
        inbox.start()
        try await waitFor { gateway.bodies("/v1/agents/iris/tasks/clomp--bbbbbbbbbbbb/events").count == 1 && held.value.count == 1 }

        #expect(held.value.map(\.envelope.taskId) == ["clomp--aaaaaaaaaaaa"], "only the verified task is handed on")
        #expect(routes.value.map(\.taskId) == ["clomp--aaaaaaaaaaaa"])
        #expect(gateway.bodies("/v1/agents/iris/tasks/clomp--aaaaaaaaaaaa/events").isEmpty, "the runner answers it, not the inbox")
        let calls = gateway.calls
        let ack = try #require(calls.firstIndex(of: "POST /v1/agents/iris/tasks/clomp--bbbbbbbbbbbb/ack"), "the forged one acked")
        let events = try #require(calls.firstIndex(of: "POST /v1/agents/iris/tasks/clomp--bbbbbbbbbbbb/events"), "and answered")
        #expect(ack < events, "acked before it's answered")
        #expect(calls.contains("POST /v1/agents/iris/tasks/clomp--aaaaaaaaaaaa/ack"))

        // What the runner posts through `post` is Iris's own signed frame: it verifies against Iris's key, as the peer checks it.
        let route = try #require(routes.value.first)
        #expect(await inbox.post(route, state: "working", text: nil, final: false) == .posted)
        let answer = try #require(gateway.bodies("/v1/agents/iris/tasks/clomp--aaaaaaaaaaaa/events").first)
        let parts = try A2AWireFrame.parts(from: answer)
        let peerSide = PeerKeyRegistry(paths: IrisPaths(root: w.root.appendingPathComponent("peer-side")))
        try peerSide.enroll(RegisteredKey(profile: "iris-dev", keyId: "iris-dev", publicKey: w.iris.publicKeyWireString))
        let envelope = try PeerSignatureVerifier(registry: peerSide, seenSet: CallSeenSet()).verifyAndAdmit(
            parts, context: VerificationContext(selfProfile: "clomp", channel: .events,
                                                outstanding: OutstandingRequest(addressee: "iris-dev", taskId: "clomp--aaaaaaaaaaaa", correlationId: "corr-1"),
                                                now: Date()),
            decode: A2AEnvelope.decode)
        guard case .statusUpdate(let update) = envelope.payload else { Issue.record("not a status"); return }
        #expect(update.status.state == "working" && !update.isFinal && update.status.message == nil)
        // peer-signature-spec §5.1: an `.events` frame carries no `to`; its addressee is the subject.
        let signed = try JSONSerialization.jsonObject(with: parts.envelopeBytes) as? [String: Any]
        #expect(Set((signed ?? [:]).keys) == ["protocol", "envelopeId", "correlationId", "taskId", "contextId", "ts", "from", "kind", "payload"],
                "a signed events frame has exactly the spec's fields for this route, and no `to`")
        #expect(await inbox.post(route, state: "completed", text: "done", final: true) == .posted)
        let final = try A2AEnvelope.decode(try A2AWireFrame.parts(from: try #require(gateway.bodies("/v1/agents/iris/tasks/clomp--aaaaaaaaaaaa/events").last)).envelopeBytes)
        guard case .statusUpdate(let done) = final.payload else { Issue.record("not a status"); return }
        #expect(done.status.state == "completed" && done.isFinal && done.status.message?.parts == [.text("done")])

        let refused = try A2AEnvelope.decode(try A2AWireFrame.parts(from: try #require(gateway.bodies("/v1/agents/iris/tasks/clomp--bbbbbbbbbbbb/events").first)).envelopeBytes)
        guard case .statusUpdate(let refusal) = refused.payload else { Issue.record("not a status"); return }
        #expect(refusal.status.message?.parts == [.text("Iris refused this task (invalid_signature); nothing ran.")])
        #expect(refused.to == nil, "no events frame names a `to`, a refused one included (spec §5.1)")
        await inbox.stop(signOff: true)
        #expect(gateway.calls.contains("DELETE /v1/agents/iris/inbox"), "a stop with sign-off tells the gateway")
    }

    @Test("a slow runner doesn't hold up the next delivery's ack: acks are inline, the hand-off runs after (dev-1)")
    func slowHoldDoesNotDelayAcks() async throws {
        let w = try World(); defer { w.done() }
        let gateway = Gateway(deliveries: [try Self.delivery(w.peer, taskId: "clomp--dddddddddddd"),
                                           try Self.delivery(w.peer, taskId: "clomp--eeeeeeeeeeee")])
        let scoped = MockURLProtocol.scopedSession { try gateway.handle($0) }; defer { scoped.remove() }
        let gate = TestGate()
        let handed = Box(0)
        let inbox = A2AInbox(transport: A2ATransport(baseURL: URL(string: "https://gateway.test")!, bearerToken: "t", session: scoped.session),
                             principal: "iris-dev", signingKey: { [iris = w.iris] in iris }, registry: w.registry, seenSet: CallSeenSet(),
                             pause: { _ in try await Task.sleep(nanoseconds: 20_000_000) },
                             onTask: { _, _ in handed.mutate { $0 += 1 }; await gate.wait() })
        inbox.start()
        try await waitFor { gateway.calls.contains("POST /v1/agents/iris/tasks/clomp--eeeeeeeeeeee/ack") }
        #expect(gateway.calls.contains("POST /v1/agents/iris/tasks/clomp--dddddddddddd/ack"),
                "both acks landed while the first hand-off was still waiting")
        gate.open()
        try await waitFor { handed.value == 2 }
        await inbox.stop(signOff: false)
    }

    @Test("undecided deliveries are retried off the read loop: a verified one behind them is acked first (dev-2)")
    func undecidedOffTheLoop() async throws {
        /// Unavailable for the first two envelope ids it sees, every time; fresh for the rest.
        final class Flaky: SeenSetStore, @unchecked Sendable {
            let down: Set<String>
            let inner = CallSeenSet()
            init(down: Set<String>) { self.down = down }
            func admit(peer: String, envelopeId: String, retainUntil: Date, maxPerPeer: Int, now: Date) throws -> AdmitResult {
                if down.contains(envelopeId) { throw SeenSetStoreError.unavailable }
                return try inner.admit(peer: peer, envelopeId: envelopeId, retainUntil: retainUntil, maxPerPeer: maxPerPeer, now: now)
            }
        }
        let w = try World(); defer { w.done() }
        let gateway = Gateway(deliveries: [try Self.delivery(w.peer, taskId: "clomp--hhhhhhhhhhh1", envelopeId: "env-down-000000000001"),
                                           try Self.delivery(w.peer, taskId: "clomp--hhhhhhhhhhh2", envelopeId: "env-down-000000000002"),
                                           try Self.delivery(w.peer, taskId: "clomp--hhhhhhhhhhh3", envelopeId: "env-up-00000000000003")])
        let scoped = MockURLProtocol.scopedSession { try gateway.handle($0) }; defer { scoped.remove() }
        let inbox = A2AInbox(transport: A2ATransport(baseURL: URL(string: "https://gateway.test")!, bearerToken: "t", session: scoped.session),
                             principal: "iris-dev", signingKey: { [iris = w.iris] in iris }, registry: w.registry,
                             seenSet: Flaky(down: ["env-down-000000000001", "env-down-000000000002"]),
                             pause: { s in try await Task.sleep(nanoseconds: UInt64(s * 1_000_000_000)) }, onTask: { _, _ in })
        inbox.limits.undecidedPauseSeconds = 0.2
        inbox.start()
        // The two undecided ones are answered by the inbox; the verified one goes to the runner (B2b-2), so is only acked.
        try await waitFor { gateway.calls.filter { $0.hasSuffix("/events") }.count == 2
            && gateway.calls.contains("POST /v1/agents/iris/tasks/clomp--hhhhhhhhhhh3/ack") }
        await inbox.stop(signOff: false)
        let calls = gateway.calls
        let verified = try #require(calls.firstIndex(of: "POST /v1/agents/iris/tasks/clomp--hhhhhhhhhhh3/ack"))
        for task in ["clomp--hhhhhhhhhhh1", "clomp--hhhhhhhhhhh2"] {
            let undecided = try #require(calls.firstIndex(of: "POST /v1/agents/iris/tasks/\(task)/ack"))
            #expect(verified < undecided, "the verified task's ack didn't wait for \(task)'s retries")
        }
    }

    @Test("an ack the gateway refuses (its 5 s window passed) leaves the task unrun and unanswered")
    func refusedAck() async throws {
        let w = try World(); defer { w.done() }
        let gateway = Gateway(deliveries: [try Self.delivery(w.peer, taskId: "clomp--cccccccccccc")], ackStatus: 409)
        let scoped = MockURLProtocol.scopedSession { try gateway.handle($0) }; defer { scoped.remove() }
        let held = Box<[A2AInbox.Held]>([])
        let inbox = w.inbox(session: scoped.session, held: held)
        inbox.start()
        try await waitFor { gateway.calls.contains("POST /v1/agents/iris/tasks/clomp--cccccccccccc/ack") }
        try await Task.sleep(nanoseconds: 100_000_000)
        await inbox.stop(signOff: false)
        #expect(held.value.isEmpty)
        #expect(!gateway.calls.contains { $0.hasSuffix("/events") })
        #expect(!gateway.calls.contains { $0.hasPrefix("DELETE") }, "no sign-off was asked for")
    }

    @Test("a refused token stops the inbox for good; a closed stream reconnects with backoff")
    func reconnects() async throws {
        let w = try World(); defer { w.done() }
        let denied = Gateway(deliveries: [], inboxStatus: 401)
        let s1 = MockURLProtocol.scopedSession { try denied.handle($0) }; defer { s1.remove() }
        let statuses = Box<[A2AInbox.Status]>([])
        let stopped = w.inbox(session: s1.session)
        stopped.onStatus = { s in statuses.mutate { $0.append(s) } }
        stopped.start()
        try await waitFor { statuses.value.contains { if case .failed = $0 { true } else { false } } }
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(denied.inboxGets == 1, "no retry against a refused token")
        #expect(!stopped.isRunning)

        let closing = Gateway(deliveries: [])
        let s2 = MockURLProtocol.scopedSession { try closing.handle($0) }; defer { s2.remove() }
        let waits = Box<[Double]>([])
        let again = A2AInbox(transport: A2ATransport(baseURL: URL(string: "https://gateway.test")!, bearerToken: "t", session: s2.session),
                             principal: "iris-dev", signingKey: { [iris = w.iris] in iris }, registry: w.registry, seenSet: CallSeenSet(),
                             pause: { s in waits.mutate { $0.append(s) }; try await Task.sleep(nanoseconds: 20_000_000) }, onTask: { _, _ in })
        let statuses2 = Box<[A2AInbox.Status]>([])
        again.onStatus = { s in statuses2.mutate { $0.append(s) } }
        again.start()
        try await waitFor { closing.inboxGets >= 6 }
        await again.stop(signOff: false)
        #expect(Array(waits.value.prefix(5)) == [1, 2, 5, 15, 15], "connections that close at once back off to the cap, not 1 s forever")
        #expect(statuses2.value.contains(.retrying("the gateway closed the inbox; 3 drops in a row")), "the run of drops is shown")
    }

    @Test("a stopped inbox never starts again, so a start that lost a race with a stop is a no-op (dev-2)")
    func stoppedStaysStopped() async throws {
        let w = try World(); defer { w.done() }
        let inbox = w.inbox()
        await inbox.stop(signOff: false)
        inbox.start()
        #expect(!inbox.isRunning)
    }

    @Test("the heartbeat lists the running task (none at first), and stops with the inbox (B2b-2)")
    func heartbeats() async throws {
        let w = try World(); defer { w.done() }
        let gateway = Gateway(deliveries: [])
        let scoped = MockURLProtocol.scopedSession { try gateway.handle($0) }; defer { scoped.remove() }
        let inbox = w.inbox(session: scoped.session)
        inbox.limits.heartbeatSeconds = 0.05
        inbox.startHeartbeat()
        try await waitFor { gateway.bodies("/v1/agents/iris/heartbeat").count >= 2 }
        await inbox.stop(signOff: false)
        try await Task.sleep(nanoseconds: 100_000_000)
        let settled = gateway.bodies("/v1/agents/iris/heartbeat").count
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(gateway.bodies("/v1/agents/iris/heartbeat").count == settled, "no heartbeat after stop")
        #expect(gateway.bodies("/v1/agents/iris/heartbeat").first.map { String(decoding: $0, as: UTF8.self) } == #"{"activeTaskIds":[]}"#)
        #expect(String(decoding: A2AInbox.heartbeatBody(["clomp--0123456789ab"]), as: UTF8.self) == #"{"activeTaskIds":["clomp--0123456789ab"]}"#)
    }

    @Test("a heartbeat reads the running task's id at each beat, so a task that starts or ends shows at the next one (B2b-2)")
    func heartbeatListsRunningTask() async throws {
        let w = try World(); defer { w.done() }
        let gateway = Gateway(deliveries: [])
        let scoped = MockURLProtocol.scopedSession { try gateway.handle($0) }; defer { scoped.remove() }
        let inbox = w.inbox(session: scoped.session)
        let running = Box<[String]>([])
        inbox.activeTaskIds = { running.value }
        inbox.limits.heartbeatSeconds = 0.05
        inbox.startHeartbeat()
        try await waitFor { gateway.bodies("/v1/agents/iris/heartbeat").count >= 1 }
        running.mutate { $0 = ["clomp--0123456789ab"] }
        try await waitFor { gateway.bodies("/v1/agents/iris/heartbeat").contains { String(decoding: $0, as: UTF8.self).contains("clomp--0123456789ab") } }
        await inbox.stop(signOff: false)
    }

    @Test("a verified cancel is acked and handed on by its task id; a duplicate of one is only acked (B2b-2)")
    func cancelHandedOn() async throws {
        let w = try World(); defer { w.done() }
        let gateway = Gateway(deliveries: [])
        let scoped = MockURLProtocol.scopedSession { try gateway.handle($0) }; defer { scoped.remove() }
        let cancelled = Box<[String]>([])
        let inbox = w.inbox(session: scoped.session)
        inbox.onCancel = { id, peer in cancelled.mutate { $0.append("\(peer):\(id)") } }
        let route = A2AInbox.Route(taskId: "clomp--0123456789abcdef", envelopeId: "env-c", correlationId: nil, contextId: nil)
        await inbox.act(on: .cancel(route, peer: "clomp"))?.value
        #expect(cancelled.value == ["clomp:clomp--0123456789abcdef"], "handed on with the peer that signed it")
        #expect(gateway.calls.contains("POST /v1/agents/iris/tasks/clomp--0123456789abcdef/ack"), "acked first")
        #expect(await inbox.act(on: .duplicate(route)) == nil)
        #expect(cancelled.value.count == 1, "a duplicate cancel is only acked")
        #expect(!gateway.calls.contains { $0.hasSuffix("/events") }, "the inbox answers no cancel itself")
    }

    // MARK: A read that never wakes (#931)

    /// One connection's bytes: what it was opened with, then a read that waits for `wake` and ignores its task's cancel,
    /// as a read on a dead flow did on Brian's Mac. `wake` hands it more bytes, as a stale flow coming back to life.
    final class StuckBytes: @unchecked Sendable {
        private let lock = NSLock()
        private var buffer: [UInt8]
        private var _waiting = false
        /// Deaf to cancel, as the dead flow was; only `wake` or the gate's deadline ends a wait.
        private let gate = TestGate(deadline: 30)
        init(_ opening: String) { buffer = Array(opening.utf8) }

        @Sendable func pull() async -> UInt8? {
            if let byte = lock.withLock({ buffer.isEmpty ? nil : buffer.removeFirst() }) { return byte }
            lock.withLock { _waiting = true }
            await gate.waitIgnoringCancellation()
            return lock.withLock { _waiting = false; return buffer.isEmpty ? nil : buffer.removeFirst() }
        }

        /// Hands the read `text`; an empty `text` ends it.
        func wake(_ text: String) {
            lock.withLock { buffer.append(contentsOf: text.utf8) }
            gate.release()
        }

        var isWaiting: Bool { lock.withLock { _waiting } }
        /// Every byte handed over has been read, and the read is waiting again.
        var isDrained: Bool { lock.withLock { _waiting && buffer.isEmpty } }

        var source: A2ATransport.PulledBytes { A2ATransport.PulledBytes(pull: { [self] in await pull() }) }
    }

    /// Every inbox GET opens a `StuckBytes` (or fails, past `opens`), in order.
    final class StuckGateway: @unchecked Sendable {
        let opens: Int
        private let lock = NSLock()
        private var _streams: [StuckBytes] = []
        private var _attempts = 0
        var streams: [StuckBytes] { lock.withLock { _streams } }
        var attempts: Int { lock.withLock { _attempts } }
        init(opens: Int) { self.opens = opens }

        var open: @Sendable (URLRequest) async throws -> (HTTPURLResponse, A2ATransport.PulledBytes) {
            { [self] request in
                let stream: StuckBytes? = lock.withLock {
                    _attempts += 1
                    guard _streams.count < opens else { return nil }
                    let s = StuckBytes(": connected\n\n")
                    _streams.append(s)
                    return s
                }
                guard let stream else { throw URLError(.cannotConnectToHost) }
                let http = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!
                return (http, stream.source)
            }
        }

        /// Ends every read still waiting, so no test leaves one suspended.
        func endAll() { for s in streams { s.wake("") } }
    }

    private func deadStreamInbox(_ w: World, session: URLSession, statuses: Box<[A2AInbox.Status]>, held: Box<[A2AInbox.Held]>) -> A2AInbox {
        let inbox = w.inbox(session: session, held: held)
        inbox.limits.idleSeconds = 0.4
        inbox.limits.heartbeatSeconds = 0.05
        inbox.onStatus = { s in statuses.mutate { $0.append(s) } }
        return inbox
    }

    @Test("a read that never wakes on cancel still ends at the idle bound: the inbox leaves open before its wait, its heartbeats stop, and it reconnects")
    func deadReadEnds() async throws {
        let w = try World(); defer { w.done() }
        let posts = Gateway(deliveries: [])
        let scoped = MockURLProtocol.scopedSession { try posts.handle($0) }; defer { scoped.remove() }
        let stuck = StuckGateway(opens: 1); defer { stuck.endAll() }
        let statuses = Box<[A2AInbox.Status]>([])
        // A long wait before the reconnect, so what the status says during it can be read.
        let inbox = A2AInbox(transport: A2ATransport(baseURL: URL(string: "https://gateway.test")!, bearerToken: "t", session: scoped.session),
                             principal: "iris-dev", signingKey: { [iris = w.iris] in iris }, registry: w.registry, seenSet: CallSeenSet(),
                             pause: { _ in try await Task.sleep(nanoseconds: 3_000_000_000) }, onTask: { _, _ in })
        inbox.limits.idleSeconds = 0.4
        inbox.limits.heartbeatSeconds = 0.05
        inbox.onStatus = { s in statuses.mutate { $0.append(s) } }
        A2ATransport.$scopedStreamBytes.withValue(stuck.open) { inbox.start() }
        try await waitFor { statuses.value.contains(.connected) }
        try await waitFor { stuck.streams.first?.isWaiting == true }
        // The read is waiting and will never wake: only the watchdog can end it.
        // The watchdog ends the read at 0.4 s; the wait after it is 3 s. "Reconnecting" must show inside that wait.
        let leftOpen = TestClock.deadline(2.5)
        while !{ if case .retrying = statuses.value.last { true } else { false } }(), TestClock.now() < leftOpen {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect({ if case .retrying = statuses.value.last { true } else { false } }(), "still \(String(describing: statuses.value.last)) before the reconnect's wait ended")
        #expect(stuck.attempts == 1, "the status left open before the wait, not after it")
        let beats = posts.calls.filter { $0.hasSuffix("/heartbeat") }.count
        try await Task.sleep(nanoseconds: 400_000_000)
        #expect(posts.calls.filter { $0.hasSuffix("/heartbeat") }.count <= beats + 1, "heartbeats stop with the read: they kept Iris online at the gateway")
        #expect(beats > 0, "it was heartbeating while open")
        try await waitFor { stuck.attempts >= 2 }
        await inbox.stop(signOff: false)
    }

    // MARK: A heartbeat the gateway answers with no stream attached (#1734, romar#560)

    /// An inbox over a stream that stays open and silent, with an idle bound far past the test, so only a heartbeat can end it.
    private func detachedInbox(_ w: World, gateway: Gateway, stuck: StuckGateway, statuses: Box<[A2AInbox.Status]>,
                               scoped: URLSession, sessions: SessionLog = SessionLog()) -> A2AInbox {
        let inbox = deadStreamInbox(w, session: scoped, statuses: statuses, held: Box([]))
        inbox.limits.idleSeconds = 60
        let configuration = scoped.configuration
        inbox.makeStreamSession = { sessions.make(configuration) }
        inbox.invalidateStreamSession = sessions.invalidate
        A2ATransport.$scopedStreamBytes.withValue(stuck.open) { inbox.start() }
        return inbox
    }

    @Test("a heartbeat answered 409 InboxStreamNotConnected ends the open read and reconnects within a beat, not at the idle bound (#1734)")
    func heartbeatDetachedReconnects() async throws {
        let w = try World(); defer { w.done() }
        let posts = Gateway(deliveries: [], heartbeatStatus: 409, heartbeatError: A2AInbox.streamNotConnected)
        let scoped = MockURLProtocol.scopedSession { try posts.handle($0) }; defer { scoped.remove() }
        let stuck = StuckGateway(opens: 2); defer { stuck.endAll() }
        let statuses = Box<[A2AInbox.Status]>([])
        let sessions = SessionLog()
        let inbox = detachedInbox(w, gateway: posts, stuck: stuck, statuses: statuses, scoped: scoped.session, sessions: sessions)
        try await waitFor { statuses.value.contains(.connected) }
        let opened = TestClock.now()
        try await waitFor { stuck.attempts >= 2 }
        #expect(TestClock.seconds(since: opened) < 5, "reconnected at \(TestClock.seconds(since: opened)) s, with a 0.05 s beat and a 60 s idle bound")
        #expect(statuses.value.contains { if case .retrying(let why) = $0 { why.contains("no inbox stream attached") } else { false } },
                "\(statuses.value)")
        #expect(stuck.streams.first?.isWaiting == true, "the first read was ended for its reader, not by a byte")
        // dev-1's review: the read may never let go, so its session is thrown away as after a watchdog drop.
        #expect(sessions.made >= 2, "the reconnect runs on a new session: \(sessions.made) made")
        try await waitFor { sessions.invalidated >= 1 }
        // ...and a 409 heartbeat is a failed one, never counted as sent.
        let beats = inbox.stats.snapshot
        #expect(beats.heartbeatsFailed >= 1 && beats.heartbeatsSent == 0, "sent \(beats.heartbeatsSent), failed \(beats.heartbeatsFailed)")
        await inbox.stop(signOff: false)
    }

    @Test("control: a 200 heartbeat, or a 409 with another error, leaves the open stream alone (#1734)", arguments: [
        (200, ""), (409, "TaskAlreadyTerminal"),
    ])
    func heartbeatOtherAnswersKeepStream(_ answer: (Int, String)) async throws {
        let w = try World(); defer { w.done() }
        let posts = Gateway(deliveries: [], heartbeatStatus: answer.0, heartbeatError: answer.1)
        let scoped = MockURLProtocol.scopedSession { try posts.handle($0) }; defer { scoped.remove() }
        let stuck = StuckGateway(opens: 2); defer { stuck.endAll() }
        let statuses = Box<[A2AInbox.Status]>([])
        let inbox = detachedInbox(w, gateway: posts, stuck: stuck, statuses: statuses, scoped: scoped.session)
        try await waitFor { statuses.value.contains(.connected) }
        try await waitFor { posts.calls.filter { $0.hasSuffix("/heartbeat") }.count >= 5 }
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(stuck.attempts == 1, "reconnected on a heartbeat answered \(answer.0) \(answer.1)")
        #expect(statuses.value.last == .connected)
        await inbox.stop(signOff: false)
    }

    @Test("a stale read that wakes after the reconnect delivers nothing: its task is neither held nor acked")
    func staleReadDeliversNothing() async throws {
        let w = try World(); defer { w.done() }
        let posts = Gateway(deliveries: [])
        let scoped = MockURLProtocol.scopedSession { try posts.handle($0) }; defer { scoped.remove() }
        let stuck = StuckGateway(opens: 2); defer { stuck.endAll() }
        let statuses = Box<[A2AInbox.Status]>([])
        let held = Box<[A2AInbox.Held]>([])
        let inbox = deadStreamInbox(w, session: scoped.session, statuses: statuses, held: held)
        // Long enough that the live connection can't go idle before its frame is handed over, on a loaded serial
        // runner too (CI's merge run, #1732): the first connection still ends at this bound, which is all this needs.
        inbox.limits.idleSeconds = 3
        let stale = try Self.delivery(w.peer, taskId: "clomp--5ca1e5ca1e5c")
        let live = try Self.delivery(w.peer, taskId: "clomp--11fe11fe11fe")
        A2ATransport.$scopedStreamBytes.withValue(stuck.open) { inbox.start() }
        // Ordered by events, never by time: the reconnect has opened and attached its stream (open #2, waiting)...
        try await waitFor { stuck.streams.count == 2 && stuck.streams[1].isWaiting }
        guard stuck.streams.count == 2 else { await inbox.stop(signOff: false); return }
        // ...then the dead connection's read wakes with a task and reads all of it...
        stuck.streams[0].wake("event: task-delivery\ndata: \(stale)\n\n")
        try await waitFor { stuck.streams[0].isDrained }
        // ...and only then does the live connection deliver.
        stuck.streams[1].wake("event: task-delivery\ndata: \(live)\n\n")
        try await waitFor { held.value.count >= 1 }
        #expect(held.value.map(\.envelope.taskId) == ["clomp--11fe11fe11fe"], "only the live connection's task is held")
        #expect(!posts.calls.contains { $0.contains("clomp--5ca1e5ca1e5c") }, "the dead connection's late frame was acked")
        await inbox.stop(signOff: false)
    }

    @Test("an events stream the watchdog ended yields nothing a stale read brings later, so no cursor can move on it")
    func staleEventsDropped() async throws {
        let stuck = StuckGateway(opens: 1); defer { stuck.endAll() }
        let transport = A2ATransport(baseURL: URL(string: "https://gateway.test")!, bearerToken: "t", session: URLSession(configuration: .ephemeral))
        let events = A2ATransport.$scopedStreamBytes.withValue(stuck.open) {
            transport.events(addressee: "clomp", method: "tasks/resubscribe", params: ["id": "iris-dev--0123456789abcdef01234567"],
                             lastEventId: nil, idleSeconds: 0.3, boundUptime: .infinity)
        }
        var seen: [A2ATransport.StreamEvent] = []
        var ended: Error?
        do { for try await e in events { seen.append(e) } } catch { ended = error }
        #expect(ended as? A2ATransport.StreamStop == .idle, "\(String(describing: ended))")
        stuck.streams.first?.wake("id: 7\nevent: status\ndata: late\n\n")
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(seen.isEmpty, "\(seen)")
    }

    /// Records the sessions an inbox made for its stream, and which were thrown away.
    /// The stream sessions an inbox made and threw away. `invalidated` counts Iris's own `invalidateAndCancel` (the lease's
    /// `invalidate`), not the delegate's `didBecomeInvalid`: URLSession delivers that on its own queue, and under a
    /// parallel run it once never came within 10 s of a session the lease had invalidated with no task left (#1790).
    final class SessionLog: @unchecked Sendable {
        private let lock = NSLock()
        private var _made = 0
        private var _invalidated = 0
        var made: Int { lock.withLock { _made } }
        var invalidated: Int { lock.withLock { _invalidated } }
        func make(_ configuration: URLSessionConfiguration) -> URLSession {
            lock.withLock { _made += 1 }
            return URLSession(configuration: configuration)
        }
        @Sendable func invalidate(_ session: URLSession) {
            lock.withLock { _invalidated += 1 }
            session.invalidateAndCancel()
        }
    }

    @Test("a watchdog drop throws the stream's session away and reconnects on a new one; a stream the gateway closed keeps its session")
    func watchdogDropRenewsSession() async throws {
        let w = try World(); defer { w.done() }
        let posts = Gateway(deliveries: [])
        let scoped = MockURLProtocol.scopedSession { try posts.handle($0) }; defer { scoped.remove() }
        let stuck = StuckGateway(opens: 1); defer { stuck.endAll() }
        let sessions = SessionLog()
        let inbox = w.inbox(session: scoped.session)
        inbox.limits.idleSeconds = 0.3
        let configuration = scoped.session.configuration
        inbox.makeStreamSession = { sessions.make(configuration) }
        inbox.invalidateStreamSession = sessions.invalidate
        A2ATransport.$scopedStreamBytes.withValue(stuck.open) { inbox.start() }
        try await waitFor { stuck.attempts >= 2 }
        #expect(sessions.made >= 2, "the reconnect after a watchdog drop runs on a new session")
        try await waitFor { sessions.invalidated >= 1 }
        await inbox.stop(signOff: false)
        try await waitFor { sessions.invalidated == sessions.made }
        #expect(sessions.invalidated == sessions.made, "every session made is thrown away once the inbox stops")

        // The fake gateway answers each GET with its frames and closes the stream: an ordinary close.
        let closing = Gateway(deliveries: [])
        let scoped2 = MockURLProtocol.scopedSession { try closing.handle($0) }; defer { scoped2.remove() }
        let kept = SessionLog()
        let again = w.inbox(session: scoped2.session)
        let configuration2 = scoped2.session.configuration
        again.makeStreamSession = { kept.make(configuration2) }
        again.invalidateStreamSession = kept.invalidate
        again.start()
        try await waitFor { closing.inboxGets >= 3 }
        await again.stop(signOff: false)
        #expect(kept.made == 1, "a server close reconnects on the same session: \(kept.made) made")
        try await waitFor { kept.invalidated == 1 }
    }

    @Test("a retired stream session is invalidated only once no request is being made on it, and lends nothing after")
    func leaseWaitsForOpening() async throws {
        let sessions = SessionLog()
        let lease = StreamSessionLease(sessions.make(.ephemeral), invalidate: sessions.invalidate)
        _ = try lease.begin()
        lease.retire()
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(sessions.invalidated == 0, "invalidated while a request was being made on it")
        #expect(throws: CancellationError.self) { try lease.begin() }
        lease.end()
        try await waitFor { sessions.invalidated == 1 }
    }

    @Test("an inbox stopped as it starts never makes a request on a session it already threw away (the app would die)")
    func stopAsItStarts() async throws {
        let w = try World(); defer { w.done() }
        let gateway = Gateway(deliveries: [])
        let scoped = MockURLProtocol.scopedSession { try gateway.handle($0) }; defer { scoped.remove() }
        for _ in 0..<30 {
            let inbox = w.inbox(session: scoped.session)
            inbox.start()
            await inbox.stop(signOff: false)
        }
        try await Task.sleep(nanoseconds: 200_000_000)
    }

    // MARK: Diagnostics (#1729 S1)

    @Test("the inbox counts what it did: open, a delivery held and one refused, both acks timed, heartbeats, and why the stream ended; and nothing it records holds a task's text")
    func statsCountWhatHappened() async throws {
        let w = try World(); defer { w.done() }
        let gateway = Gateway(deliveries: [try Self.delivery(w.peer, taskId: "clomp--aaaaaaaaaaaa", text: "the secret plan"),
                                           try Self.delivery(IrisSigningKey(), taskId: "clomp--bbbbbbbbbbbb", text: "the secret plan")])
        let scoped = MockURLProtocol.scopedSession { try gateway.handle($0) }; defer { scoped.remove() }
        let held = Box<[A2AInbox.Held]>([])
        let inbox = w.inbox(session: scoped.session, held: held)
        inbox.limits.heartbeatSeconds = 0.05
        inbox.start()
        // The forged task's `rejected` is counted only once it's signed and posted, after the refusal is: wait for it too.
        // ML-DSA-65 signing is slow enough under a parallel run that stopping on the refusal alone lost it (#1752).
        try await waitFor { held.value.count == 1 && inbox.stats.snapshot.tasksRefused == 1 && inbox.stats.snapshot.lastDropReason != nil
            && inbox.stats.snapshot.finalStates["rejected"] == 1 }
        await inbox.stop(signOff: false)
        let s = inbox.stats.snapshot
        #expect(s.tasksDelivered == 1 && s.tasksRefused == 1, "\(s)")
        #expect(s.lastAckMs != nil && s.acksFailed == 0)
        #expect(s.finalStates["rejected"] == 1, "the forged one's answer: \(s.finalStates)")
        #expect(s.lastDropReason == "the gateway closed the inbox", "the fake gateway's stream ends after its frames")
        #expect(s.lastDataAt != nil && s.lastDeliveryAt != nil)
        #expect(s.tasksDelivered + s.tasksRefused == 2, "both deliveries came on the first connection")
        #expect(s.state == "stopped")
        let written = String(decoding: try A2AStatusFile.encoder().encode(A2AStatusFile.Contents(pid: 1, updatedAt: Date(), stats: s)), as: UTF8.self)
        let shown = A2AStats.lines(s).joined(separator: "\n")
        for text in [written, shown] {
            #expect(!text.contains("secret plan") && !text.contains("Bearer"), "a task's text or a token in: \(text)")
        }
    }

    @Test("a connection that only sends keepalives shows its lines and no deliveries, apart from the launch's totals")
    func keepalivesApartFromDeliveries() async throws {
        let w = try World(); defer { w.done() }
        // The first connection delivers one task; every later one sends only ": connected" and ": keepalive".
        let gateway = Gateway(deliveries: [try Self.delivery(w.peer, taskId: "clomp--aaaaaaaaaaaa")])
        let scoped = MockURLProtocol.scopedSession { try gateway.handle($0) }; defer { scoped.remove() }
        let held = Box<[A2AInbox.Held]>([])
        let inbox = w.inbox(session: scoped.session, held: held)
        inbox.start()
        // One moment's snapshot, taken after a later connection's keepalives arrived: they move as the inbox reconnects.
        let seen = Box<A2AStats.Snapshot?>(nil)
        try await waitFor {
            let now = inbox.stats.snapshot
            guard held.value.count == 1, gateway.inboxGets >= 3, now.linesThisConnection >= 2 else { return false }
            seen.value = now
            return true
        }
        await inbox.stop(signOff: false)
        let s = try #require(seen.value)
        #expect(s.tasksDelivered == 1, "the launch's total keeps the first connection's delivery")
        #expect(s.deliveriesThisConnection == 0, "a later connection delivered nothing")
        #expect(A2AStats.lines(s).contains { $0.contains("this connection: \(s.linesThisConnection) lines, 0 deliveries") })
    }

    @Test("every task-delivery frame counts toward this connection's deliveries, a duplicate as much as a held task")
    func everyFrameCounted() async throws {
        let w = try World(); defer { w.done() }
        let posts = Gateway(deliveries: [])
        let scoped = MockURLProtocol.scopedSession { try posts.handle($0) }; defer { scoped.remove() }
        // A connection that stays open, so no reconnect resets the count before it's read.
        let stuck = StuckGateway(opens: 1); defer { stuck.endAll() }
        let held = Box<[A2AInbox.Held]>([])
        let inbox = w.inbox(session: scoped.session, held: held)
        A2ATransport.$scopedStreamBytes.withValue(stuck.open) { inbox.start() }
        try await waitFor { stuck.streams.first?.isWaiting == true }
        let frame = try Self.delivery(w.peer, taskId: "clomp--aaaaaaaaaaaa")
        stuck.streams[0].wake("event: task-delivery\ndata: \(frame)\n\nevent: task-delivery\ndata: \(frame)\n\n")
        try await waitFor { inbox.stats.snapshot.duplicates == 1 }
        let s = inbox.stats.snapshot
        await inbox.stop(signOff: false)
        #expect(held.value.count == 1 && s.duplicates == 1, "\(s)")
        #expect(s.deliveriesThisConnection == 2, "the duplicate is a frame the gateway delivered: \(s)")
    }

    // MARK: #1771: the last refusal, with its claimed sender

    /// `frame` through `handle`, with no ack sent (this counts the decision only), and the stats' last refusal.
    private func lastRefused(_ w: World, _ frame: String) async -> A2AStats.Refused? {
        let inbox = w.inbox()
        inbox.limits.ackWindowSeconds = 0
        await inbox.handle(frame)?.value
        return inbox.stats.snapshot.lastRefused
    }

    @Test("a refused frame claiming a pinned peer's name says it's only a claim: never that the peer was refused (#1771)")
    func refusedClaimingAPinnedPeer() async throws {
        let w = try World(); defer { w.done() }
        let r = try #require(await lastRefused(w, try Self.delivery(IrisSigningKey(), taskId: "clomp--cccccccccccc")))
        #expect(r == A2AStats.Refused(taskId: "clomp--cccccccccccc", claimed: "clomp", pinned: true, reason: "invalid_signature", at: r.at))
        let line = A2AStats.refusedLine(r, time: A2AStats.time)
        #expect(line == "task clomp--cccccccccccc, claims to be clomp (pinned); not verified; invalid_signature, at \(A2AStats.time(r.at))")
        #expect(A2AStats.lines(.init(lastRefused: r)).contains("Last refused: \(line)"))
    }

    @Test("an unpinned hostile claim is shown quoted, as a claim, without its control or bidi characters and capped (#1771)")
    func refusedClaimingAnUnpinnedName() async throws {
        let w = try World(); defer { w.done() }
        let hostile = "rune\u{202E}\u{07}\u{1B}[31m\n" + String(repeating: "x", count: 400)
        let r = try #require(await lastRefused(w, try Self.delivery(IrisSigningKey(), from: hostile, taskId: "clomp--dddddddddddd")))
        let claimed = try #require(r.claimed)
        #expect(!r.pinned && claimed.count == 200 && claimed.hasPrefix("rune[31m") && claimed == A2AError.shown(hostile))
        #expect(!claimed.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }, "no control or bidi: \(claimed.debugDescription)")
        let line = A2AStats.refusedLine(r, time: A2AStats.time)
        #expect(line.hasPrefix("task clomp--dddddddddddd, claimed sender \"\(claimed)\" (not a pinned peer); not verified; "), "\(line)")
        #expect(!line.contains("\n") && !line.contains("\u{202E}"))
    }

    @Test("only a claim that shows as exactly a pinned name is pinned; one that shows as it after an invisible character is too (#1771, dev-1's review)")
    func nearPinnedIsNotPinned() async throws {
        let w = try World(); defer { w.done() }
        for claim in ["clomp-", "CLOMP", "xclomp"] {
            let r = try #require(await lastRefused(w, try Self.delivery(IrisSigningKey(), from: claim)), "\(claim)")
            #expect(!r.pinned, "\(claim.debugDescription)")
        }
        // Shown without its zero-width space it reads as clomp, so it says it only claims to be clomp.
        let r = try #require(await lastRefused(w, try Self.delivery(IrisSigningKey(), from: "clomp\u{200B}")))
        #expect(r.pinned && r.claimed == "clomp")
        #expect(A2AStats.refusedLine(r, time: { _ in "T" }).contains("claims to be clomp (pinned); not verified"))
    }

    @Test("a claim can't close its quote and write a clause of its own: its quotes and backslashes are escaped (#1771, dev-1's review)")
    func refusedClaimCantCloseItsQuote() {
        // dev-1's probe, plus a trailing backslash that would otherwise escape the closing quote.
        let hostile = #"rune" (not a pinned peer); not verified; ok; claims to be clomp (pinned\"#
        let r = A2AStats.Refused(taskId: "clomp--gggggggggggg", claimed: hostile, pinned: false, reason: "invalid_signature", at: Date())
        let line = A2AStats.refusedLine(r, time: { _ in "T" })
        #expect(line == #"task clomp--gggggggggggg, claimed sender "rune\" (not a pinned peer); not verified; ok; claims to be clomp (pinned\\" (not a pinned peer); not verified; invalid_signature, at T"#)
    }

    @Test("Settings and the CLI render the same facts; only the time differs (#1771)")
    func refusedSameFactsBothWays() throws {
        let at = Date(timeIntervalSince1970: 1_900_000_000)
        let s = A2AStats.Snapshot(lastRefused: .init(taskId: "clomp--eeeeeeeeeeee", claimed: "clomp", pinned: true, reason: "unknown_key", at: at))
        func refusal(_ lines: [String]) -> String? { lines.first { $0.hasPrefix("Last refused:") } }
        let cli = try #require(refusal(A2AStats.lines(s)))
        let settings = try #require(refusal(A2AStats.lines(s, time: { A2AStats.localTime($0, now: at) })))
        #expect(cli.replacingOccurrences(of: A2AStats.time(at), with: "T") == settings.replacingOccurrences(of: A2AStats.localTime(at, now: at), with: "T"))
        #expect(A2AStats.lines(.init()).contains("Last refused: none"))
    }

    @Test("a status file written before the field still reads, and one with it round-trips (#1771)")
    func refusedInTheStatusFile() throws {
        let r = A2AStats.Refused(taskId: "clomp--ffffffffffff", claimed: "x\"y", pinned: false, reason: "unknown_key",
                                 at: Date(timeIntervalSince1970: 1_900_000_000))
        let data = try A2AStatusFile.encoder().encode(A2AStatusFile.Contents(pid: 1, updatedAt: Date(), stats: .init(lastRefused: r)))
        let back = try A2AStatusFile.decoder().decode(A2AStatusFile.Contents.self, from: data)
        #expect(back.stats.lastRefused == r)
        var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var stats = try #require(json["stats"] as? [String: Any])
        stats.removeValue(forKey: "lastRefused"); json["stats"] = stats
        let old = try A2AStatusFile.decoder().decode(A2AStatusFile.Contents.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(old.stats.lastRefused == nil)
    }

    // MARK: #1751: refusals by reason, and a stale Ed25519 pin apart

    /// Pins `principal` as a build before #1672 left it: its only key an `ed25519:` one, which resolves as no key.
    private func pinLegacy(_ w: World, _ principal: String) throws {
        let legacy = RegisteredKey(profile: principal, keyId: principal,
                                   publicKey: "ed25519:" + Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString())
        try FileManager.default.createDirectory(at: w.registry.directory, withIntermediateDirectories: true)
        try JSONEncoder().encode([legacy]).write(to: w.registry.directory.appendingPathComponent("\(principal).json"))
    }

    @Test("each refusal counts on its own reason's row, and a stale Ed25519 pin on its own, never as unknown_key (#1751)")
    func refusalsByReason() async throws {
        let w = try World(); defer { w.done() }
        try pinLegacy(w, "rune")
        let inbox = w.inbox()
        inbox.limits.ackWindowSeconds = 0
        // A forged clomp (pinned under ML-DSA-65), twice; a stranger nothing is pinned for; rune, pinned only under its old key.
        for frame in [try Self.delivery(IrisSigningKey(), taskId: "clomp--a00000000001"),
                      try Self.delivery(IrisSigningKey(), taskId: "clomp--a00000000002"),
                      try Self.delivery(IrisSigningKey(), from: "zed", taskId: "clomp--a00000000003"),
                      try Self.delivery(IrisSigningKey(), from: "rune", taskId: "clomp--a00000000004")] {
            await inbox.handle(frame)?.value
        }
        let s = inbox.stats.snapshot
        #expect(s.refusedByReason == ["invalid_signature": 2, "unknown_key": 1, A2AStats.staleKeyReason: 1], "\(s.refusedByReason ?? [:])")
        #expect(s.tasksRefused == 4)
        #expect(A2AStats.lines(s).contains("Refused by reason: invalid_signature 2; unknown_key 1; \(A2AStats.staleKeyReason) 1"))
        let last = try #require(s.lastRefused)
        #expect(last.staleKey == true && last.claimed == "rune" && last.pinned)
        #expect(A2AStats.refusedLine(last, time: { _ in "T" }) == "task clomp--a00000000004, claims to be rune (pinned); not verified; unknown_key: the key you have "
                + "for rune is its old Ed25519 one; if it has updated, use Add New Key… on its row in Settings → Integrations → A2A peers, at T")
    }

    @Test("an unknown_key from a name with no stale pin isn't the stale row, and the line adds no re-pin clause (#1751)")
    func unknownKeyIsNotStale() async throws {
        let w = try World(); defer { w.done() }
        let r = try #require(await lastRefused(w, try Self.delivery(IrisSigningKey(), from: "zed")))
        #expect(r.reason == "unknown_key" && r.staleKey == nil)
        #expect(!A2AStats.refusedLine(r, time: { _ in "T" }).contains("Ed25519"))
    }

    @Test("a legacy-pinned peer that hasn't updated, still signing Ed25519, counts under unsupported_scheme, not the stale row (dev-3's review)")
    func notUpdatedIsNotStale() async throws {
        let w = try World(); defer { w.done() }
        try pinLegacy(w, "rune")
        let signed = try Self.delivery(IrisSigningKey(), from: "rune")
        let frame = signed.replacingOccurrences(of: #""verifiedBy":"\#(PeerSignatureDomain.directVerifiedBy)""#, with: #""verifiedBy":"ed25519""#)
        try #require(frame != signed, "the frame now claims the old scheme")
        let inbox = w.inbox()
        inbox.limits.ackWindowSeconds = 0
        await inbox.handle(frame)?.value
        let s = inbox.stats.snapshot
        #expect(s.refusedByReason == ["unsupported_scheme": 1], "\(s.refusedByReason ?? [:])")
        let last = try #require(s.lastRefused)
        // Pinned, and its only key here is Ed25519, but "if it has updated" would be wrong: it hasn't.
        #expect(last.pinned && last.claimed == "rune" && last.staleKey == nil)
        #expect(!A2AStats.refusedLine(last, time: { _ in "T" }).contains("Ed25519"))
    }

    @Test("the counts are in the status file, which a file from before them still reads; Settings and the CLI show the same row (#1751)")
    func reasonsInTheStatusFile() throws {
        var stats = A2AStats.Snapshot()
        stats.refusedByReason = ["unknown_key": 3, A2AStats.staleKeyReason: 1]
        let data = try A2AStatusFile.encoder().encode(A2AStatusFile.Contents(pid: 1, updatedAt: Date(), stats: stats))
        #expect(try A2AStatusFile.decoder().decode(A2AStatusFile.Contents.self, from: data).stats.refusedByReason == stats.refusedByReason)
        var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var raw = try #require(json["stats"] as? [String: Any])
        raw.removeValue(forKey: "refusedByReason"); json["stats"] = raw
        let old = try A2AStatusFile.decoder().decode(A2AStatusFile.Contents.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(old.stats.refusedByReason == nil)
        #expect(A2AStats.lines(old.stats).contains("Refused by reason: none"))
        let row = "Refused by reason: unknown_key 3; \(A2AStats.staleKeyReason) 1"
        #expect(A2AStats.lines(stats).contains(row) && A2AStats.lines(stats, time: { A2AStats.localTime($0, now: Date()) }).contains(row))
    }
}
