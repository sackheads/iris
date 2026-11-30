import Foundation

/// #931 B1: Iris's inbox at the A2A gateway. While it runs, it holds `GET /v1/agents/iris/inbox` open, heartbeats every
/// 15 s, and decides every `task-delivery` within the gateway's 5 s ack window (romar iris-client-spec §4). Nothing a
/// peer sends runs in B1: a verified task is handed to `onHeld` (the owner's Inbox) and answered with a signed
/// `rejected` status saying it was held.
///
/// Every delivery is decided in this order (the plan's Task 4 table):
/// - **Verified** (`PeerSignatureVerifier` on the `.inbox` channel, which records the envelope id in the persisted
///   seen-set first, so delivery is at most once): acked, held, and answered.
/// - **A duplicate**: acked and dropped, never answered twice.
/// - **Refused** for a romar reason (a bad signature, an unknown key, an unsigned frame, …): acked and answered with a
///   signed `rejected` naming the reason. It's acked because an un-acked delivery fails the task and signs Iris off.
/// - **Undecided** (the key registry or seen-set unreadable, a peer over its seen-set bound): retried a few times
///   inside the ack window, then refused as undecided.
/// - **A defect** in Iris's own call to the verifier: not acked, and reported.
/// - **No readable task id**: nothing can be acked or answered, so it's dropped and logged.
/// A delivery whose ack the gateway refuses (409: its 5 s window passed, or the caller cancelled) is dropped unheld.
final class A2AInbox: @unchecked Sendable {
    struct Limits: Sendable {
        var heartbeatSeconds: Double = 15
        /// No byte for this long, the gateway's 15 s keepalive included: the connection is dropped and reopened.
        var idleSeconds: Double = 45
        /// Waits before each reconnect, the last repeating (romar §4.6: 1 s, 2 s, 5 s, then 15 s).
        var backoffSeconds: [Double] = [1, 2, 5, 15]
        /// Re-checks of an undecided frame, and the wait before each, inside the gateway's 5 s ack window.
        var undecidedRetries = 3
        var undecidedPauseSeconds: Double = 0.5
        /// How long after an undecided frame arrives its retries may run, leaving the rest of the 5 s window to the ack.
        var undecidedBudgetSeconds: Double = 1.5
        /// An ack's whole request, inside the gateway's 5 s window.
        var ackTimeoutSeconds: Double = 4
    }

    /// A verified task, as the owner's Inbox shows it.
    struct Held: Sendable, Equatable {
        let peer: String
        let envelope: A2AEnvelope
        let message: A2AMessage
    }

    /// Where the inbox stands, for Settings.
    enum Status: Sendable, Equatable {
        case stopped
        case connecting
        case connected
        /// Reconnecting after a drop; `why` is shown.
        case retrying(String)
        /// Stopped for good until started again: the gateway refused the token or the principal.
        case failed(String)
    }

    let transport: A2ATransport
    /// The principal this build signs as; the recipient the verifier binds every delivery to.
    let principal: String
    let signingKey: @Sendable () throws -> IrisSigningKey
    let verifier: PeerSignatureVerifier
    var limits = Limits()
    var now: @Sendable () -> Date = { Date() }
    var clock: UptimeClock = .live
    let pause: @Sendable (Double) async throws -> Void
    let onHeld: @Sendable (Held) async -> Void
    var onStatus: @Sendable (Status) -> Void = { _ in }
    var onDefect: @Sendable (String) -> Void = { _ in }

    private let lock = NSLock()
    private var loop: Task<Void, Never>?
    private var heartbeat: DispatchSourceTimer?

    init(transport: A2ATransport, principal: String, signingKey: @escaping @Sendable () throws -> IrisSigningKey,
         registry: PeerKeyRegistry, seenSet: SeenSetStore, pause: @escaping @Sendable (Double) async throws -> Void,
         onHeld: @escaping @Sendable (Held) async -> Void) {
        self.transport = transport
        self.principal = principal
        self.signingKey = signingKey
        self.verifier = PeerSignatureVerifier(registry: registry, seenSet: seenSet)
        self.pause = pause
        self.onHeld = onHeld
    }

    // MARK: Lifecycle

    var isRunning: Bool { lock.withLock { loop != nil } }

    /// Opens the inbox and keeps it open, reconnecting after a drop, until `stop`. A second start does nothing.
    func start() {
        lock.withLock {
            guard loop == nil else { return }
            loop = Task { [self] in await run() }
        }
    }

    /// Closes the inbox. With `signOff`, tells the gateway first (`DELETE /v1/agents/iris/inbox`), so it marks Iris
    /// offline at once instead of after its 30 s heartbeat window (sleep and quit, romar §4.5).
    func stop(signOff: Bool) async {
        let running = lock.withLock { () -> Task<Void, Never>? in defer { loop = nil }; return loop }
        stopHeartbeat()
        running?.cancel()
        if signOff { try? await transport.deleteInbox() }
        onStatus(.stopped)
    }

    private func run() async {
        var attempt = 0
        while !Task.isCancelled {
            onStatus(attempt == 0 ? .connecting : .retrying(lastDrop))
            do {
                var connected = false
                for try await event in transport.inboxEvents(idleSeconds: limits.idleSeconds, clock: clock) {
                    if event.event == A2ATransport.openEvent, !connected {
                        connected = true
                        attempt = 0
                        startHeartbeat()
                        onStatus(.connected)
                    }
                    guard event.event == "task-delivery" else { continue }
                    await handle(event.data)
                }
                lastDrop = "the gateway closed the inbox"
            } catch is CancellationError {
                break
            } catch let error as A2AError {
                if case .http(let status, _) = error, status == 401 || status == 403 {
                    stopHeartbeat()
                    onStatus(.failed((error as LocalizedError).errorDescription ?? "the gateway refused Iris's token"))
                    lock.withLock { loop = nil }
                    return
                }
                lastDrop = error.errorDescription ?? "\(error)"
            } catch {
                lastDrop = A2AError.shown("\(error)")
            }
            stopHeartbeat()
            guard !Task.isCancelled else { break }
            let waits = limits.backoffSeconds
            let wait = waits.isEmpty ? 0 : waits[min(attempt, waits.count - 1)]
            attempt += 1
            do { try await pause(wait) } catch { break }
        }
        stopHeartbeat()
    }

    private var lastDrop: String {
        get { lock.withLock { _lastDrop } }
        set { lock.withLock { _lastDrop = newValue } }
    }
    private var _lastDrop = ""

    // MARK: Heartbeat

    /// Every `heartbeatSeconds` on a dispatch timer (Invariant 4), never `Task.sleep`. B1 runs nothing, so no task is
    /// ever active.
    func startHeartbeat() {
        stopHeartbeat()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "iris.a2a.inbox-heartbeat"))
        timer.schedule(deadline: .now(), repeating: limits.heartbeatSeconds)
        let transport = transport
        timer.setEventHandler {
            Task { _ = try? await transport.postAgent(["heartbeat"], body: Data(#"{"activeTaskIds":[]}"#.utf8)) }
        }
        lock.withLock { heartbeat = timer }
        timer.resume()
    }

    private func stopHeartbeat() {
        let timer = lock.withLock { () -> DispatchSourceTimer? in defer { heartbeat = nil }; return heartbeat }
        timer?.cancel()
    }

    // MARK: One delivery

    /// Where a delivery's ack and answer go: read from the frame before it's verified, so a refused frame can still be
    /// acked and answered. Never trusted for anything else. It's the same parse the gateway made of this frame when it
    /// enqueued it (`decodePeerFrame` then `CheckSubjectAgreement`, `iris_relay.go`), and the gateway keys the pending
    /// ack by the URL's task id alone, the body's `envelopeId` unused, so a wrong guess here costs only this frame's
    /// ack (dev-2). The task id must pass the gateway's own grammar (`ValidSubjectToken`, a DNS-1123 label), or Iris
    /// couldn't name it in a URL the gateway accepts.
    struct Route: Sendable, Equatable {
        let taskId: String
        let envelopeId: String
        let peer: String?
        let correlationId: String?
        let contextId: String?
    }

    /// What one delivery turned out to be.
    enum Disposition: Equatable {
        case held(Held)
        /// A verified `cancel`: nothing of the task runs, so there's nothing to stop.
        case cancel(Route)
        case duplicate(Route)
        case refused(Route, reason: String)
        case undecided(Route, reason: String)
        case defect(String)
        case unroutable(String)
    }

    /// Every decision but an undecided one is quick, so it's acted on here, in the read loop. An undecided frame is
    /// retried off the loop, so a run of them can't push the frames behind it past their own 5 s windows (dev-1): the
    /// gateway starts each window when it enqueues the frame and signs Iris off on a miss. Its retries stop within
    /// `undecidedBudgetSeconds` of arrival, leaving the ack its time.
    ///
    /// A follow-up task (the hold and the answer, or an undecided frame's retries) isn't cancelled by `stop`: its frame
    /// was already acked or is about to be, its hold writes the owner's Inbox once, and an answer after a sign-off just
    /// gets the gateway's 409 (dev-1).
    @discardableResult
    func handle(_ data: String) async -> Task<Void, Never>? {
        let disposition = decide(data)
        guard case .undecided = disposition else { return await act(on: disposition) }
        let arrived = clock.now()
        return Task { [self] in
            var current = disposition
            var retries = 0
            while case .undecided = current, retries < limits.undecidedRetries,
                  clock.now() - arrived + limits.undecidedPauseSeconds <= limits.undecidedBudgetSeconds {
                retries += 1
                try? await pause(limits.undecidedPauseSeconds)
                current = decide(data)
            }
            await act(on: current)?.value
        }
    }

    /// Acks inline, in the read loop, so the next delivery's 5 s window isn't spent waiting on this one; the hold and the
    /// answer run after it, off the loop (dev-1). Returns that follow-up, for tests to await.
    @discardableResult
    func act(on disposition: Disposition) async -> Task<Void, Never>? {
        switch disposition {
        case .held(let held):
            let route = Route(taskId: held.envelope.taskId ?? "", envelopeId: held.envelope.envelopeId, peer: held.peer,
                              correlationId: held.envelope.correlationId, contextId: held.envelope.contextId)
            guard await ack(route) else { return nil }
            return Task { [self] in
                await onHeld(held)
                await answer(route, to: held.peer, text: Self.heldText)
            }
        case .cancel(let route), .duplicate(let route):
            // A duplicate is never answered: its first copy was, or its first ack failed, and then the gateway had
            // already failed the task (its 5 s window), so there's no one waiting for an answer (dev-1).
            _ = await ack(route)
            return nil
        case .refused(let route, let reason):
            guard await ack(route) else { return nil }
            // No `to`: the sender's name in a refused frame is unverified, so Iris's signature doesn't vouch for it (dev-1).
            return Task { [self] in await answer(route, to: nil, text: "Iris refused this task (\(reason)); nothing ran.") }
        case .undecided(let route, let reason):
            guard await ack(route) else { return nil }
            return Task { [self] in
                await answer(route, to: nil, text: "Iris couldn't check this task's signature (\(reason)), so it didn't take it; nothing ran.")
            }
        case .defect(let message):
            onDefect(message)
            return nil
        case .unroutable(let why):
            print("[A2A inbox] a delivery Iris can't ack or answer: \(why)")
            return nil
        }
    }

    static let heldText = "Iris received this task and is holding it for its owner. It runs no task from a peer yet, so nothing ran."

    /// The decision for one `task-delivery` frame. Pure but for the seen-set write the verifier makes.
    func decide(_ data: String) -> Disposition {
        let bytes = Data(data.utf8)
        let parts: SignedFrameParts
        do {
            parts = try A2AWireFrame.parts(from: bytes)
        } catch {
            // Unsigned (a flat envelope) or malformed: refused, never read as unsigned (F4).
            guard let route = Self.route(fromFlat: bytes) else { return .unroutable("not a frame Iris can read") }
            return .refused(route, reason: "unsigned or malformed frame")
        }
        guard let route = Self.route(fromEnvelopeBytes: parts.envelopeBytes) else {
            return .unroutable("no task id in the envelope")
        }
        let context = VerificationContext(selfProfile: principal, channel: .inbox, outstanding: nil, now: now())
        do {
            let envelope = try verifier.verifyAndAdmit(parts, context: context, decode: A2AEnvelope.decode)
            switch envelope.payload {
            case .message(let message):
                guard let taskId = envelope.taskId, taskId == route.taskId else {
                    return .refused(route, reason: "a task with no task id")
                }
                return .held(Held(peer: envelope.fromProfile, envelope: envelope, message: message))
            case .cancel:
                return .cancel(route)
            default:
                return .refused(route, reason: "channel_kind_mismatch")
            }
        } catch let error as PeerVerificationError {
            switch error.reason {
            case .duplicateEnvelopeId: return .duplicate(route)
            case .seenSetUnavailable, .seenSetFull: return .undecided(route, reason: error.reason.rawValue)
            default: return .refused(route, reason: error.reason.rawValue)
            }
        } catch RegistryError.unavailable {
            return .undecided(route, reason: "the peer key registry couldn't be read")
        } catch let error as VerifierUsageError {
            return .defect(error.message)
        } catch {
            // The detail is logged (the verifier logs every rejection); the unverified sender gets only the kind (dev-2).
            return .refused(route, reason: "an unreadable frame")
        }
    }

    static func route(fromEnvelopeBytes bytes: Data) -> Route? {
        guard let object = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { return nil }
        return route(fromObject: object)
    }

    static func route(fromFlat bytes: Data) -> Route? {
        guard let object = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { return nil }
        return route(fromObject: object)
    }

    private static func route(fromObject object: [String: Any]) -> Route? {
        guard let taskId = object["taskId"] as? String, A2ATransport.isValidAddressee(taskId),
              let envelopeId = object["envelopeId"] as? String, !envelopeId.isEmpty, envelopeId.count <= 128 else { return nil }
        let peer = ((object["from"] as? [String: Any])?["profile"] as? String).flatMap { A2ATransport.isValidAddressee($0) ? $0 : nil }
        return Route(taskId: taskId, envelopeId: envelopeId, peer: peer,
                     correlationId: (object["correlationId"] as? String).map(A2AError.shown),
                     contextId: (object["contextId"] as? String).map(A2AError.shown))
    }

    // MARK: Ack and answer

    /// The two-phase ack (romar §4.3). False when the gateway refused it or it couldn't be sent: the task isn't Iris's.
    private func ack(_ route: Route) async -> Bool {
        let body = (try? JSONSerialization.data(withJSONObject: ["envelopeId": route.envelopeId])) ?? Data()
        do { return try await transport.postAgent(["tasks", route.taskId, "ack"], body: body, timeout: limits.ackTimeoutSeconds) == .ok }
        catch { return false }
    }

    /// A signed, final `rejected` status for the task, posted to its events (romar §4.4), Iris's frame forwarded as is.
    private func answer(_ route: Route, to peer: String?, text: String) async {
        do {
            let key = try signingKey()
            let at = now()
            let status = A2AStatus(state: "rejected", timestamp: Self.rfc3339(at),
                                   message: A2AMessage(role: "agent", messageId: "msg-\(UUID().uuidString.lowercased())",
                                                       contextId: route.contextId, taskId: route.taskId, parts: [.text(text)], metadata: nil))
            let envelope = A2AEnvelope(
                envelopeId: "iris-\(UUID().uuidString.lowercased())", correlationId: route.correlationId, taskId: route.taskId,
                contextId: route.contextId, ts: Self.rfc3339(at), from: .init(session: principal, profile: principal),
                to: peer.map { .init(profile: $0) },
                payload: .statusUpdate(A2AStatusUpdate(taskId: route.taskId, contextId: route.contextId, status: status, isFinal: true)))
            let frame = try A2AWireFrame.bytes(for: PeerSigner(key: key).sign(envelopeBytes: try envelope.signedBytes(),
                                                                              principal: principal, keyId: nil))
            _ = try await transport.postAgent(["tasks", route.taskId, "events"], body: frame)
        } catch {
            print("[A2A inbox] couldn't answer task \(route.taskId): \(error)")
        }
    }

    static func rfc3339(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: date)
    }
}
