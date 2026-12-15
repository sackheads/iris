import Foundation

/// #931 B2b-2: runs the verified tasks `A2AInbox` hands it, one at a time, on B2b-1's engine (`AppState.startA2ATask`),
/// and tells the peer how each goes with signed statuses (romar iris-client-spec §4.4):
/// `working`, `input-required` while a held call waits for Iris's owner, then exactly one final (`completed` with the
/// reply, or `failed`, `canceled` or `rejected` with why). The planner's rulings on #931 (B2b-2 design note):
/// - **Time** (fork 1b): the task runs for at most `runningSeconds` of its own running time; a hold's wait doesn't count,
///   but each hold waits at most `holdSeconds`; and nothing outlives the peer's signed deadline.
/// - **One task** (fork 2a): a second one while one runs is acked and answered `rejected`, busy.
/// - **Toggle-off, sleep and quit** (fork 3a): the running task is cancelled and answered `canceled` before Iris signs off.
/// - **A 409** on any status means the gateway already ended the task, so Iris stops it and says nothing more.
@MainActor
final class A2ATaskRunner {
    struct Limits: Sendable {
        /// romar §6.5's cap on a task's turn, counted only while it runs (fork 1b).
        var runningSeconds: Double = 300
        /// How long one held call may wait for the owner.
        var holdSeconds: Double = 3600
        /// How often the task's state is read, on a dispatch timer (Invariant 4).
        var pollSeconds: Double = 1
        /// The reply's text past this many UTF-8 bytes is cut (romar §2.3: an event POST is at most 1 MiB, signed).
        var replyBytes: Int = 256 * 1024
    }

    /// Posts one signed status (`A2AInbox.post`).
    typealias Poster = @Sendable (A2AInbox.Route, String, String?, Bool) async -> A2AInbox.PostOutcome

    private weak var state: AppState?
    private let post: Poster
    var limits = Limits()
    var now: () -> Date = { Date() }
    var clock: UptimeClock = .live
    /// B2b-1's start; tests inject one over their own store, folder and model.
    var startTask: @MainActor (AppState, String, String, Int) -> AppState.A2ATaskStart = { state, peer, text, skipped in
        state.startA2ATask(peer: peer, text: text, skippedParts: skipped)
    }
    /// #1575: the peer's day's budget, read before a task starts and on every tick.
    var spendCheck: @MainActor (AppState, String) async -> AppState.A2ASpendCheck = { state, peer in
        await state.a2aSpendCheck(peer: peer)
    }

    static let overBudget = "This peer has used its daily budget of \(A2APeerSpend.grouped(A2APeerSpend.dailyTokenCap)) tokens."

    private struct Running {
        let route: A2AInbox.Route
        /// The peer whose task it is: only that peer's cancel stops it (dev-1).
        let peer: String
        let conversationId: UUID
        let deadline: Date
        /// Uptime seconds the task has spent running (not waiting on a hold), as of `lastTick`.
        var ranFor: Double = 0
        var lastTick: Double
        /// When the current hold began, on the uptime clock; nil while running.
        var heldSince: Double?
        /// The last state posted, so each is posted once per change.
        var posted: String
        /// Settled at the previous tick too: a task is done only when two reads in a row say so, so a turn the task
        /// is about to start can't be mistaken for its end.
        var settledOnce = false
    }

    private var current: Running?
    /// Set when its inbox closes: a delivery still in flight is answered, and nothing new starts (dev-1).
    private var closing = false
    private var timer: DispatchSourceTimer?
    private var ticking = false
    /// What the heartbeat lists, readable off the main actor.
    private let active = ActiveIds()

    init(state: AppState, post: @escaping Poster) {
        self.state = state
        self.post = post
    }

    /// The running task's id, for every heartbeat (romar §4.2). Safe to call from any thread.
    nonisolated var activeTaskIds: @Sendable () -> [String] { { [active] in active.ids } }

    var runningTaskId: String? { current?.route.taskId }

    // MARK: Deliveries

    /// A verified, acked task: runs it, or answers it busy (fork 2a) or refused, so the peer is never left waiting.
    func accept(_ held: A2AInbox.Held, route: A2AInbox.Route) async {
        if await refusedForNow(route) { return }
        let texts = held.message.parts.compactMap { part -> String? in
            if case .text(let text) = part { return text }
            return nil
        }
        guard !texts.isEmpty else {
            _ = await post(route, "rejected", "Iris runs a task given as text; this one had none, so nothing ran.", true)
            return
        }
        guard let state else { return }
        let deadline = Self.date(held.envelope.deadline) ?? now().addingTimeInterval(limits.runningSeconds)
        guard deadline > now() else {
            A2ALog.deadlinePassed(.init(taskId: route.taskId, peer: held.peer, deadline: A2AInbox.rfc3339(deadline), when: "before it ran"), stats: state.a2aStats)
            _ = await post(route, "rejected", "The task's deadline had passed, so nothing ran.", true)
            return
        }
        // #1575: a peer over its day's budget, or a ledger that can't be read, runs nothing.
        switch await spendCheck(state, held.peer) {
        case .within: break
        case .over:
            _ = await post(route, "rejected", Self.overBudget + " Nothing ran; it resets at 00:00 UTC.", true)
            return
        case .unreadable:
            _ = await post(route, "rejected", "Iris can't check this peer's budget right now, so nothing ran.", true)
            return
        }
        // The check awaited: another delivery may have started a task, or the inbox closed, meanwhile.
        if await refusedForNow(route) { return }
        // A part that isn't text (data, a file) isn't passed on yet (ruling F). The model is told in Iris's own system
        // prompt, not in the peer's text, where the peer could forge the same line (#1578).
        let skipped = held.message.parts.count - texts.count
        switch startTask(state, held.peer, texts.joined(separator: "\n"), skipped) {
        case .started(let id):
            current = Running(route: route, peer: held.peer, conversationId: id, deadline: deadline, lastTick: clock.now(), posted: "working")
            active.ids = [route.taskId]
            startTimer()
            if await post(route, "working", nil, false) == .conflict { abandon(route.taskId) }
        case .unlinked:
            _ = await post(route, "rejected", "Iris's owner hasn't given this peer access to anything, so nothing ran.", true)
        case .noJudge:
            _ = await post(route, "rejected", "Iris can't check a peer's calls right now, so it runs no task; nothing ran.", true)
        case .failed(let why):
            _ = await post(route, "failed", "Iris couldn't start the task: \(why)", true)
        }
    }

    /// Answers `route` `rejected` when the inbox is closing or a task is running (fork 2a); true when it did.
    private func refusedForNow(_ route: A2AInbox.Route) async -> Bool {
        if closing {
            _ = await post(route, "rejected", "Iris stopped taking tasks; nothing ran.", true)
            return true
        }
        if current != nil {
            _ = await post(route, "rejected", "Iris is busy with another task; nothing ran. Try again later.", true)
            return true
        }
        return false
    }

    /// A verified `cancel` from the peer: the task stops and is answered `canceled`. One for no running task is
    /// already answered, or never ran here, so nothing more is said; one signed by another peer stops nothing (dev-1).
    func cancel(taskId: String, peer: String) async {
        guard let running = current, running.route.taskId == taskId, running.peer == peer else { return }
        await finish("canceled", text: "Canceled at the peer's request.")
    }

    /// Its inbox is closing: what arrives from now on is answered, never started.
    func stopAccepting() { closing = true }

    /// Toggle-off, sleep and quit (fork 3a): the running task stops and is answered `canceled`, before Iris signs off.
    func cancelAll() async {
        guard current != nil else { return }
        await finish("canceled", text: "Iris stopped taking tasks, so this one was stopped.")
    }

    /// For quit, which can't wait on the main actor: stops the task here and returns the route to answer `canceled` on.
    func stopForTermination() -> A2AInbox.Route? {
        closing = true
        guard let running = current else { return nil }
        stopTimer()
        current = nil
        active.ids = []
        state?.endA2ATask(running.conversationId)
        return running.route
    }

    // MARK: The task's progress

    private func startTimer() {
        stopTimer()
        let source = DispatchSource.makeTimerSource(queue: .main)
        source.schedule(deadline: .now() + limits.pollSeconds, repeating: limits.pollSeconds)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.fire() }
        }
        timer = source
        source.resume()
    }

    private func stopTimer() {
        timer?.cancel()
        timer = nil
    }

    private func fire() {
        guard !ticking else { return }
        ticking = true
        Task { await tick(); ticking = false }
    }

    /// One read of the task: a deadline or an overrun ends it; a change between running and holding is posted; a task
    /// settled on two reads in a row is complete. Internal so a test can drive it without the timer.
    func tick() async {
        guard var running = current, let state else { return }
        let id = running.conversationId
        let at = clock.now()
        let held = state.a2aTaskHasOpenHold(id)
        if running.heldSince == nil { running.ranFor += at - running.lastTick }
        running.lastTick = at
        if held { running.heldSince = running.heldSince ?? at } else { running.heldSince = nil }
        current = running

        if now() >= running.deadline {
            A2ALog.deadlinePassed(.init(taskId: running.route.taskId, peer: running.peer,
                                        deadline: A2AInbox.rfc3339(running.deadline), when: "before it finished"),
                                stats: state.a2aStats)
            return await finish("failed", text: "The task's deadline passed before it finished.")
        }
        if running.ranFor >= limits.runningSeconds {
            return await finish("failed", text: "The task ran past Iris's limit of \(Int(limits.runningSeconds)) seconds.")
        }
        if let since = running.heldSince, at - since >= limits.holdSeconds {
            return await finish("failed", text: "Iris's owner didn't answer a call the task needed in time.")
        }
        let settled = state.a2aTaskSettled(id)
        // #1575: crossing the day's budget mid-task ends it. A task already settled has spent all it will, so it
        // completes with its reply rather than throwing that away.
        if !settled {
            let spend = await spendCheck(state, running.peer)
            // The check awaited: a cancel or a deadline may have ended this task meanwhile, and what was read above is stale.
            guard current?.route.taskId == running.route.taskId else { return }
            if spend != .within {
                let why = spend == .over ? Self.overBudget : "Iris can no longer check this peer's budget."
                return await finish("failed", text: why + " The task was stopped there.")
            }
        }
        if settled, !held {
            if running.settledOnce {
                return await finish("completed", text: Self.capped(state.a2aTaskFinalReply(id) ?? "", bytes: limits.replyBytes))
            }
            current?.settledOnce = true
            return
        }
        current?.settledOnce = false
        let now = held ? "input-required" : "working"
        guard now != running.posted else { return }
        current?.posted = now
        // Generic only (fork 5): never the held call's arguments, which the peer may have planted.
        let text = held ? "Waiting for Iris's owner to approve a call." : nil
        if await post(running.route, now, text, false) == .conflict { abandon(running.route.taskId) }
    }

    /// Ends the task once: its turn and any held call are stopped (`endA2ATask` keeps the conversation for the owner
    /// to read), then the one final status is posted. A 409 then means the gateway had already ended it.
    private func finish(_ final: String, text: String) async {
        guard let running = current else { return }
        stopTimer()
        current = nil
        active.ids = []
        state?.endA2ATask(running.conversationId)
        _ = await post(running.route, final, text, true)
    }

    /// The gateway already ended task `taskId` (a 409): stop it here and post nothing more (romar §4.4). Only if it's
    /// still the one running: the 409 answers a post that awaited, and meanwhile a cancel may have ended it and another
    /// delivery started a task the 409 says nothing about (#1584).
    private func abandon(_ taskId: String) {
        guard let running = current, running.route.taskId == taskId else { return }
        stopTimer()
        current = nil
        active.ids = []
        state?.endA2ATask(running.conversationId)
    }

    // MARK: Helpers

    nonisolated static func date(_ rfc3339: String?) -> Date? {
        guard let rfc3339 else { return nil }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let date = plain.date(from: rfc3339) { return date }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: rfc3339)
    }

    /// `text` cut to at most `bytes` UTF-8 bytes on a character boundary, marked when cut.
    static func capped(_ text: String, bytes: Int) -> String {
        guard text.utf8.count > bytes else { return text }
        let mark = "\n(truncated)"
        var out = ""
        var used = 0
        let room = max(0, bytes - mark.utf8.count)
        for character in text {
            let size = String(character).utf8.count
            guard used + size <= room else { break }
            out.append(character)
            used += size
        }
        return out + mark
    }
}

/// The heartbeat's view of the running task, read on the heartbeat's own queue.
private final class ActiveIds: @unchecked Sendable {
    private let lock = NSLock()
    private var value: [String] = []
    var ids: [String] {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}
