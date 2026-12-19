import Foundation

/// #931 B1: Iris's inbox at the A2A gateway. While it runs, it holds `GET /v1/agents/iris/inbox` open, heartbeats every
/// 15 s, and decides every `task-delivery` within the gateway's 5 s ack window (romar iris-client-spec §4). A verified
/// task is acked and handed to `onTask` (B2b-2: `A2ATaskRunner`, which runs it and posts its statuses through `post`),
/// and a verified `cancel` to `onCancel`.
///
/// Every delivery is decided in this order (the plan's Task 4 table):
/// - **Verified** (`PeerSignatureVerifier` on the `.inbox` channel, which records the envelope id in the persisted
///   seen-set first, so delivery is at most once): acked, then handed on.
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
        /// Waits before each reconnect, the last repeating (romar §4.6: 1 s, 2 s, 5 s, then 15 s). Two apps holding one
        /// inbox close each other at about the last wait, which the second-holder note's floor and band rest on (#1749).
        var backoffSeconds: [Double] = [1, 2, 5, 15]
        /// A connection that stayed open this long resets the backoff; a shorter one counts as another drop.
        var healthySeconds: Double = 60
        /// #1749: the shortest clean close that counts toward the second-holder note (`A2ASetupCheck.secondHolder`).
        var secondHolderMinSeconds: Double = 5
        /// Re-checks of an undecided frame, and the wait before each, inside the gateway's 5 s ack window.
        var undecidedRetries = 3
        var undecidedPauseSeconds: Double = 0.5
        /// How long after an undecided frame arrives its retries may run, leaving the rest of the 5 s window to the ack.
        var undecidedBudgetSeconds: Double = 1.5
        /// The gateway's ack window, counted here from when Iris read the frame (the gateway's own count began a little
        /// earlier, at enqueue). An ack gets what's left of it, less `ackMarginSeconds`, as a whole-request bound.
        var ackWindowSeconds: Double = 5
        var ackMarginSeconds: Double = 0.5
    }

    /// A verified task, as the runner receives it.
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
    /// Read only to say whether a refused frame's claimed sender is a pinned peer's name (#1771); the verifier does the trusting.
    let registry: PeerKeyRegistry
    var limits = Limits()
    var now: @Sendable () -> Date = { Date() }
    var clock: UptimeClock = .live
    let pause: @Sendable (Double) async throws -> Void
    /// A verified, acked task: `A2ATaskRunner` runs it or answers it busy (B2b-2). Set to the inbox's own runner, so a
    /// delivery still in flight when the inbox closes reaches that runner, which answers it, never a newer one (dev-1).
    var onTask: @Sendable (Held, Route) async -> Void
    /// A verified, acked `cancel`: its task id, and the peer that signed it.
    var onCancel: @Sendable (String, String) async -> Void = { _, _ in }
    /// The tasks running now, which every heartbeat lists so the gateway keeps them in flight (romar §4.2).
    var activeTaskIds: @Sendable () -> [String] = { [] }
    var onStatus: @Sendable (Status) -> Void = { _ in }
    /// A delivery was decided or a task's final state posted: the counts the status file shows moved (#1747).
    var onCounts: @Sendable () -> Void = {}
    var onDefect: @Sendable (String) -> Void = { _ in }
    /// A delivery with no task id the gateway could have routed: it can't be acked or answered, so the gateway fails the
    /// task at 5 s and signs Iris off; the inbox reconnects, backing off (`nextAttempt`). Logged, and reported here.
    var onUnroutable: @Sendable (String) -> Void = { _ in }
    /// What this inbox has done, for Settings and the status file (#1729 S1).
    var stats = A2AStats()

    /// The inbox stream's own session, never the heartbeat's, the acks' or the client's (#931). When the watchdog ends a
    /// stream the read never let go of, the session is thrown away with every stream it still holds, and the next try
    /// opens a new connection rather than reusing one that may be what went wrong. Made from the transport's own
    /// configuration, so it goes where the rest does; tests inject one.
    var makeStreamSession: @Sendable () -> URLSession
    /// How a retired stream session is thrown away (`StreamSessionLease`); tests count it.
    var invalidateStreamSession: @Sendable (URLSession) -> Void = { $0.invalidateAndCancel() }

    private let lock = NSLock()
    private var loop: Task<Void, Never>?
    /// Set by `stop`: a stopped inbox never starts again (dev-2: a deferred start racing a close).
    private var stopped = false
    private var heartbeat: DispatchSourceTimer?

    init(transport: A2ATransport, principal: String, signingKey: @escaping @Sendable () throws -> IrisSigningKey,
         registry: PeerKeyRegistry, seenSet: SeenSetStore, pause: @escaping @Sendable (Double) async throws -> Void,
         onTask: @escaping @Sendable (Held, Route) async -> Void = { _, _ in }) {
        self.transport = transport
        self.principal = principal
        self.signingKey = signingKey
        self.verifier = PeerSignatureVerifier(registry: registry, seenSet: seenSet)
        self.registry = registry
        self.pause = pause
        self.onTask = onTask
        let configuration = transport.session.configuration
        self.makeStreamSession = { URLSession(configuration: configuration) }
    }

    // MARK: Lifecycle

    var isRunning: Bool { lock.withLock { loop != nil } }

    /// Opens the inbox and keeps it open, reconnecting after a drop, until `stop`. A second start does nothing.
    func start() {
        lock.withLock {
            guard loop == nil, !stopped else { return }
            loop = Task { [self] in await run() }
        }
    }

    /// Closes the inbox. With `signOff`, tells the gateway first (`DELETE /v1/agents/iris/inbox`), so it marks Iris
    /// offline at once instead of after its 30 s heartbeat window (sleep and quit, romar §4.5).
    func stop(signOff: Bool) async {
        let running = lock.withLock { () -> Task<Void, Never>? in defer { loop = nil; stopped = true }; return loop }
        stopHeartbeat()
        running?.cancel()
        if signOff { try? await transport.deleteInbox() }
        A2ALog.logger.notice("inbox closed\(signOff ? ", signed off" : "", privacy: .public)")
        report(.stopped)
    }

    /// The status, to Settings and to the stats.
    private func report(_ status: Status) {
        let at = stats.now()
        stats.update {
            switch status {
            case .stopped: $0.state = "stopped"; $0.connectedSince = nil
            case .connecting: $0.state = "connecting"
            case .connected: $0.state = "open"; $0.connectedSince = at
            case .retrying: $0.state = "reconnecting"; $0.connectedSince = nil
            case .failed(let why): $0.state = "failed"; $0.connectedSince = nil; $0.lastError = why; $0.lastErrorAt = at
            }
        }
        onStatus(status)
    }

    private func run() async {
        var attempt = 0
        // Only this loop swaps it, one connect at a time; the lease invalidates a retired session only once no request
        // is being made on it.
        var streamLease = StreamSessionLease(makeStreamSession(), invalidate: invalidateStreamSession)
        defer { streamLease.retire() }
        // #1749 (dev-2): the stats outlive an inbox (Settings hands each new one the same), so a note an earlier inbox
        // raised, a refused token the owner has since fixed say, doesn't carry into this one.
        stats.update { $0.secondHolder = nil; $0.principalMismatch = nil }
        while !Task.isCancelled {
            if attempt == 0 { report(.connecting) } else { stats.update { $0.reconnects += 1 } }
            var openedAt: Double?
            var renewSession = false
            // #1749: a clean server close is one piece of the second-holder signature; anything else breaks the run.
            var serverClosed = false
            let stats = stats
            let unroutableBefore = stats.snapshot.unroutable
            let clock = clock
            // Reset before connecting, so no line of this connection can land before its own reset.
            stats.update { $0.linesThisConnection = 0; $0.deliveriesThisConnection = 0 }
            // This connection's own: a heartbeat's 409 ends this read, never a later one (#1734).
            let stopper = StreamStopper()
            do {
                for try await event in transport.on(streamLease).inboxEvents(idleSeconds: limits.idleSeconds, clock: clock,
                                                                             stopper: stopper, onLine: { [self] in
                    let at = stats.now(); stats.update { $0.lastDataAt = at; $0.linesThisConnection += 1 }
                    // #1749: a connection that has held as long as a healthy one ends the second-holder note: the other
                    // app is gone. The gateway's 15 s keepalive brings this round while the inbox sits open.
                    if let opened = currentOpenedAt { noteOpen(for: clock.now() - opened) }
                }) {
                    if event.event == A2ATransport.openEvent, openedAt == nil {
                        openedAt = clock.now()
                        currentOpenedAt = openedAt
                        startHeartbeat(ending: stopper)
                        A2ALog.logger.notice("inbox open (attempt \(attempt + 1))")
                        report(.connected)
                    }
                    guard event.event == "task-delivery" else { continue }
                    // Every frame, whatever is decided about it: a held task, a refusal, a duplicate or one Iris can't route.
                    stats.update { $0.deliveriesThisConnection += 1 }
                    await handle(event.data)
                }
                lastDrop = "the gateway closed the inbox"
                serverClosed = true
            } catch is CancellationError {
                break
            } catch let error as A2AError {
                if case .http(let status, _) = error, status == 401 || status == 403 {
                    stopHeartbeat()
                    // #1749, #1809: a 403 on Iris's own endpoints is a setup error (the token, or no inbox at this gateway), said as such.
                    let mismatch = A2ASetupCheck.forbidden(error, principal: principal)
                    if let mismatch { notePrincipalMismatch(mismatch, addressedTo: nil) }
                    let why = mismatch ?? (error as LocalizedError).errorDescription ?? "the gateway refused Iris's token"
                    A2ALog.logger.error("inbox refused by the gateway (HTTP \(status)); stopped until turned off and on")
                    report(.failed(why))
                    lock.withLock { loop = nil }
                    return
                }
                lastDrop = error.errorDescription ?? "\(error)"
            } catch let stop as A2ATransport.StreamStop {
                switch stop {
                case .idle: lastDrop = "nothing from the gateway for \(Int(limits.idleSeconds)) s"
                case .bound: lastDrop = "the stream's time limit passed"
                case .detached: lastDrop = "the gateway reported no inbox stream attached (heartbeat 409)"
                }
                // Only a drop Iris made: the read may never have let go, so its connection is suspect. A clean close or
                // an HTTP error came over a connection that worked, and keeps it.
                renewSession = stop != .bound
            } catch let error as URLError {
                lastDrop = "network error \(error.code.rawValue) (\(error.localizedDescription))"
            } catch {
                lastDrop = A2AError.shown("\(error)")
            }
            stopHeartbeat()
            currentOpenedAt = nil
            if renewSession {
                streamLease.retire()
                streamLease = StreamSessionLease(makeStreamSession(), invalidate: invalidateStreamSession)
            }
            guard !Task.isCancelled else { break }
            let openFor = openedAt.map { Int(clock.now() - $0) }
            let dropAt = stats.now(), why = lastDrop
            stats.update { $0.lastDropReason = why; $0.lastDropAt = dropAt }
            let seen = stats.snapshot
            A2ALog.logger.notice("inbox stream ended: \(why, privacy: .public); open for \(openFor.map { "\($0) s" } ?? "never", privacy: .public), \(seen.linesThisConnection) lines, \(seen.deliveriesThisConnection) deliveries")
            noteClose(lasted: serverClosed ? openedAt.map { clock.now() - $0 } : nil,
                      unroutable: stats.snapshot.unroutable != unroutableBefore)
            attempt = Self.nextAttempt(after: attempt, lasted: openedAt.map { clock.now() - $0 }, healthy: limits.healthySeconds)
            // Off "open" as soon as the read ends, not after the wait: the wait can be 15 s (#931).
            report(.retrying(Self.dropNote(lastDrop, drops: attempt)))
            let waits = limits.backoffSeconds
            let wait = waits.isEmpty ? 0 : waits[min(attempt - 1, waits.count - 1)]
            do { try await pause(wait) } catch { break }
        }
        stopHeartbeat()
    }

    /// The drop count after a connection ends: back to 1 only after one that stayed open `healthy` seconds, else one
    /// more. A gateway that keeps closing the inbox (re-delivering a frame Iris can't route, say, and signing Iris off
    /// for the missed ack) backs off to the cap instead of reconnecting every second (the planner's #1529 ruling).
    static func nextAttempt(after attempt: Int, lasted: Double?, healthy: Double) -> Int {
        if let lasted, lasted >= healthy { return 1 }
        return attempt + 1
    }

    /// What Settings shows while reconnecting: why, and how many drops in a row, so a loop is visible.
    static func dropNote(_ why: String, drops: Int) -> String {
        drops > 1 ? "\(why); \(drops) drops in a row" : why
    }

    private var lastDrop: String {
        get { lock.withLock { _lastDrop } }
        set { lock.withLock { _lastDrop = newValue } }
    }
    private var _lastDrop = ""

    // MARK: Setup mistakes (#1749)

    // Under `lock`: when the current connection opened (uptime), how long each clean server close in a row stayed
    // open, and how many deliveries in a row were refused as `recipient_mismatch`.
    private var _currentOpenedAt: Double?
    private var cleanCloses: [Double] = []
    private var mismatchRun = 0

    private var currentOpenedAt: Double? {
        get { lock.withLock { _currentOpenedAt } }
        set { lock.withLock { _currentOpenedAt = newValue } }
    }

    /// One connection's end, for the second-holder signature: `lasted` is how long it stayed open when the gateway closed
    /// it cleanly, nil for any other end (an error, the watchdog, a close before it opened). A connection that saw a
    /// delivery Iris couldn't route is the gateway signing Iris off for it, not a second holder, so it breaks the run.
    /// A break restarts the count but leaves a note up: a blip between two holders isn't the problem going away (the
    /// minder). Only a healthy connection clears it (here, or `noteOpen` while one is still open), or a new inbox.
    func noteClose(lasted: Double?, unroutable: Bool) {
        let closes = lock.withLock { () -> [Double] in
            if let lasted, !unroutable, lasted < limits.healthySeconds { cleanCloses.append(lasted) } else { cleanCloses = [] }
            cleanCloses = Array(cleanCloses.suffix(A2ASetupCheck.secondHolderCloses))
            return cleanCloses
        }
        if let lasted, lasted >= limits.healthySeconds { noteOpen(for: lasted); return }
        guard let note = A2ASetupCheck.secondHolder(closes: closes, healthy: limits.healthySeconds,
                                                    floor: limits.secondHolderMinSeconds, principal: principal) else { return }
        let was = stats.snapshot.secondHolder
        stats.update { $0.secondHolder = note }
        if was == nil {
            A2ALog.logger.notice("inbox: \(closes.count) clean closes in a row, each \(closes.map { "\(Int($0)) s" }.joined(separator: ", "), privacy: .public) after opening: another app may hold this principal's inbox")
        }
    }

    /// The current connection has been open `seconds`: once that's as long as a healthy one, the other app is gone.
    func noteOpen(for seconds: Double) {
        guard seconds >= limits.healthySeconds else { return }
        lock.withLock { cleanCloses = [] }
        guard stats.snapshot.secondHolder != nil else { return }
        stats.update { $0.secondHolder = nil }
        A2ALog.logger.notice("inbox: held for a healthy connection; the second-holder note is cleared")
    }

    /// One delivery's decision, for the principal-mismatch signature: `recipient_mismatch` counts, with the principal the
    /// frame was addressed to; a verified task or cancel clears it; anything else ends the run without clearing.
    func noteDelivery(_ disposition: Disposition, addressedTo: @autoclosure () -> String?) {
        switch disposition {
        case .refused(_, let reason) where reason == PeerRejectReason.recipientMismatch.rawValue:
            let run = lock.withLock { mismatchRun += 1; return mismatchRun }
            guard run >= A2ASetupCheck.mismatchDeliveries else { return }
            let to = addressedTo()
            notePrincipalMismatch(A2ASetupCheck.recipientMismatch(addressedTo: to, principal: principal), addressedTo: to)
        case .held, .cancel:
            lock.withLock { mismatchRun = 0 }
            if stats.snapshot.principalMismatch != nil { stats.update { $0.principalMismatch = nil } }
        default:
            lock.withLock { mismatchRun = 0 }
        }
    }

    /// Shown in full (Settings and the status file are the owner's); both principals hashed in the log.
    private func notePrincipalMismatch(_ note: String, addressedTo: String?) {
        let was = stats.snapshot.principalMismatch
        stats.update { $0.principalMismatch = note }
        guard was != note else { return }
        A2ALog.logger.error("inbox setup: this Iris signs as \(self.principal, privacy: .private(mask: .hash)), the gateway's side names \(addressedTo ?? "a principal in its 403", privacy: .private(mask: .hash))")
    }

    /// The principal a delivered frame is addressed to, read only to name it: the verifier already refused it.
    static func addressee(ofDelivery data: String) -> String? {
        guard let parts = try? A2AWireFrame.parts(from: Data(data.utf8)),
              let envelope = try? A2AEnvelope.decode(parts.envelopeBytes) else { return nil }
        return envelope.toProfile
    }

    /// The principal a delivered frame claims to be signed by, read only to name it: nothing about it is verified (#1771).
    static func claimedSender(ofDelivery data: String) -> String? {
        (try? A2AWireFrame.parts(from: Data(data.utf8)))?.principal
    }

    // MARK: Heartbeat

    /// Every `heartbeatSeconds` on a dispatch timer (Invariant 4), never `Task.sleep`, listing the running task's id.
    /// `ending`: the open stream a 409 `InboxStreamNotConnected` ends, so the inbox reconnects within one beat rather than
    /// after the idle watchdog (romar#560 §4.2 and §4.6.3: the client MUST reconnect, #1734). Any other answer changes nothing.
    func startHeartbeat(ending stream: StreamStopper? = nil) {
        stopHeartbeat()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "iris.a2a.inbox-heartbeat"))
        timer.schedule(deadline: .now(), repeating: limits.heartbeatSeconds)
        let transport = transport
        let active = activeTaskIds
        let stats = stats
        timer.setEventHandler {
            let body = Self.heartbeatBody(active())
            Task {
                do {
                    let answer = try await transport.postAgent(["heartbeat"], body: body)
                    let at = stats.now()
                    if case .conflict(let why) = answer {
                        stats.update { $0.heartbeatsFailed += 1 }
                        stats.error("heartbeat: 409 \(why)")
                        A2ALog.logger.error("heartbeat failed: 409 \(why, privacy: .public)")
                    } else {
                        stats.update { $0.heartbeatsSent += 1; $0.lastHeartbeatAt = at }
                    }
                    if answer == .conflict(Self.streamNotConnected) {
                        A2ALog.logger.error("heartbeat: the gateway has no inbox stream attached; reconnecting")
                        stream?.stop(.detached)
                    }
                } catch {
                    stats.update { $0.heartbeatsFailed += 1 }
                    stats.error("heartbeat: \(A2AError.shown("\(error)"))")
                    A2ALog.logger.error("heartbeat failed: \(A2AError.shown("\(error)"), privacy: .public)")
                }
            }
        }
        lock.withLock { heartbeat = timer }
        timer.resume()
    }

    /// The gateway's 409 error for a heartbeat with no inbox stream attached (romar#560).
    static let streamNotConnected = "InboxStreamNotConnected"

    static func heartbeatBody(_ ids: [String]) -> Data {
        (try? JSONSerialization.data(withJSONObject: ["activeTaskIds": ids], options: [.sortedKeys])) ?? Data(#"{"activeTaskIds":[]}"#.utf8)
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
        let correlationId: String?
        let contextId: String?
    }

    /// What one delivery turned out to be.
    enum Disposition: Equatable {
        /// A verified task, and the route the gateway gave it, which names the same task (`decide` checks).
        case held(Held, Route)
        /// A verified `cancel`, and the peer that signed it: only that peer's own task may be stopped by it (dev-1).
        case cancel(Route, peer: String)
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
        let arrived = clock.now()
        let disposition = decide(data)
        noteDelivery(disposition, addressedTo: Self.addressee(ofDelivery: data))
        guard case .undecided = disposition else {
            return await act(on: disposition, arrived: arrived, claimed: Self.claimedSender(ofDelivery: data))
        }
        return Task { [self] in
            var current = disposition
            var retries = 0
            while case .undecided = current, retries < limits.undecidedRetries,
                  clock.now() - arrived + limits.undecidedPauseSeconds <= limits.undecidedBudgetSeconds {
                retries += 1
                try? await pause(limits.undecidedPauseSeconds)
                current = decide(data)
            }
            await act(on: current, arrived: arrived, claimed: Self.claimedSender(ofDelivery: data))?.value
        }
    }

    /// Acks inline, in the read loop, so the next delivery's 5 s window isn't spent waiting on this one; the task's run
    /// and any answer happen after it, off the loop (dev-1). Returns that follow-up, for tests to await.
    @discardableResult
    func act(on disposition: Disposition, arrived: Double? = nil, claimed: @autoclosure () -> String? = nil) async -> Task<Void, Never>? {
        let arrived = arrived ?? clock.now()
        func ack(_ route: Route) async -> Bool { await self.ack(route, arrived: arrived) }
        record(disposition, claimed: claimed())
        switch disposition {
        case .held(let held, let route):
            guard await ack(route) else { return nil }
            return Task { [self] in await onTask(held, route) }
        case .cancel(let route, let peer):
            guard await ack(route) else { return nil }
            return Task { [self] in await onCancel(route.taskId, peer) }
        case .duplicate(let route):
            // A duplicate is never answered: its first copy was, or its first ack failed, and then the gateway had
            // already failed the task (its 5 s window), so there's no one waiting for an answer (dev-1).
            _ = await ack(route)
            return nil
        case .refused(let route, let reason):
            guard await ack(route) else { return nil }
            return Task { [self] in _ = await post(route, state: "rejected", text: "Iris refused this task (\(reason)); nothing ran.", final: true) }
        case .undecided(let route, let reason):
            guard await ack(route) else { return nil }
            return Task { [self] in
                _ = await post(route, state: "rejected", text: "Iris couldn't check this task's signature (\(reason)), so it didn't take it; nothing ran.", final: true)
            }
        case .defect(let message):
            onDefect(message)
            return nil
        case .unroutable(let why):
            onUnroutable(why)
            return nil
        }
    }

    /// The decision for one `task-delivery` frame. Pure but for the seen-set write the verifier makes.
    func decide(_ data: String) -> Disposition {
        let bytes = Data(data.utf8)
        // The task the gateway is waiting on an ack for, read as it read it, before anything else (dev-2).
        guard let route = Self.route(ofDelivery: bytes) else { return .unroutable("no task id the gateway could have routed") }
        let parts: SignedFrameParts
        do {
            parts = try A2AWireFrame.parts(from: bytes)
        } catch {
            // Unsigned (a flat envelope) or malformed: refused, never read as unsigned (F4).
            return .refused(route, reason: "unsigned or malformed frame")
        }
        let context = VerificationContext(selfProfile: principal, channel: .inbox, outstanding: nil, now: now())
        do {
            let envelope = try verifier.verifyAndAdmit(parts, context: context, decode: A2AEnvelope.decode)
            switch envelope.payload {
            case .message(let message):
                // The task Iris read must be the one the gateway routed, or the frame says two things at once.
                guard let taskId = envelope.taskId, taskId == route.taskId else {
                    return .refused(route, reason: "a task id the gateway didn't route")
                }
                return .held(Held(peer: envelope.fromProfile, envelope: envelope, message: message), route)
            case .cancel:
                // As for a task: the cancel Iris read must name the task the gateway routed (dev-1's #1577 review).
                guard let taskId = envelope.taskId, taskId == route.taskId else {
                    return .refused(route, reason: "a task id the gateway didn't route")
                }
                return .cancel(route, peer: envelope.fromProfile)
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

    /// The route of a delivered frame, from `A2AGatewayRoute` (the gateway's own reading), when its task id passes the
    /// gateway's grammar (`ValidSubjectToken`, a DNS-1123 label) and its envelope id is a sane length.
    static func route(ofDelivery bytes: Data) -> Route? {
        guard let fields = A2AGatewayRoute.fields(ofDelivery: bytes), A2ATransport.isValidAddressee(fields.taskId),
              !fields.envelopeId.isEmpty, fields.envelopeId.count <= 128 else { return nil }
        return Route(taskId: fields.taskId, envelopeId: fields.envelopeId,
                     correlationId: fields.correlationId.map(A2AError.shown), contextId: fields.contextId.map(A2AError.shown))
    }

    // MARK: Ack and answer

    /// The two-phase ack (romar §4.3). False when the gateway refused it or it couldn't be sent: the task isn't Iris's.
    /// One delivery's decision, to the stats and the log: its task id and the peer's principal (hashed), never its text.
    /// A refusal also keeps its frame's `claimed` sender, as the frame says it (#1771): in the clear for the owner in the
    /// stats, hashed in the log.
    private func record(_ disposition: Disposition, claimed: @autoclosure () -> String?) {
        let at = stats.now()
        switch disposition {
        case .held(let held, let route):
            stats.update { $0.tasksDelivered += 1; $0.lastDeliveryAt = at }
            A2ALog.logger.notice("task \(route.taskId, privacy: .public) delivered from \(held.peer, privacy: .private(mask: .hash)), \(held.message.parts.count) part(s)")
        case .cancel(let route, let peer):
            A2ALog.logger.notice("cancel for task \(route.taskId, privacy: .public) from \(peer, privacy: .private(mask: .hash))")
        case .duplicate(let route):
            stats.update { $0.duplicates += 1 }
            A2ALog.logger.notice("task \(route.taskId, privacy: .public): a duplicate, acked and dropped")
        case .refused(let route, let reason):
            let sender = claimed()
            let last = refusal(route, reason, sender, at)   // the registry's read, outside the stats lock (dev-3)
            let key = last.staleKey == true ? A2AStats.staleKeyReason : reason
            stats.update {
                $0.tasksRefused += 1; $0.lastDeliveryAt = at; $0.lastRefused = last
                $0.refusedByReason = ($0.refusedByReason ?? [:]).merging([key: 1], uniquingKeysWith: +)
            }
            A2ALog.logger.notice("task \(route.taskId, privacy: .public) refused: \(reason, privacy: .public); claimed sender \(sender ?? "none", privacy: .private(mask: .hash))")
        case .undecided(let route, let reason):
            let sender = claimed()
            let last = refusal(route, reason, sender, at)   // the registry's read, outside the stats lock (dev-3)
            let key = last.staleKey == true ? A2AStats.staleKeyReason : reason
            stats.update {
                $0.tasksRefused += 1; $0.lastDeliveryAt = at; $0.lastRefused = last
                $0.refusedByReason = ($0.refusedByReason ?? [:]).merging([key: 1], uniquingKeysWith: +)
            }
            A2ALog.logger.notice("task \(route.taskId, privacy: .public) undecided: \(reason, privacy: .public); claimed sender \(sender ?? "none", privacy: .private(mask: .hash))")
        case .defect(let message):
            stats.error("verifier defect")
            A2ALog.logger.fault("an Iris bug in verifying a delivery: \(message, privacy: .public)")
        case .unroutable(let why):
            stats.update { $0.unroutable += 1 }
            stats.error("a delivery Iris couldn't route")
            A2ALog.logger.error("a delivery Iris can't ack or answer: \(why, privacy: .public)")
        }
        onCounts()
    }

    /// The claim as shown (`A2AError.shown`), and whether what's shown is exactly a pinned peer's name: a forged frame can
    /// carry one, and one with an invisible character added shows as that name, so it's marked pinned too (dev-1's review).
    private func refusal(_ route: Route, _ reason: String, _ claim: String?, _ at: Date) -> A2AStats.Refused {
        let shown = claim.map(A2AError.shown)
        let pinned = shown.map { registry.principals().contains($0) } ?? false
        // #1751: the inbound side of #1753's re-pin, by the same lookup the outbound ask uses.
        let stale = pinned && reason == PeerRejectReason.unknownKey.rawValue && registry.holdsOnlyLegacyKey(for: shown ?? "")
        return A2AStats.Refused(taskId: route.taskId, claimed: shown, pinned: pinned, reason: reason, at: at,
                                staleKey: stale ? true : nil)
    }

    /// Bounded as a whole by what's left of the window since `arrived`, so a slow gateway can't stretch it past (dev-1);
    /// with nothing left, it isn't sent, since the gateway has already failed the task.
    private func ack(_ route: Route, arrived: Double) async -> Bool {
        let left = limits.ackWindowSeconds - limits.ackMarginSeconds - (clock.now() - arrived)
        guard left > 0 else {
            ackFailed(route.taskId, "its window had passed before the ack")
            return false
        }
        let body = (try? JSONSerialization.data(withJSONObject: ["envelopeId": route.envelopeId])) ?? Data()
        let transport = transport, taskId = route.taskId
        let ok: Bool
        do {
            ok = try await withTimeout(seconds: left) {
                try await transport.postAgent(["tasks", taskId, "ack"], body: body, timeout: left)
            } == .ok
        } catch {
            ackFailed(taskId, A2AError.shown("\(error)"))
            return false
        }
        // From reading the frame to the gateway's answer: the gateway's own 5 s window began a little earlier.
        let ms = Int((clock.now() - arrived) * 1000)
        stats.update { $0.lastAckMs = ms; $0.maxAckMs = max($0.maxAckMs ?? 0, ms) }
        if ok {
            A2ALog.logger.info("task \(taskId, privacy: .public) acked in \(ms) ms")
        } else {
            ackFailed(taskId, "the gateway refused it (409)")
        }
        return ok
    }

    private func ackFailed(_ taskId: String, _ why: String) {
        stats.update { $0.acksFailed += 1 }
        stats.error("ack: \(why)")
        A2ALog.logger.error("task \(taskId, privacy: .public) not acked: \(why, privacy: .public)")
    }

    /// What posting one status came to.
    enum PostOutcome: Equatable, Sendable {
        case posted
        /// The gateway's 409: the task is already over there (`TaskAlreadyTerminal`, `TaskNotAckedOrNotInFlight`), so
        /// whatever still runs it locally stops (romar §4.4).
        case conflict
        /// Not sent, or not accepted for another reason (logged).
        case failed
    }

    /// One signed status for the task, posted to its events (romar §4.4), Iris's frame forwarded as is: `state` is
    /// romar's (`working`, `input-required`, `completed`, `failed`, `canceled`, `rejected`), `text` its message, if
    /// any, and `final` whether it ends the task. No `to`: an `.events` frame carries none, its addressee is the subject
    /// (peer-signature-spec §5.1).
    func post(_ route: Route, state: String, text: String?, final: Bool) async -> PostOutcome {
        do {
            let key = try signingKey()
            let at = now()
            let message = text.map {
                A2AMessage(role: "agent", messageId: "msg-\(UUID().uuidString.lowercased())",
                           contextId: route.contextId, taskId: route.taskId, parts: [.text($0)], metadata: nil)
            }
            let status = A2AStatus(state: state, timestamp: Self.rfc3339(at), message: message)
            let envelope = A2AEnvelope(
                envelopeId: "iris-\(UUID().uuidString.lowercased())", correlationId: route.correlationId, taskId: route.taskId,
                contextId: route.contextId, ts: Self.rfc3339(at), from: .init(session: principal, profile: principal),
                to: nil,
                payload: .statusUpdate(A2AStatusUpdate(taskId: route.taskId, contextId: route.contextId, status: status, isFinal: final)))
            let frame = try A2AWireFrame.bytes(for: PeerSigner(key: key).sign(envelopeBytes: try envelope.signedBytes(),
                                                                              principal: principal, keyId: nil))
            switch try await transport.postAgent(["tasks", route.taskId, "events"], body: frame) {
            case .ok:
                if final {
                    stats.update { $0.finalStates[state, default: 0] += 1 }
                    onCounts()
                }
                A2ALog.logger.info("task \(route.taskId, privacy: .public): posted \(state, privacy: .public)\(final ? " (final)" : "", privacy: .public)")
                return .posted
            case .conflict:
                A2ALog.logger.notice("task \(route.taskId, privacy: .public): \(state, privacy: .public) refused, the task is already over at the gateway")
                return .conflict
            }
        } catch {
            stats.update { $0.postsFailed += 1 }
            stats.error("post \(state): \(A2AError.shown("\(error)"))")
            A2ALog.logger.error("task \(route.taskId, privacy: .public): couldn't post \(state, privacy: .public): \(A2AError.shown("\(error)"), privacy: .public)")
            return .failed
        }
    }

    static func rfc3339(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: date)
    }
}
