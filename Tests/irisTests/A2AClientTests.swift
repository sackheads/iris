import Foundation
import Testing
import CryptoKit
@testable import IrisKit

/// #931 A2: the outbound client against a local fake gateway (`MockURLProtocol`, never the live one). Nothing in the
/// app calls the client until A2b, so the rules it carries are pinned here: every send signed, every received frame
/// verified and bound to its call, an unverifiable frame never a result, and every stream ending on a bound.
@Suite("A2A outbound client (#931 A2)", .timeLimit(.minutes(1)))
struct A2AClientTests {
    private static let base = URL(string: "https://gateway.test")!

    /// The peer's side: a key the registry pins for `clomp`, signing the events the fake gateway streams.
    private struct Peer {
        let key = IrisSigningKey()
        let profile = "clomp"

        func frame(_ payload: A2APayload, taskId: String, correlationId: String?, envelopeId: String = "env-\(UUID().uuidString.lowercased())",
                   from: String? = nil) throws -> String {
            let envelope = A2AEnvelope(envelopeId: envelopeId, correlationId: correlationId, taskId: taskId, ts: A2AClient.rfc3339(Date()),
                                       from: .init(session: from ?? profile, profile: from ?? profile), to: nil, payload: payload)
            let parts = PeerSigner(key: key).sign(envelopeBytes: try envelope.signedBytes(), principal: from ?? profile, keyId: nil)
            return String(decoding: try A2AWireFrame.bytes(for: parts), as: UTF8.self)
        }

        func status(_ state: String, final: Bool, taskId: String, correlationId: String?, envelopeId: String? = nil) throws -> String {
            try frame(.statusUpdate(A2AStatusUpdate(taskId: taskId, status: A2AStatus(state: state), isFinal: final)),
                      taskId: taskId, correlationId: correlationId, envelopeId: envelopeId ?? "env-\(UUID().uuidString.lowercased())")
        }

        func artifact(_ text: String, taskId: String, correlationId: String?) throws -> String {
            try frame(.artifactUpdate(A2AArtifactUpdate(taskId: taskId, contextId: nil,
                                                        artifact: A2AArtifact(artifactId: "art-1", name: "result", parts: [.text(text)]),
                                                        append: false, lastChunk: true)),
                      taskId: taskId, correlationId: correlationId)
        }
    }

    /// The gateway's own TaskDeadlineExpired status, as romar's `publishSupervisorFailure` writes it: flat, unsigned.
    private static func supervisorFailure(taskId: String, reason: String = "TaskDeadlineExpired") -> String {
        #"{"protocol":"a2a-jetstream/0.5","envelopeId":"sup-1","taskId":"\#(taskId)","ts":"\#(A2AClient.rfc3339(Date()))","from":{"session":"a2a-gateway","profile":"a2a-gateway"},"to":null,"identity":null,"authority":null,"kind":"status-update","payload":{"taskId":"\#(taskId)","status":{"state":"failed","message":{"role":"agent","messageId":"sup-x","parts":[{"kind":"text","text":"\#(reason)"}]}},"final":true}}"#
    }

    private static func sse(_ events: [(seq: UInt64, kind: String, data: String)]) -> String {
        events.map { "id: \($0.seq)\nevent: \($0.kind)\ndata: \($0.data)\n\n" }.joined() + ": keepalive\n\n"
    }

    /// The fake gateway: answers `message/send` for whatever task the signed frame names, and each `tasks/resubscribe`
    /// with the next scripted SSE body, built from the task the send named.
    private final class Gateway: @unchecked Sendable {
        typealias Script = (_ taskId: String, _ correlationId: String?) throws -> String
        private let lock = NSLock()
        private var scripts: [Script]
        private(set) var requests: [URLRequest] = []
        private(set) var sentEnvelope: A2AEnvelope?
        private(set) var sentFrame: SignedFrameParts?

        init(_ scripts: [Script]) { self.scripts = scripts }

        var resubscribes: [URLRequest] { lock.withLock { requests.filter { Self.method($0) == "tasks/resubscribe" } } }
        var all: [URLRequest] { lock.withLock { requests } }

        static func method(_ request: URLRequest) -> String? {
            (request.bodyData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })?["method"] as? String
        }

        func handle(_ request: URLRequest) throws -> (HTTPURLResponse, Data) {
            let body = try #require(request.bodyData.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] })
            let id = body["id"] as? String ?? ""
            lock.withLock { requests.append(request) }
            switch body["method"] as? String {
            case "message/send":
                let frame = try JSONSerialization.data(withJSONObject: try #require((body["params"] as? [String: Any])?["frame"]))
                let parts = try A2AWireFrame.parts(from: frame)
                let envelope = try A2AEnvelope.decode(parts.envelopeBytes)
                lock.withLock { sentEnvelope = envelope; sentFrame = parts }
                if let refused = FakeGatewayOwnership.refusal(taskId: envelope.taskId, url: request.url!) { return refused }
                let json = #"{"jsonrpc":"2.0","id":"\#(id)","result":{"kind":"task","id":"\#(envelope.taskId ?? "")","status":{"state":"submitted"}}}"#
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                        Data(json.utf8))
            case "tasks/resubscribe":
                let (envelope, script): (A2AEnvelope?, Script?) = lock.withLock { (sentEnvelope, scripts.isEmpty ? nil : scripts.removeFirst()) }
                let text = try script?(envelope?.taskId ?? "", envelope?.correlationId) ?? ""
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!,
                        Data(text.utf8))
            default:
                return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
        }
    }

    /// The rig's uptime: it moves only when the client pauses, by what it paused for, so a test reaches an ask's bound
    /// (a 300 s deadline, say) at once and can count the tries on the way (#1761).
    final class FakeUptime: @unchecked Sendable {
        private let lock = NSLock()
        private var t: Double = 1000
        private var _pauses: [Double] = []
        var pauses: [Double] { lock.withLock { _pauses } }
        var clock: UptimeClock { UptimeClock { [self] in lock.withLock { t } } }
        func pause(_ seconds: Double) { lock.withLock { _pauses.append(seconds); t += seconds } }
    }

    private struct Rig {
        let client: A2AClient
        let gateway: Gateway
        let peer: Peer
        let uptime: FakeUptime
        let dir: URL
        let remove: () -> Void
        func done() { remove(); try? FileManager.default.removeItem(at: dir) }
    }

    private static func rig(_ scripts: [Gateway.Script], principal: String = FakeGatewayOwnership.tokenPrincipal,
                            signingKey: (@Sendable () throws -> IrisSigningKey)? = nil,
                            limits: A2AClient.Limits = .init(idleSeconds: 30, reconnects: 2, undecidedRetries: 2, backoffSeconds: [0])) throws -> Rig {
        let peer = Peer()
        let gateway = Gateway(scripts)
        let (session, remove) = MockURLProtocol.scopedSession { try gateway.handle($0) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("a2a-client-\(UUID().uuidString)")
        let registry = PeerKeyRegistry(paths: IrisPaths(root: dir))
        try registry.enroll(RegisteredKey(profile: peer.profile, keyId: peer.profile, publicKey: peer.key.publicKeyWireString))
        let iris = IrisSigningKey()
        var client = A2AClient(transport: A2ATransport(baseURL: base, bearerToken: "tok", session: session), principal: principal,
                               signingKey: signingKey ?? { iris }, registry: registry)
        client.limits = limits
        let uptime = FakeUptime()
        client.clock = uptime.clock
        client.pause = { uptime.pause($0) }
        return Rig(client: client, gateway: gateway, peer: peer, uptime: uptime, dir: dir, remove: remove)
    }

    private static func collect(_ stream: AsyncThrowingStream<A2AEnvelope, Error>) async -> ([A2AEnvelope], Error?) {
        var got: [A2AEnvelope] = []
        do { for try await e in stream { got.append(e) } } catch { return (got, error) }
        return (got, nil)
    }

    // MARK: Send

    @Test("a send is one signed frame for the addressee, from Iris's principal, with a task id Iris minted and a deadline")
    func sendIsSigned() async throws {
        let r = try Self.rig([]); defer { r.done() }
        let sent = try await r.client.send(to: "clomp", .init(parts: [.text("summarize the NATS changes")], deadlineSeconds: 120))
        let envelope = try #require(r.gateway.sentEnvelope)
        let parts = try #require(r.gateway.sentFrame)
        #expect(parts.verifiedBy == "mldsa65" && parts.principal == "iris-dev")
        #expect(envelope.kind == "message" && envelope.to?.profile == "clomp" && envelope.from.profile == "iris-dev")
        let taskId = try #require(envelope.taskId)
        #expect(taskId.hasPrefix("iris-dev--") && r.client.isOwnTaskId(taskId) && sent.task.id == taskId)
        #expect(sent.outstanding == OutstandingRequest(addressee: "clomp", taskId: envelope.taskId!, correlationId: envelope.correlationId))
        #expect(envelope.deadline != nil && envelope.envelopeId.unicodeScalars.count >= 16)
        guard case .message(let message) = envelope.payload else { Issue.record("not a message"); return }
        #expect(message.parts == [.text("summarize the NATS changes")])
    }

    @Test("the signed `to` names the addressee by session as well as profile: romar's relay drops an .in task whose to.session isn't the subject's addressee (#1739)")
    func signedToNamesSession() async throws {
        let r = try Self.rig([]); defer { r.done() }
        _ = try await r.client.send(to: "clomp", .init(parts: [.text("ping")], deadlineSeconds: 60))
        let to = try #require(r.gateway.sentEnvelope?.to)
        #expect(to.session == "clomp" && to.profile == "clomp")
    }

    @Test("a message Iris can't sign is never sent: it throws before any request")
    func noUnsignedSend() async throws {
        struct NoKey: Error {}
        let r = try Self.rig([], signingKey: { throw NoKey() }); defer { r.done() }
        await #expect(throws: A2AClientError.cannotSign("NoKey()")) {
            _ = try await r.client.send(to: "clomp", .init(parts: [.text("hi")]))
        }
        let (got, error) = await Self.collect(r.client.stream(to: "clomp", .init(parts: [.text("hi")])))
        #expect(got.isEmpty && error as? A2AClientError == .cannotSign("NoKey()"))
        #expect(r.gateway.all.isEmpty, "nothing reached the gateway")
    }

    @Test("a minted task id is the gateway's grammar with this Iris's own principal as its prefix, and random",
          arguments: ["iris", "iris-dev"])
    func taskIds(principal: String) {
        let ids = (0..<50).map { _ in A2AClient.mintTaskId(principal: principal) }
        #expect(ids.allSatisfy { $0.hasPrefix(principal + "--") && A2AClient.isOwnTaskId($0, principal: principal) })
        #expect(ids.allSatisfy { $0.count == principal.count + 26 })
        #expect(Set(ids).count == 50)
    }

    @Test("each principal accepts only its own task ids, never the other's, nor a malformed one (#1664)")
    func ownTaskIdsOnly() {
        let hex = "0123456789abcdef01234567"
        #expect(A2AClient.isOwnTaskId("iris--" + hex, principal: "iris"))
        #expect(A2AClient.isOwnTaskId("iris-dev--" + hex, principal: "iris-dev"))
        #expect(!A2AClient.isOwnTaskId("iris-dev--" + hex, principal: "iris"))
        #expect(!A2AClient.isOwnTaskId("iris--" + hex, principal: "iris-dev"))
        // A principal that is a prefix of another's: `iris` never takes `iris--dev`'s task.
        #expect(!A2AClient.isOwnTaskId("iris--dev--" + hex, principal: "iris"))
        #expect(!A2AClient.isOwnTaskId("clomp--" + hex, principal: "iris"))
        #expect(!A2AClient.isOwnTaskId("iris--" + hex.uppercased(), principal: "iris"))
        #expect(!A2AClient.isOwnTaskId("iris--" + hex.dropLast(), principal: "iris"))
        #expect(!A2AClient.isOwnTaskId("iris--" + hex + "0", principal: "iris"))
    }

    @Test("the fake gateway refuses a task another principal minted with the gateway's own 403, as the live check saw (#1664)")
    func gatewayOwnership() async throws {
        let r = try Self.rig([], principal: "iris"); defer { r.done() }
        await #expect(throws: A2AError.http(status: 403, message: "taskId does not belong to principal iris-dev")) {
            try await r.client.send(to: "clomp", .init(parts: [.text("hi")]))
        }
        #expect(A2AError.http(status: 403, message: "taskId does not belong to principal iris-dev").errorDescription
                == "The A2A gateway answered HTTP 403: taskId does not belong to principal iris-dev.")
    }

    @Test("a principal can't hold a double or trailing dash, so no principal's ids read as another's at the gateway's first `--` (#1664)")
    func principalGrammar() {
        // `iris` is a reserved role name, but it's the installed app's principal, so it must pass.
        for good in ["iris", "iris-dev", "a2", "build-01-x", A2AIdentity.defaultPrincipal(.release), A2AIdentity.defaultPrincipal(.dev)] {
            #expect(A2AIdentity.isValidPrincipal(good), "\(good)")
        }
        for bad in ["iris--dev", "iris-", "-iris", "Iris", "iris dev", "", "iris\u{0}", "\u{0131}ris", String(repeating: "a", count: 33)] {
            #expect(!A2AIdentity.isValidPrincipal(bad), "\(bad)")
        }
        let name = "iris-1664-\(UUID().uuidString)"
        let store = UserDefaults(suiteName: name)!
        defer { store.removePersistentDomain(forName: name); IrisDefaults.removeSuiteFile(named: name, in: IrisDefaults.preferencesDirectory) }
        let config = ConfigManager(store: store)
        let before = config.a2aPrincipal
        config.a2aPrincipal = "iris--dev"
        #expect(config.a2aPrincipal == before, "refused, the old one kept")
        store.set("iris--dev", forKey: "A2A_PRINCIPAL")
        #expect(ConfigManager(store: store).a2aPrincipal == A2AIdentity.defaultPrincipal(), "a saved one that can't be is the default")
    }

    @Test("the ownership 403 says the token is for another principal than the one this Iris signs as (#1664, dev-1's nit)")
    func tokenMismatchHint() {
        let refused = A2AError.http(status: 403, message: "taskId does not belong to principal iris")
        let shown = A2ARender.failure(refused, peer: "clomp", principal: "iris-dev")
        #expect(shown.contains("The gateway token is for iris, but this Iris signs as iris-dev"), "\(shown)")
        #expect(A2ARender.tokenMismatch(refused, principal: "iris") == nil, "same name: no claim of a mismatch")
        #expect(A2ARender.tokenMismatch(A2AError.http(status: 403, message: "taskId does not belong to principal Bad Name"), principal: "iris") == nil)
        #expect(A2ARender.tokenMismatch(A2AError.http(status: 500, message: "taskId does not belong to principal iris"), principal: "iris-dev") == nil)
        #expect(!A2ARender.failure(refused, peer: "clomp").contains("token is for"), "no principal given: no hint")
    }

    @Test("a client refuses to send, get or cancel under another principal's task id, before any request (#1664)")
    func refusesOthersTaskIds() async throws {
        let r = try Self.rig([]); defer { r.done() }
        let theirs = A2AClient.mintTaskId(principal: "iris")
        await #expect(throws: A2AError.self) { try await r.client.send(to: "clomp", .init(parts: [.text("hi")], taskId: theirs)) }
        await #expect(throws: A2AError.self) { try await r.client.get(theirs, at: "clomp") }
        await #expect(throws: A2AError.self) { try await r.client.cancel(theirs, at: "clomp") }
        #expect(r.gateway.all.isEmpty, "nothing reached the gateway")
    }

    // MARK: Stream

    @Test("the stream resubscribes from the task's start, so an event published before it opened is read, and ends on a verified final")
    func happyPath() async throws {
        var peer: Peer?
        let r = try Self.rig([{ t, c in
            Self.sse([(1, "status-update", try peer!.status("working", final: false, taskId: t, correlationId: c)),
                      (2, "artifact-update", try peer!.artifact("Here are the changes", taskId: t, correlationId: c)),
                      (3, "status-update", try peer!.status("completed", final: true, taskId: t, correlationId: c))])
        }]); defer { r.done() }
        peer = r.peer
        let (got, error) = await Self.collect(r.client.stream(to: "clomp", .init(parts: [.text("hi")])))
        #expect(error == nil, "\(String(describing: error))")
        #expect(got.map(\.kind) == ["status-update", "artifact-update", "status-update"])
        let resubscribe = try #require(r.gateway.resubscribes.first)
        #expect(resubscribe.value(forHTTPHeaderField: "Last-Event-ID") == nil, "from the start, never past an event")
        #expect(resubscribe.value(forHTTPHeaderField: "Accept") == "text/event-stream")
        #expect(r.gateway.resubscribes.count == 1)
    }

    @Test("a terminal state ends the stream even when the peer leaves final out")
    func terminalWithoutFinal() async throws {
        var peer: Peer?
        let r = try Self.rig([{ t, c in Self.sse([(1, "status-update", try peer!.status("completed", final: false, taskId: t, correlationId: c))]) }])
        defer { r.done() }
        peer = r.peer
        let (got, error) = await Self.collect(r.client.stream(to: "clomp", .init(parts: [.text("hi")])))
        #expect(error == nil && got.count == 1 && r.gateway.resubscribes.count == 1)
    }

    @Test("a forged event, one from another peer and one replayed from another call each end the stream, and nothing after is read")
    func refusedFrames() async throws {
        let stranger = Peer()
        let other = A2AClient.mintTaskId(principal: "iris-dev")
        let cases: [(String, (Peer, String, String?) throws -> String, String)] = [
            ("an unknown key", { _, t, c in try stranger.status("completed", final: true, taskId: t, correlationId: c) }, "invalid_signature"),
            ("another task (a replay from another call)", { p, _, c in try p.status("completed", final: true, taskId: other, correlationId: c) },
             "events_request_mismatch"),
            ("another peer", { _, t, c in try stranger.frame(.statusUpdate(A2AStatusUpdate(taskId: t, status: A2AStatus(state: "completed"), isFinal: true)),
                                                              taskId: t, correlationId: c, from: "rune") }, "unknown_key"),
        ]
        for (name, forge, reason) in cases {
            var peer: Peer?
            let r = try Self.rig([{ t, c in
                Self.sse([(1, "status-update", try forge(peer!, t, c)),
                          (2, "status-update", try peer!.status("completed", final: true, taskId: t, correlationId: c))])
            }])
            peer = r.peer
            let (got, error) = await Self.collect(r.client.stream(to: "clomp", .init(parts: [.text("hi")])))
            #expect(got.isEmpty, "\(name): nothing yielded")
            guard case .verificationFailed(let who, let why, _) = error as? A2AStreamError else { Issue.record("\(name): \(String(describing: error))"); r.done(); continue }
            #expect(who == "clomp" && why == reason, "\(name)")
            #expect(r.gateway.resubscribes.count == 1, "\(name): no reconnect")
            r.done()
        }
    }

    @Test("a redelivered frame is yielded once")
    func redelivery() async throws {
        var peer: Peer?
        let r = try Self.rig([{ t, c in
            let working = try peer!.status("working", final: false, taskId: t, correlationId: c, envelopeId: "env-redelivered-0001")
            return Self.sse([(1, "status-update", working), (2, "status-update", working),
                             (3, "status-update", try peer!.status("completed", final: true, taskId: t, correlationId: c))])
        }]); defer { r.done() }
        peer = r.peer
        let (got, error) = await Self.collect(r.client.stream(to: "clomp", .init(parts: [.text("hi")])))
        #expect(error == nil && got.count == 2)
    }

    @Test("a drop reconnects from the last decided frame: verified or dropped as unverifiable, never past one")
    func resumesFromTheCursor() async throws {
        var peer: Peer?
        let r = try Self.rig([
            { t, c in Self.sse([(4, "status-update", try peer!.status("working", final: false, taskId: t, correlationId: c)),
                                (5, "status-update", #"{"protocol":"a2a-jetstream/0.5","identity":null,"kind":"status-update","payload":{"status":{"state":"working"}}}"#)]) },
            { t, c in Self.sse([(6, "status-update", try peer!.status("completed", final: true, taskId: t, correlationId: c))]) },
        ]); defer { r.done() }
        peer = r.peer
        let (got, error) = await Self.collect(r.client.stream(to: "clomp", .init(parts: [.text("hi")])))
        #expect(error == nil && got.count == 2)
        #expect(r.gateway.resubscribes.map { $0.value(forHTTPHeaderField: "Last-Event-ID") } == [nil, "5"])
    }

    @Test("a frame whose check can't be decided holds the cursor, and is fetched again after the backoff (seen set full)")
    func undecidedHoldsTheCursor() async throws {
        var peer: Peer?
        let full = Once()
        let r = try Self.rig([
            { t, c in Self.sse([(1, "status-update", try peer!.status("working", final: false, taskId: t, correlationId: c)),
                                (2, "status-update", try peer!.status("completed", final: true, taskId: t, correlationId: c))]) },
            { t, c in Self.sse([(2, "status-update", try peer!.status("completed", final: true, taskId: t, correlationId: c))]) },
        ])
        defer { r.done() }
        peer = r.peer
        let registry = r.client.registry
        var client = r.client
        let seen = CallSeenSet()
        client.verifyOverride = { parts, context in
            let envelope = try A2AEnvelope.decode(parts.envelopeBytes)
            if Self.isFinal(envelope), full.first() { throw PeerVerificationError(reason: .seenSetFull, envelopeId: envelope.envelopeId) }
            return try PeerSignatureVerifier(registry: registry, seenSet: seen).verifyAndAdmit(parts, context: context, decode: A2AEnvelope.decode)
        }
        let (got, error) = await Self.collect(client.stream(to: "clomp", .init(parts: [.text("hi")])))
        #expect(error == nil && got.count == 2)
        #expect(r.gateway.resubscribes.map { $0.value(forHTTPHeaderField: "Last-Event-ID") } == [nil, "1"], "not past the undecided frame")
    }

    @Test("a caller defect from the verifier ends the stream as an Iris bug, with no reconnect")
    func verifierDefect() async throws {
        var peer: Peer?
        let r = try Self.rig([{ t, c in Self.sse([(1, "status-update", try peer!.status("working", final: false, taskId: t, correlationId: c))]) }])
        defer { r.done() }
        peer = r.peer
        var client = r.client
        client.verifyOverride = { _, _ in throw VerifierUsageError(message: "outstanding on inbox") }
        let (got, error) = await Self.collect(client.stream(to: "clomp", .init(parts: [.text("hi")])))
        #expect(got.isEmpty && error as? A2AStreamError == .implementationDefect("outstanding on inbox"))
        #expect(r.gateway.resubscribes.count == 1)
    }

    // MARK: An unsigned failure is a hint (#1761)

    /// Anyone who can get a frame relayed can write the gateway's unsigned failure, so it no longer ends an ask: the ask
    /// keeps following, at `hintBackoffSeconds`, until a verified answer or its own bound.
    @Test("the gateway's unsigned TaskDeadlineExpired and nothing after: the ask runs to its own bound, naming the claim, at 15 s between tries")
    func supervisorThenNothingRunsToBound() async throws {
        let r = try Self.rig([{ t, _ in Self.sse([(7, "status-update", Self.supervisorFailure(taskId: t))]) }],
                             limits: .init())
        defer { r.done() }
        let hints = A2AInboxTests.Box<[(A2AUnverifiedClaim?, Date)]>([])
        var client = r.client
        client.onHint = { claim, until in hints.mutate { $0.append((claim, until)) } }
        let asked = Date()
        let (got, error) = await Self.collect(client.stream(to: "clomp", .init(parts: [.text("hi")])))
        #expect(got.isEmpty)
        let claim = A2AUnverifiedClaim(state: "failed", reason: "TaskDeadlineExpired", isFinal: true)
        // The minder's review: the likely reason is shown while the ask waits, once, with when it gives up.
        #expect(hints.value.count == 1 && hints.value.first?.0 == claim, "once, over about 22 tries: \(hints.value.count)")
        if let until = hints.value.first?.1 { #expect(abs(until.timeIntervalSince(asked) - 330) < 5, "the deadline and its grace: \(until)") }
        #expect(error as? A2AStreamError == .timedOut(dropped: .init(unsigned: 1), claim: claim), "\(String(describing: error))")
        let shown = (error as? A2AStreamError)?.errorDescription ?? ""
        #expect(shown.contains("No verified answer arrived before the task's deadline")
                && shown.contains("failed: TaskDeadlineExpired (the gateway's claim, unverified)"), "\(shown)")
        // 300 s and 30 s of grace, at 15 s a try: about 22 resubscribes, where the 4 s backoff would make about 80.
        #expect((20...23).contains(r.gateway.resubscribes.count), "\(r.gateway.resubscribes.count) resubscribes")
        let pauses = r.uptime.pauses
        #expect(pauses.dropLast().allSatisfy { $0 == 15 } && (pauses.last ?? 0) <= 15, "\(pauses)")
        #expect(abs(pauses.reduce(0, +) - 330) < 1, "the ask ran to its bound: \(pauses.reduce(0, +)) s")
    }

    @Test("a fresh unsigned failure on every reconnect still shows one progress line per ask (dev-3's review)")
    func hintOncePerAsk() async throws {
        // Each resubscribe brings a new unsigned final, past the cursor: the hint is set again each time, the line once.
        let scripts: [Gateway.Script] = (0..<4).map { i in { t, _ in Self.sse([(UInt64(7 + i), "status-update", Self.supervisorFailure(taskId: t))]) } }
        let r = try Self.rig(scripts, limits: .init())
        defer { r.done() }
        let hints = A2AInboxTests.Box<Int>(0)
        var client = r.client
        client.onHint = { _, _ in hints.mutate { $0 += 1 } }
        let (_, error) = await Self.collect(client.stream(to: "clomp", .init(parts: [.text("hi")])))
        guard case .timedOut(let dropped, _)? = error as? A2AStreamError else { Issue.record("\(String(describing: error))"); return }
        #expect(dropped == .init(unsigned: 4), "four unsigned finals were read")
        #expect(hints.value == 1, "one line per ask: \(hints.value)")
    }

    @Test("an unsigned failure, flat or relayed, and then the peer's verified answer: the ask completes", arguments: ["flat", "relayed"])
    func hintThenRealAnswer(_ shape: String) async throws {
        var peer: Peer?
        let r = try Self.rig([
            { t, _ in
                // A peer that can publish on the task can write this as well as the gateway can: "PeerOffline", from a2a-gateway.
                let flat = Self.supervisorFailure(taskId: t, reason: "PeerOffline")
                let frame = shape == "flat" ? flat
                    : #"{"identity":{"verifiedBy":"a2a-gateway","principal":"clomp"},"envelopeBytes":"\#(Data(flat.utf8).base64EncodedString())"}"#
                return Self.sse([(7, "status-update", frame)])
            },
            { t, c in Self.sse([(8, "status-update", try peer!.status("working", final: false, taskId: t, correlationId: c)),
                                (9, "status-update", try peer!.status("completed", final: true, taskId: t, correlationId: c))]) },
        ], limits: .init())
        defer { r.done() }
        peer = r.peer
        let hints = A2AInboxTests.Box<Int>(0)
        var client = r.client
        client.onHint = { _, _ in hints.mutate { $0 += 1 } }
        let (got, error) = await Self.collect(client.stream(to: "clomp", .init(parts: [.text("hi")])))
        #expect(error == nil, "\(String(describing: error))")
        #expect(got.map { Self.state($0) } == ["working", "completed"], "the forged failure ended nothing")
        #expect(hints.value == 1, "the hint was shown while it waited")
        #expect(r.gateway.resubscribes.map { $0.value(forHTTPHeaderField: "Last-Event-ID") } == [nil, "7"])
        #expect(r.uptime.pauses == [15], "one try after the hint, at its backoff")
    }

    @Test("verified progress after a hint clears it: a stream cut after that gives up after its reconnects, not at the bound (dev-3's review)")
    func verifiedProgressClearsTheHint() async throws {
        var peer: Peer?
        let r = try Self.rig([
            { t, _ in Self.sse([(7, "status-update", Self.supervisorFailure(taskId: t))]) },
            { t, c in Self.sse([(8, "status-update", try peer!.status("working", final: false, taskId: t, correlationId: c))]) },
        ], limits: .init(idleSeconds: 30, reconnects: 2, undecidedRetries: 2, backoffSeconds: [1, 2, 4]))
        defer { r.done() }
        peer = r.peer
        let (got, error) = await Self.collect(r.client.stream(to: "clomp", .init(parts: [.text("hi")])))
        #expect(got.map { Self.state($0) } == ["working"])
        guard case .endedWithoutVerifiedResult? = error as? A2AStreamError else { Issue.record("\(String(describing: error))"); return }
        #expect(r.uptime.pauses == [15, 1, 2], "the hint's 15 s once, then the usual backoff: \(r.uptime.pauses)")
    }

    @Test("a close with no hint still gives up after its reconnects, at the usual backoff")
    func closeWithoutHintGivesUp() async throws {
        let r = try Self.rig([], limits: .init(idleSeconds: 30, reconnects: 2, undecidedRetries: 2, backoffSeconds: [1, 2, 4]))
        defer { r.done() }
        let hints = A2AInboxTests.Box<Int>(0)
        var client = r.client
        client.onHint = { _, _ in hints.mutate { $0 += 1 } }
        let (_, error) = await Self.collect(client.stream(to: "clomp", .init(parts: [.text("hi")])))
        #expect(hints.value == 0, "no hint, no progress line")
        #expect(error as? A2AStreamError == .endedWithoutVerifiedResult(dropped: .init(), claim: nil))
        #expect(r.uptime.pauses == [1, 2], "\(r.uptime.pauses)")
    }

    // MARK: A failure the gateway signed (#1761, slice B)

    /// A `.supervisor` failure as romar#597's `publishSupervisorFailure` writes it: a final `failed` status-update from
    /// `a2a-gateway`, with a correlation id the gateway minted, in the detached ML-DSA-65 frame signed as `a2a-gateway`.
    private static func gatewayFailure(_ key: IrisSigningKey, taskId: String, reason: String = "PeerOffline", from: String = "a2a-gateway",
                                       state: String = "failed", final: Bool = true, ts: Date = Date()) throws -> String {
        let message = A2AMessage(role: "agent", messageId: "sup-\(UUID().uuidString.lowercased())", contextId: nil, taskId: taskId,
                                 parts: [.text(reason)], metadata: nil)
        let envelope = A2AEnvelope(envelopeId: "sup-\(UUID().uuidString.lowercased())", correlationId: "corr-minted-by-the-gateway",
                                   taskId: taskId, ts: A2AClient.rfc3339(ts), from: .init(session: from, profile: from), to: nil,
                                   payload: .statusUpdate(A2AStatusUpdate(taskId: taskId, status: A2AStatus(state: state, message: message),
                                                                          isFinal: final)))
        let parts = PeerSigner(key: key).sign(envelopeBytes: try envelope.signedBytes(), principal: "a2a-gateway", keyId: nil)
        return String(decoding: try A2AWireFrame.bytes(for: parts), as: UTF8.self)
    }

    private static func pinned(_ key: IrisSigningKey) -> @Sendable () -> MLDSA65.PublicKey? {
        let wire = key.publicKeyWireString
        return { PeerKeyRegistry.parsePublicKey(wire) }
    }

    @Test("a final failure the gateway signed, under its pinned key: the ask ends at once, naming it, with no reconnect")
    func signedGatewayFailureEnds() async throws {
        let gateway = IrisSigningKey()
        let r = try Self.rig([{ t, _ in Self.sse([(7, "status-update", try Self.gatewayFailure(gateway, taskId: t))]) }], limits: .init())
        defer { r.done() }
        var client = r.client
        client.gatewayKey = Self.pinned(gateway)
        let (got, error) = await Self.collect(client.stream(to: "clomp", .init(parts: [.text("hi")])))
        #expect(got.isEmpty)
        #expect(error as? A2AStreamError == .gatewayFailed(reason: "PeerOffline"), "\(String(describing: error))")
        #expect((error as? A2AStreamError)?.errorDescription == "The gateway ended the task: PeerOffline (signed by the gateway).")
        #expect(r.gateway.resubscribes.count == 1 && r.uptime.pauses.isEmpty, "at once")
    }

    /// Each is the gateway's name on a frame that doesn't verify as its own failure for this ask: a hint, so the peer's
    /// verified answer after it still lands, and never a verification failure that ends the ask.
    enum GatewayHint: String, CaseIterable, Sendable {
        case noKeyPinned, otherKey, otherTask, otherProfile, notFinal, notFailed, stale, future61s, otherScheme
    }

    @Test("the gateway's name on a frame that isn't its verified failure for this ask is only a hint", arguments: GatewayHint.allCases)
    func gatewayNameIsAHint(_ hint: GatewayHint) async throws {
        let gateway = IrisSigningKey()
        // The peer's own answer is stamped with the real clock, so the hint's frame is timed against it too.
        let now = Date()
        var peer: Peer?
        let r = try Self.rig([
            { t, _ in
                let frame: String = try {
                    switch hint {
                    case .noKeyPinned: return try Self.gatewayFailure(gateway, taskId: t, ts: now)
                    case .otherKey: return try Self.gatewayFailure(IrisSigningKey(), taskId: t, ts: now)
                    case .otherTask: return try Self.gatewayFailure(gateway, taskId: "iris-dev--000000000000000000000000", ts: now)
                    case .otherProfile: return try Self.gatewayFailure(gateway, taskId: t, from: "clomp", ts: now)
                    case .notFinal: return try Self.gatewayFailure(gateway, taskId: t, final: false, ts: now)
                    case .notFailed: return try Self.gatewayFailure(gateway, taskId: t, state: "completed", ts: now)
                    case .stale: return try Self.gatewayFailure(gateway, taskId: t, ts: now.addingTimeInterval(-24 * 3600 - 1))
                    case .future61s: return try Self.gatewayFailure(gateway, taskId: t, ts: now.addingTimeInterval(61))
                    case .otherScheme:
                        let flat = Data(Self.supervisorFailure(taskId: t, reason: "PeerOffline").utf8).base64EncodedString()
                        return #"{"identity":{"verifiedBy":"ed25519","principal":"a2a-gateway","sig":"AAAA"},"envelopeBytes":"\#(flat)"}"#
                    }
                }()
                return Self.sse([(7, "status-update", frame)])
            },
            { t, c in Self.sse([(8, "status-update", try peer!.status("completed", final: true, taskId: t, correlationId: c))]) },
        ], limits: .init())
        defer { r.done() }
        peer = r.peer
        var client = r.client
        client.now = { now }
        if hint != .noKeyPinned { client.gatewayKey = Self.pinned(gateway) }
        let (got, error) = await Self.collect(client.stream(to: "clomp", .init(parts: [.text("hi")])))
        #expect(error == nil, "\(hint): \(String(describing: error))")
        #expect(got.map { Self.state($0) } == ["completed"], "\(hint)")
    }

    @Test("the skew edge: a gateway failure 60 s in the future still ends the ask; 61 s is a hint (above)")
    func gatewayFailureSkewEdge() async throws {
        let gateway = IrisSigningKey()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let r = try Self.rig([{ t, _ in Self.sse([(7, "status-update", try Self.gatewayFailure(gateway, taskId: t, ts: now.addingTimeInterval(60)))]) }],
                             limits: .init())
        defer { r.done() }
        var client = r.client
        client.now = { now }
        client.gatewayKey = Self.pinned(gateway)
        let (_, error) = await Self.collect(client.stream(to: "clomp", .init(parts: [.text("hi")])))
        #expect(error as? A2AStreamError == .gatewayFailed(reason: "PeerOffline"), "\(String(describing: error))")
    }

    @Test("the staleness edge: 24 h old still ends the ask; a second more is a hint (above)")
    func gatewayFailureStaleEdge() async throws {
        let gateway = IrisSigningKey()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let r = try Self.rig([{ t, _ in Self.sse([(7, "status-update", try Self.gatewayFailure(gateway, taskId: t, ts: now.addingTimeInterval(-24 * 3600)))]) }],
                             limits: .init())
        defer { r.done() }
        var client = r.client
        client.now = { now }
        client.gatewayKey = Self.pinned(gateway)
        let (_, error) = await Self.collect(client.stream(to: "clomp", .init(parts: [.text("hi")])))
        #expect(error as? A2AStreamError == .gatewayFailed(reason: "PeerOffline"), "\(String(describing: error))")
    }

    @Test("the gateway's verifier knows only the gateway key, under its own name: never a peer's frame signed with it")
    func gatewayVerifierKnowsOnlyTheGateway() throws {
        let gateway = IrisSigningKey()
        let verifier = PeerSignatureVerifier(gatewayKey: try #require(PeerKeyRegistry.parsePublicKey(gateway.publicKeyWireString)),
                                             seenSet: CallSeenSet())
        let envelope = A2AEnvelope(envelopeId: "env-\(UUID().uuidString.lowercased())", correlationId: nil, taskId: "iris-dev--1",
                                   ts: A2AClient.rfc3339(Date()), from: .init(session: "clomp", profile: "clomp"), to: nil,
                                   payload: .statusUpdate(A2AStatusUpdate(taskId: "iris-dev--1", status: A2AStatus(state: "failed"), isFinal: true)))
        let parts = PeerSigner(key: gateway).sign(envelopeBytes: try envelope.signedBytes(), principal: "clomp", keyId: nil)
        let context = VerificationContext(selfProfile: "iris-dev", channel: .events,
                                          outstanding: OutstandingRequest(addressee: "clomp", taskId: "iris-dev--1", correlationId: nil), now: Date())
        #expect(throws: PeerVerificationError(reason: .unknownKey, envelopeId: nil)) {
            _ = try verifier.verifyAndAdmit(parts, context: context, decode: A2AEnvelope.decode)
        }
    }

    @Test("an ask that ends on its deadline logs one line with its task, peer and deadline: the gateway's TaskDeadlineExpired, or Iris's own bound (#1744)")
    func deadlineLogged() async throws {
        let seen = A2AInboxTests.Box<[A2ALog.DeadlinePassed]>([])
        let record: @Sendable (A2ALog.DeadlinePassed) -> Void = { e in seen.mutate { $0.append(e) } }

        let r = try Self.rig([{ t, _ in Self.sse([(7, "status-update", Self.supervisorFailure(taskId: t))]) }]); defer { r.done() }
        let gateway = A2ALog.$recordDeadline.withValue(record) { r.client.stream(to: "clomp", .init(parts: [.text("hi")])) }
        _ = await Self.collect(gateway)
        #expect(seen.value.map(\.when) == ["at the gateway (TaskDeadlineExpired)"], "\(seen.value)")
        #expect(seen.value.first?.peer == "clomp" && seen.value.first?.taskId.hasPrefix("iris-dev--") == true)
        #expect(seen.value.first.map { ISO8601DateFormatter().date(from: $0.deadline) != nil } == true, "an RFC 3339 deadline")

        let (session, _, remove) = Hanging.session(); defer { remove() }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("a2a-client-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let iris = IrisSigningKey()
        var client = A2AClient(transport: A2ATransport(baseURL: Self.base, bearerToken: "t", session: session), principal: "iris-dev",
                               signingKey: { iris }, registry: PeerKeyRegistry(paths: IrisPaths(root: dir)))
        client.limits = .init(idleSeconds: 30, reconnects: 2, undecidedRetries: 2, backoffSeconds: [0], graceSeconds: 0.3)
        client.pause = { _ in }
        let stats = A2AStats()
        client.stats = stats
        let bound = A2ALog.$recordDeadline.withValue(record) { client.stream(to: "clomp", .init(parts: [.text("hi")], deadlineSeconds: 1)) }
        _ = await Self.collect(bound)
        #expect(seen.value.map(\.when) == ["at the gateway (TaskDeadlineExpired)", "with no verified answer"], "\(seen.value)")
        // #1747: kept for Settings and the status file too, the peer named in the clear.
        #expect(stats.snapshot.lastDeadline.map { [$0.peer, $0.when] } == ["clomp", "with no verified answer"])
        #expect(stats.snapshot.lastDeadline?.taskId == seen.value.last?.taskId)
    }

    @Test("a relay attestation mid-stream is dropped as unverified, never a failed signature, and the verified end still lands (dev-2)")
    func relayAttestationIsUnverified() async throws {
        var peer: Peer?
        let r = try Self.rig([{ t, c in
            let flat = Data(Self.supervisorFailure(taskId: t, reason: "IrisDisconnectedBeforeCompletion").utf8)
            let attested = #"{"identity":{"verifiedBy":"a2a-gateway","principal":"clomp"},"envelopeBytes":"\#(flat.base64EncodedString())"}"#
            return Self.sse([(1, "status-update", try peer!.status("working", final: false, taskId: t, correlationId: c)),
                             (2, "status-update", attested),
                             (3, "status-update", try peer!.status("completed", final: true, taskId: t, correlationId: c))])
        }]); defer { r.done() }
        peer = r.peer
        let (got, error) = await Self.collect(r.client.stream(to: "clomp", .init(parts: [.text("hi")])))
        #expect(error == nil, "\(String(describing: error))")
        #expect(got.count == 2, "the attestation isn't yielded")
    }

    @Test("an ask that ends unverified says which kinds of frame it ignored: signed as the gateway, relayed and unsigned apart (#1751, #1797)")
    func droppedFramesByKind() async throws {
        let r = try Self.rig([{ t, _ in
            let relayed = Data(Self.supervisorFailure(taskId: t, reason: "IrisDisconnectedBeforeCompletion").utf8)
            let attested = #"{"identity":{"verifiedBy":"a2a-gateway","principal":"clomp"},"envelopeBytes":"\#(relayed.base64EncodedString())"}"#
            // Signed as a2a-gateway but not final, and with no gateway key pinned: a hint, never the end (#1761).
            let named = try Self.gatewayFailure(IrisSigningKey(), taskId: t, final: false)
            // The unsigned final comes first, so the close after the last frame isn't a hint's and the ask gives up.
            return Self.sse([(1, "status-update", Self.supervisorFailure(taskId: t, reason: "x")), (2, "status-update", attested),
                             (3, "status-update", named)])
        }]); defer { r.done() }
        let (_, error) = await Self.collect(r.client.stream(to: "clomp", .init(parts: [.text("hi")])))
        let claim = A2AUnverifiedClaim(state: "failed", reason: "PeerOffline", isFinal: false)
        #expect(error as? A2AStreamError == .endedWithoutVerifiedResult(dropped: .init(unsigned: 1, relayed: 1, named: 1), claim: claim),
                "\(String(describing: error))")
        #expect((error as? A2AStreamError)?.errorDescription?.contains(
            "1 status signed as the gateway, 1 gateway relay and 1 unsigned gateway status ignored.") == true,
                "\(String(describing: (error as? A2AStreamError)?.errorDescription))")
    }

    @Test("the dropped-frame note names each kind in the singular and plural, and nothing when none were dropped (#1751)", arguments: [
        (A2ADroppedFrames(), nil as String?), (A2ADroppedFrames(unsigned: 1), "1 unsigned gateway status"),
        (A2ADroppedFrames(relayed: 2), "2 gateway relays"), (A2ADroppedFrames(unsigned: 3, relayed: 1), "1 gateway relay and 3 unsigned gateway statuses"),
        (A2ADroppedFrames(named: 1), "1 status signed as the gateway"),
        (A2ADroppedFrames(unsigned: 1, relayed: 1, named: 2), "2 statuses signed as the gateway, 1 gateway relay and 1 unsigned gateway status"),
    ])
    func droppedShown(_ dropped: A2ADroppedFrames, _ shown: String?) {
        #expect(dropped.shown == shown)
        #expect(A2AStreamError.timedOut(dropped: dropped, claim: nil).errorDescription
                == "No verified answer arrived before the task's deadline" + (shown.map { "; \($0) ignored." } ?? "."))
    }

    /// #1751 (the 12-14 scope's label): every frame kept as a claim is the gateway's, so "(the gateway's claim, unverified)"
    /// is right. A peer's frame under a scheme this Iris doesn't verify is refused by name, never kept as a claim.
    @Test("a peer frame signed under another scheme is refused by name, never shown as the gateway's claim (#1751)")
    func otherSchemeIsNeverAGatewayClaim() async throws {
        let r = try Self.rig([{ t, c in
            let bytes = Data(Self.supervisorFailure(taskId: t, reason: "spoof").utf8)
            return Self.sse([(1, "status-update", #"{"identity":{"verifiedBy":"ed25519","principal":"clomp","sig":"AA=="},"envelopeBytes":"\#(bytes.base64EncodedString())"}"#)])
        }]); defer { r.done() }
        let (_, error) = await Self.collect(r.client.stream(to: "clomp", .init(parts: [.text("hi")])))
        guard case .unsupportedScheme? = error as? A2AStreamError else { Issue.record("\(String(describing: error))"); return }
        #expect((error as? A2AStreamError)?.errorDescription?.contains("the gateway's claim") == false)
    }

    /// romar's `submitted` echo, as the real gateway sends it when the addressee acks: flat, with its own attestation
    /// block and no `envelopeBytes` (#1739).
    private static let attestedSubmitted = #"{"protocol":"a2a-jetstream/0.4","envelopeId":"e1","taskId":"iris-dev--1","ts":"2026-12-13T20:53:44Z","from":{"session":"clomp","profile":"clomp"},"identity":{"verifiedBy":"a2a-gateway","principal":"clomp","tokenId":"t-clomp","sig":null},"authority":{"tier":"guest"},"kind":"status-update","payload":{"taskId":"iris-dev--1","status":{"state":"submitted"},"final":false}}"#

    @Test("a frame with no envelope bytes is dropped only for the gateway's exact attestation; any other scheme is refused, and a flat frame with no identity stays an unverified claim (#1739)",
          arguments: [
            (attestedSubmitted, "attestation"),
            (attestedSubmitted.replacingOccurrences(of: #""verifiedBy":"a2a-gateway""#, with: #""verifiedBy":"ed25519""#), "refused"),
            (attestedSubmitted.replacingOccurrences(of: #""verifiedBy":"a2a-gateway""#, with: #""verifiedBy":"ml-dsa-65""#), "refused"),
            (attestedSubmitted.replacingOccurrences(of: #""verifiedBy":"a2a-gateway""#, with: #""verifiedBy":"mldsa65""#), "refused"),
            (attestedSubmitted.replacingOccurrences(of: #""verifiedBy":"a2a-gateway""#, with: #""verifiedBy":"A2A-Gateway""#), "refused"),
            (attestedSubmitted.replacingOccurrences(of: #""verifiedBy":"a2a-gateway""#, with: #""verifiedBy":"""#), "refused"),
            (#"{"identity":{"principal":"clomp"},"payload":{"status":{"state":"completed"},"final":true}}"#, "refused"),
            (supervisorFailure(taskId: "iris-dev--1"), "unverified"),
          ])
    func noBytesByScheme(frame: String, expected: String) throws {
        let r = try Self.rig([]); defer { r.done() }
        let decided = r.client.decide(.init(seq: 1, event: "status-update", data: frame),
                                      outstanding: .init(addressee: "clomp", taskId: "iris-dev--1", correlationId: "c"),
                                      verify: { _, _ in throw CocoaError(.featureUnsupported) })
        switch decided {
        case .attestation: #expect(expected == "attestation", "\(decided)")
        case .unverified: #expect(expected == "unverified", "\(decided)")
        case .refused: #expect(expected == "refused", "\(decided)")
        default: Issue.record("not an expected decision: \(decided)")
        }
    }

    @Test("romar's attested frames with no bytes, a submitted echo or a final failed, are dropped between a peer's working and completed, and the ask completes (#1739)",
          arguments: [attestedSubmitted,
                      attestedSubmitted.replacingOccurrences(of: #""status":{"state":"submitted"},"final":false"#,
                                                             with: #""status":{"state":"failed"},"final":true"#)])
    func attestedSubmittedEchoIsDropped(attested: String) async throws {
        #expect(attested.contains(#""verifiedBy":"a2a-gateway""#))
        var peer: Peer?
        let r = try Self.rig([{ t, c in
            Self.sse([(1, "status-update", attested.replacingOccurrences(of: "iris-dev--1", with: t)),
                      (2, "status-update", try peer!.status("working", final: false, taskId: t, correlationId: c)),
                      (3, "status-update", try peer!.status("completed", final: true, taskId: t, correlationId: c))])
        }]); defer { r.done() }
        peer = r.peer
        let (got, error) = await Self.collect(r.client.stream(to: "clomp", .init(parts: [.text("hi")])))
        #expect(error == nil, "\(String(describing: error))")
        #expect(got.count == 2, "only the peer's verified frames are yielded")
    }

    @Test("each frame of an answer that isn't verified logs one line with its shape and why, never its text; a verified frame logs nothing, and the ask ends as it did (#1748)")
    func unverifiedFramesLogged() async throws {
        let seen = A2AInboxTests.Box<[A2ALog.UnverifiedFrame]>([])
        let record: @Sendable (A2ALog.UnverifiedFrame) -> Void = { f in seen.mutate { $0.append(f) } }
        var peer: Peer?
        let r = try Self.rig([{ t, c in
            let working = try peer!.status("working", final: false, taskId: t, correlationId: c)
            let relayed = Data(Self.supervisorFailure(taskId: t, reason: "the secret plan").utf8).base64EncodedString()
            return Self.sse([
                (1, "status-update", Self.supervisorFailure(taskId: t, reason: "the secret plan")),
                (2, "status-update", #"{"identity":{"verifiedBy":"a2a-gateway","principal":"clomp"},"envelopeBytes":"\#(relayed)"}"#),
                (3, "status-update", Self.attestedSubmitted.replacingOccurrences(of: "iris-dev--1", with: t)),
                (4, "artifact-update", working),
                (5, "status-update", try peer!.status("completed", final: true, taskId: t, correlationId: c))])
        }]); defer { r.done() }
        peer = r.peer
        let stream = A2ALog.$recordFrame.withValue(record) { r.client.stream(to: "clomp", .init(parts: [.text("hi")])) }
        let (got, error) = await Self.collect(stream)
        #expect(error == nil && got.count == 2, "it ends as before, on the peer's verified frames: \(String(describing: error))")
        let lines = seen.value
        #expect(lines.map(\.eventId) == ["1", "2", "3"], "one line per unverified frame, none for a verified one: \(lines)")
        #expect(lines.map(\.shape) == ["flat, no identity", "bytes, verifiedBy=a2a-gateway", "no bytes, verifiedBy=a2a-gateway"],
                "\(lines.map(\.shape))")
        #expect(lines.map(\.decision) == ["ignored", "ignored", "dropped"])
        #expect(lines.map(\.kind) == ["status", "status", "status"])
        #expect(lines.allSatisfy { $0.peer == "clomp" && $0.taskId.hasPrefix("iris-dev--") })
        let all = lines.map { "\($0)" }.joined()
        #expect(!all.contains("secret plan") && !all.contains("working"), "no payload and no peer-written text: \(all)")
    }

    @Test("a refused frame logs one line too, with the verifier's reason and never the frame's text (dev-3's #1750 review)",
          arguments: ["no bytes", "bad signature", "other scheme"])
    func refusedFrameLogged(case kind: String) async throws {
        let seen = A2AInboxTests.Box<[A2ALog.UnverifiedFrame]>([])
        let record: @Sendable (A2ALog.UnverifiedFrame) -> Void = { f in seen.mutate { $0.append(f) } }
        var peer: Peer?
        let r = try Self.rig([{ t, c in
            let frame: String
            if kind == "no bytes" {
                frame = #"{"identity":{"verifiedBy":"ed25519","principal":"clomp","sig":"AA=="},"payload":{"status":{"state":"failed","message":{"parts":[{"kind":"text","text":"the secret plan"}]}},"final":true}}"#
            } else if kind == "other scheme" {
                // The peer's signed frame, its text the secret, under a hostile scheme name (#1672's unsupported_scheme).
                let signed = try peer!.status("the secret plan", final: true, taskId: t, correlationId: c)
                frame = signed.replacingOccurrences(of: #""verifiedBy":"mldsa65""#, with: #""verifiedBy":"x\" the secret plan""#)
            } else {
                // The peer's own signed frame, its text the secret, under a signature that isn't the peer's.
                let signed = try peer!.status("the secret plan", final: true, taskId: t, correlationId: c)
                let object = try #require(JSONSerialization.jsonObject(with: Data(signed.utf8)) as? [String: Any])
                var identity = try #require(object["identity"] as? [String: Any])
                identity["sig"] = Data(repeating: 7, count: 64).base64EncodedString()
                var forged = object
                forged["identity"] = identity
                frame = String(decoding: try JSONSerialization.data(withJSONObject: forged), as: UTF8.self)
            }
            return Self.sse([(1, "status-update", frame)])
        }]); defer { r.done() }
        peer = r.peer
        let stream = A2ALog.$recordFrame.withValue(record) { r.client.stream(to: "clomp", .init(parts: [.text("hi")])) }
        let (_, error) = await Self.collect(stream)
        switch (kind, error as? A2AStreamError) {
        case ("other scheme", .unsupportedScheme?), (_, .verificationFailed?): break
        default: Issue.record("\(String(describing: error))"); return
        }
        let lines = seen.value
        #expect(lines.count == 1 && lines.first?.decision == "refused", "\(lines)")
        #expect(lines.first?.shape == ["no bytes": "no bytes, verifiedBy=ed25519", "bad signature": "bytes, verifiedBy=mldsa65",
                                       "other scheme": "bytes, verifiedBy=<18 chars, not a scheme name>"][kind])
        #expect(kind != "other scheme" || lines.first?.reason == "unsupported_scheme", "\(lines)")
        #expect(lines.first.map { !$0.reason.isEmpty && !"\($0)".contains("secret plan") } == true, "\(lines)")
    }

    @Test("#1672: a frame with envelope bytes is verified only under mldsa65; ed25519 or an unknown scheme is refused by name, and the gateway's relay stays an unverified claim",
          arguments: [("mldsa65", "verified"), ("ed25519", "unsupported ed25519"), ("x-quantum-9", "unsupported x-quantum-9"),
                      (#"x\" the secret plan"#, "unsupported <18 chars, not a scheme name>"), ("ML-DSA-65", "unsupported ML-DSA-65"),
                      ("a2a-gateway", "unverified")])
    func withBytesByScheme(scheme: String, expected: String) throws {
        let r = try Self.rig([]); defer { r.done() }
        let signed = try r.peer.status("completed", final: true, taskId: "iris-dev--1", correlationId: "c")
        let frame = signed.replacingOccurrences(of: #""verifiedBy":"mldsa65""#, with: #""verifiedBy":"\#(scheme)""#)
        #expect(scheme == "mldsa65" || frame != signed, "precondition: the label was replaced")
        let verifyCalls = A2AInboxTests.Box(0)
        let decided = r.client.decide(.init(seq: 1, event: "status-update", data: frame),
                                      outstanding: .init(addressee: "clomp", taskId: "iris-dev--1", correlationId: "c"),
                                      verify: { parts, _ in
                                          verifyCalls.mutate { $0 += 1 }
                                          return try JSONDecoder().decode(A2AEnvelope.self, from: parts.envelopeBytes)
                                      })
        switch decided {
        case .verified: #expect(expected == "verified", "\(decided)")
        case .unsupportedScheme(let shown, let claimsAddressee):
            #expect(expected == "unsupported \(shown)" && claimsAddressee, "\(decided)")
        case .unverified: #expect(expected == "unverified", "\(decided)")
        default: Issue.record("not an expected decision: \(decided)")
        }
        #expect(verifyCalls.value == (expected == "verified" ? 1 : 0), "only an mldsa65 frame reaches the verifier")
    }

    @Test("#1672: a peer's own completed status relabelled verifiedBy ed25519 ends the ask, saying the peer needs to upgrade")
    func ed25519LabelIsNeverVerified() async throws {
        var peer: Peer?
        let r = try Self.rig([{ t, c in
            let signed = try peer!.status("completed", final: true, taskId: t, correlationId: c)
            let relabelled = signed.replacingOccurrences(of: #""verifiedBy":"mldsa65""#, with: #""verifiedBy":"ed25519""#)
            #expect(relabelled != signed, "precondition: the label was replaced")
            return Self.sse([(1, "status-update", relabelled)])
        }]); defer { r.done() }
        peer = r.peer
        let (got, error) = await Self.collect(r.client.stream(to: "clomp", .init(parts: [.text("hi")])))
        #expect(got.isEmpty, "nothing under the old scheme is yielded")
        #expect(error as? A2AStreamError == .unsupportedScheme(peer: "clomp", scheme: "ed25519", claimsAddressee: true), "\(String(describing: error))")
        #expect((error as? A2AStreamError)?.errorDescription?.hasPrefix("clomp signs with ed25519; this Iris verifies only ML-DSA-65 (the peer needs to upgrade).") == true)
    }

    @Test("#1672: an other-scheme frame on the answer that names another signer isn't blamed on the peer (dev-1's #1752 review)")
    func otherSchemeFromAnotherSignerIsNotBlamedOnThePeer() async throws {
        var peer: Peer?
        let r = try Self.rig([{ t, c in
            let signed = try peer!.status("completed", final: true, taskId: t, correlationId: c)
            let object = try #require(JSONSerialization.jsonObject(with: Data(signed.utf8)) as? [String: Any])
            var identity = try #require(object["identity"] as? [String: Any])
            identity["verifiedBy"] = "ed25519"
            identity["principal"] = "mallory"
            var forged = object
            forged["identity"] = identity
            return Self.sse([(1, "status-update", String(decoding: try JSONSerialization.data(withJSONObject: forged), as: UTF8.self))])
        }]); defer { r.done() }
        peer = r.peer
        let (_, error) = await Self.collect(r.client.stream(to: "clomp", .init(parts: [.text("hi")])))
        #expect(error as? A2AStreamError == .unsupportedScheme(peer: "clomp", scheme: "ed25519", claimsAddressee: false), "\(String(describing: error))")
        let text = (error as? A2AStreamError)?.errorDescription ?? ""
        #expect(text.hasPrefix("A frame on clomp's answer is signed with ed25519") && !text.contains("mallory") && !text.contains("needs to upgrade"), "\(text)")
    }

    @Test("#1753: unknown_key from a peer whose only key here is its old Ed25519 one is still refused, and the message says to re-pin it; with no such row it's the plain refusal",
          arguments: [true, false])
    func staleEd25519KeyIsNamed(legacyRow: Bool) async throws {
        var peer: Peer?
        let r = try Self.rig([{ t, c in Self.sse([(1, "status-update", try peer!.status("completed", final: true, taskId: t, correlationId: c))]) }])
        defer { r.done() }
        peer = r.peer
        try r.client.registry.removePrincipal(r.peer.profile)
        if legacyRow {
            let legacy = RegisteredKey(profile: r.peer.profile, keyId: r.peer.profile,
                                       publicKey: "ed25519:" + Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString())
            try FileManager.default.createDirectory(at: r.client.registry.directory, withIntermediateDirectories: true)
            try JSONEncoder().encode([legacy]).write(to: r.client.registry.directory.appendingPathComponent("\(r.peer.profile).json"))
        }
        let (got, error) = await Self.collect(r.client.stream(to: "clomp", .init(parts: [.text("hi")])))
        #expect(got.isEmpty, "the peer's frame is still refused")
        if legacyRow {
            guard case .staleKey(peer: "clomp", _) = error as? A2AStreamError else { Issue.record("\(String(describing: error))"); return }
            let text = (error as? A2AStreamError)?.errorDescription ?? ""
            #expect(text.contains("old Ed25519 one") && text.contains("Settings → Integrations → A2A peers") && text.contains("none of it is trusted"), "\(text)")
        } else {
            guard case .verificationFailed(peer: "clomp", reason: "unknown_key", _) = error as? A2AStreamError else {
                Issue.record("\(String(describing: error))"); return
            }
        }
    }

    @Test("#1753: unknown_key on a frame that names another signer is the plain refusal, even with the addressee pinned only under Ed25519 (dev-1)")
    func staleKeyOnlyForTheAddresseesOwnFrame() async throws {
        var peer: Peer?
        let r = try Self.rig([{ t, c in
            Self.sse([(1, "status-update", try peer!.frame(.statusUpdate(A2AStatusUpdate(taskId: t, status: A2AStatus(state: "completed"), isFinal: true)),
                                                           taskId: t, correlationId: c, from: "mallory"))])
        }])
        defer { r.done() }
        peer = r.peer
        try r.client.registry.removePrincipal(r.peer.profile)
        let legacy = RegisteredKey(profile: r.peer.profile, keyId: r.peer.profile,
                                   publicKey: "ed25519:" + Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString())
        try FileManager.default.createDirectory(at: r.client.registry.directory, withIntermediateDirectories: true)
        try JSONEncoder().encode([legacy]).write(to: r.client.registry.directory.appendingPathComponent("\(r.peer.profile).json"))
        let (got, error) = await Self.collect(r.client.stream(to: "clomp", .init(parts: [.text("hi")])))
        #expect(got.isEmpty)
        guard case .verificationFailed(peer: "clomp", reason: "unknown_key", _) = error as? A2AStreamError else {
            Issue.record("mallory's frame isn't clomp's stale key: \(String(describing: error))"); return
        }
    }

    @Test("#1753: a stale-key lookup is a lookup: an ML-DSA-65 key beside the Ed25519 one, or an unreadable registry, reads as no")
    func holdsOnlyLegacyKeyIsALookup() throws {
        let r = try Self.rig([]); defer { r.done() }
        #expect(!A2AClient.holdsOnlyLegacyKey(r.client.registry, for: r.peer.profile), "only an ML-DSA-65 key")
        let legacy = RegisteredKey(profile: r.peer.profile, keyId: "old",
                                   publicKey: "ed25519:" + Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString())
        let file = r.client.registry.directory.appendingPathComponent("\(r.peer.profile).json")
        var rows = try JSONDecoder().decode([RegisteredKey].self, from: Data(contentsOf: file))
        rows.append(legacy)
        try JSONEncoder().encode(rows).write(to: file)
        #expect(!A2AClient.holdsOnlyLegacyKey(r.client.registry, for: r.peer.profile), "both: the ML-DSA-65 one is there")
        try JSONEncoder().encode([legacy]).write(to: file)
        #expect(A2AClient.holdsOnlyLegacyKey(r.client.registry, for: r.peer.profile))
        try Data("not json".utf8).write(to: file)
        #expect(!A2AClient.holdsOnlyLegacyKey(r.client.registry, for: r.peer.profile))
        #expect(!A2AClient.holdsOnlyLegacyKey(r.client.registry, for: "../etc"))
    }

    @Test("a frame with an identity but no envelope bytes is refused, not taken for the gateway's flat status (dev-1)")
    func identityWithoutBytesIsRefused() async throws {
        let r = try Self.rig([{ _, _ in
            Self.sse([(1, "status-update", #"{"identity":{"verifiedBy":"mldsa65","principal":"clomp","sig":"AA=="},"payload":{"status":{"state":"failed"},"final":true}}"#)])
        }]); defer { r.done() }
        let (got, error) = await Self.collect(r.client.stream(to: "clomp", .init(parts: [.text("hi")])))
        #expect(got.isEmpty)
        guard case .verificationFailed = error as? A2AStreamError else { Issue.record("\(String(describing: error))"); return }
    }

    @Test("an SSE event over 1 MiB across its data lines is refused (dev-1)")
    func eventCap() async throws {
        let line = "data: " + String(repeating: "a", count: 300 * 1024) + "\n"
        let big = "id: 1\nevent: status-update\n" + String(repeating: line, count: 4) + "\n"
        let (session, remove) = MockURLProtocol.scopedSession { request in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!, Data(big.utf8))
        }
        defer { remove() }
        let transport = A2ATransport(baseURL: Self.base, bearerToken: "t", session: session)
        var error: Error?
        do { for try await _ in transport.events(addressee: "clomp", method: "tasks/resubscribe", params: ["id": "iris--1"], lastEventId: nil,
                                                idleSeconds: 30, boundUptime: UptimeClock.live.now() + 30) {} } catch let e { error = e }
        #expect(error as? A2AError == .responseTooLarge)
    }

    @Test("verified progress resets the reconnect count, so a long task survives more drops than the limit in total (dev-2)")
    func reconnectsResetOnProgress() async throws {
        var peer: Peer?
        let drop: Gateway.Script = { t, c in Self.sse([(UInt64.random(in: 1...1_000_000), "status-update",
                                                       try peer!.status("working", final: false, taskId: t, correlationId: c))]) }
        let r = try Self.rig([drop, drop, drop, drop, { t, c in
            Self.sse([(2_000_000, "status-update", try peer!.status("completed", final: true, taskId: t, correlationId: c))])
        }]); defer { r.done() }
        peer = r.peer
        let (got, error) = await Self.collect(r.client.stream(to: "clomp", .init(parts: [.text("hi")])))
        #expect(error == nil, "\(String(describing: error))")
        #expect(got.count == 5 && r.gateway.resubscribes.count == 5, "four drops with progress between, past a limit of two")
    }

    @Test("a supervisor frame dressed up as signed is still refused")
    func forgedSupervisor() async throws {
        let r = try Self.rig([{ t, _ in
            let flat = Data(Self.supervisorFailure(taskId: t).utf8)
            let dressed = #"{"identity":{"verifiedBy":"mldsa65","principal":"clomp","sig":"\#(Data(repeating: 7, count: 64).base64EncodedString())"},"envelopeBytes":"\#(flat.base64EncodedString())"}"#
            return Self.sse([(1, "status-update", dressed)])
        }]); defer { r.done() }
        let (got, error) = await Self.collect(r.client.stream(to: "clomp", .init(parts: [.text("hi")])))
        #expect(got.isEmpty)
        guard case .verificationFailed(_, let reason, _) = error as? A2AStreamError else { Issue.record("\(String(describing: error))"); return }
        #expect(reason == "invalid_signature")
    }

    // MARK: Bounds

    @Test("a stream with no frames at all ends at its bound with a typed error, never a hang")
    func endsAtTheBound() async throws {
        let (session, scope, remove) = Hanging.session(); defer { remove() }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("a2a-client-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let iris = IrisSigningKey()
        var client = A2AClient(transport: A2ATransport(baseURL: Self.base, bearerToken: "t", session: session), principal: "iris-dev",
                               signingKey: { iris }, registry: PeerKeyRegistry(paths: IrisPaths(root: dir)))
        client.limits = .init(idleSeconds: 30, reconnects: 2, undecidedRetries: 2, backoffSeconds: [0], graceSeconds: 0.3)
        client.pause = { _ in }
        let started = TestClock.now()
        let (got, error) = await Self.collect(client.stream(to: "clomp", .init(parts: [.text("hi")], deadlineSeconds: 1)))
        #expect(got.isEmpty && error as? A2AStreamError == .timedOut(dropped: .init(), claim: nil))
        #expect(TestClock.seconds(since: started) < 10)
        #expect(Hanging.resubscribes(scope) == 1)
    }

    @Test("a quiet connection is a dropped one: it reconnects, and gives up after its reconnects with no verified result")
    func idleReconnects() async throws {
        let (session, scope, remove) = Hanging.session(); defer { remove() }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("a2a-client-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let iris = IrisSigningKey()
        var client = A2AClient(transport: A2ATransport(baseURL: Self.base, bearerToken: "t", session: session), principal: "iris-dev",
                               signingKey: { iris }, registry: PeerKeyRegistry(paths: IrisPaths(root: dir)))
        client.limits = .init(idleSeconds: 0.2, reconnects: 2, undecidedRetries: 2, backoffSeconds: [0])
        // The client's own reconnects, counted where it makes them: `pause` runs once before each. The mock's count of
        // loads isn't exact: on a busy runner the idle watchdog can cancel a reconnect before its load starts (#1532).
        let reconnects = Counter()
        client.pause = { _ in reconnects.add() }
        let (got, error) = await Self.collect(client.stream(to: "clomp", .init(parts: [.text("hi")])))
        #expect(got.isEmpty && error as? A2AStreamError == .endedWithoutVerifiedResult(dropped: .init(), claim: nil))
        #expect(reconnects.count == 2, "two reconnects after the first try, then it gives up")
        #expect((1...3).contains(Hanging.resubscribes(scope)), "never more loads than tries")
    }

    // MARK: Card

    @Test("the agent card is a GET of the addressee's well-known path, with the token; a bad addressee is refused first")
    func agentCard() async throws {
        let box = Box()
        let (session, remove) = MockURLProtocol.scopedSession { request in
            box.add(request)
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                    Data(#"{"name":"clomp","version":"0.4.0","capabilities":{"streaming":true}}"#.utf8))
        }
        defer { remove() }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("a2a-client-\(UUID().uuidString)")
        let iris = IrisSigningKey()
        let client = A2AClient(transport: A2ATransport(baseURL: Self.base, bearerToken: "tok", session: session), principal: "iris-dev",
                               signingKey: { iris }, registry: PeerKeyRegistry(paths: IrisPaths(root: dir)))
        let card = try await client.agentCard("clomp")
        #expect(card.name == "clomp" && card.capabilities?.streaming == true)
        let request = try #require(box.all.first)
        #expect(request.url?.absoluteString == "https://gateway.test/a2a/clomp/.well-known/agent-card.json")
        #expect(request.httpMethod == "GET" && request.value(forHTTPHeaderField: "Authorization") == "Bearer tok")
        await #expect(throws: A2AError.invalidAddressee("../v1")) { _ = try await client.agentCard("../v1") }
        #expect(box.all.count == 1)
    }

    // MARK: Helpers

    private static func state(_ envelope: A2AEnvelope) -> String? {
        if case .statusUpdate(let update) = envelope.payload { return update.status.state }
        return nil
    }

    private static func isFinal(_ envelope: A2AEnvelope) -> Bool {
        if case .statusUpdate(let update) = envelope.payload { return update.isFinal }
        return false
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var used = false
        func first() -> Bool { lock.withLock { defer { used = true }; return !used } }
    }

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var requests: [URLRequest] = []
        func add(_ request: URLRequest) { lock.withLock { requests.append(request) } }
        var all: [URLRequest] { lock.withLock { requests } }
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func add() { lock.withLock { n += 1 } }
        var count: Int { lock.withLock { n } }
    }

    /// Answers `message/send` with a task and every `tasks/resubscribe` with an open stream that never sends a byte or
    /// finishes, until the client gives it up.
    final class Hanging: URLProtocol, @unchecked Sendable {
        private static let lock = NSLock()
        nonisolated(unsafe) private static var counts: [String: Int] = [:]
        static let header = "X-Iris-Hanging-Scope"

        static func session() -> (URLSession, String, () -> Void) {
            let scope = UUID().uuidString
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [Hanging.self]
            config.httpAdditionalHeaders = [header: scope]
            return (URLSession(configuration: config), scope, { _ = lock.withLock { counts.removeValue(forKey: scope) } })
        }

        static func resubscribes(_ scope: String) -> Int { lock.withLock { counts[scope] ?? 0 } }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}

        override func startLoading() {
            let body = request.bodyData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let id = body?["id"] as? String ?? ""
            if body?["method"] as? String == "message/send" {
                let frame = (body?["params"] as? [String: Any])?["frame"]
                let taskId = frame.flatMap { try? JSONSerialization.data(withJSONObject: $0) }
                    .flatMap { try? A2AWireFrame.parts(from: $0) }.flatMap { try? A2AEnvelope.decode($0.envelopeBytes) }?.taskId ?? ""
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data(#"{"jsonrpc":"2.0","id":"\#(id)","result":{"kind":"task","id":"\#(taskId)","status":{"state":"submitted"}}}"#.utf8))
                client?.urlProtocolDidFinishLoading(self)
                return
            }
            if let scope = request.value(forHTTPHeaderField: Self.header) { Self.lock.withLock { Self.counts[scope, default: 0] += 1 } }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        }
    }
}
