import Foundation
@testable import IrisKit

/// #1729 S2: a gateway on a real loopback socket that keeps the client contract Iris relies on (romar#351, #355):
/// - the SSE inbox at `GET /v1/agents/iris/inbox`, with `: connected` and keepalive comments;
/// - `message/send` delivered to the addressee's inbox as `task-delivery`;
/// - the two-phase ack: unacked after `ackWindow`, the task fails to its sender and the inbox is signed off, as
///   romar's `handleIrisAckTimeout` does (`publishSupervisorFailure` + `signoffIris`), and it is never redelivered;
/// - `/events` relayed to the sender's `tasks/resubscribe` stream with increasing ids, replayed from `Last-Event-ID`;
/// - the heartbeat; `drop-if-offline`: a task for an addressee with no inbox fails at once;
/// - one inbox per principal: a second `GET` closes the first, as romar's `handleIrisInboxGet` cancels the old one;
/// - romar's subject agreement on `.in` (`lib.checkTaskAgreement`): a task whose signed `to.session` isn't the addressee
///   is accepted and then silently dropped, never delivered and never failed to its sender (#1739);
/// - the `submitted` echo on an ack: a flat status with the gateway's own attestation and no `envelopeBytes`
///   (romar's `handleIrisTaskAck`, iris-client-spec "200 OK"), which the sender must drop (#1739).
/// Tokens map to principals. As on the real gateway, `/v1/agents/iris/*` is for the `iris` principal alone.
final class FakeA2AGateway: @unchecked Sendable {
    typealias Server = LoopbackHTTPServer

    struct TaskRecord {
        let id: String
        let sender: String
        let addressee: String
        let frame: String
        var acked = false
        var terminal = false
        /// Each relayed event's SSE data, in order; its id is its index + 1.
        var events: [String] = []
        var watchers: [Server.Stream] = []
    }

    var ackWindow: Double = 5
    /// Holds a delivery this long before writing it, so a short deadline passes in transit.
    var deliveryDelay: Double = 0

    private let lock = NSLock()
    private let tokens: [String: String]
    private var server: Server?
    private var inboxes: [String: [Server.Stream]] = [:]
    private var tasks: [String: TaskRecord] = [:]
    private var deliveries: [String: Int] = [:]
    private var agreementDrops: [String] = []
    private var acks: [String: Int] = [:]
    private var heartbeats: [String: Int] = [:]
    private var inboxOpened: [String: Int] = [:]
    private var keepalive: DispatchSourceTimer?

    init(tokens: [String: String]) throws {
        self.tokens = tokens
        try listen()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "iris-test.a2a-gateway.keepalive"))
        timer.schedule(deadline: .now() + 0.2, repeating: 0.2)
        timer.setEventHandler { [weak self] in self?.sendKeepalives() }
        timer.resume()
        keepalive = timer
    }

    var port: UInt16 { lock.withLock { server?.port ?? 0 } }

    private var listenPort: UInt16 = 0

    private func listen() throws {
        let s = try Server(port: listenPort) { [weak self] request in self?.handle(request) ?? .full(status: 503, body: Data()) }
        lock.withLock { server = s; listenPort = s.port }
    }

    /// Every connection ends with a FIN and the listener goes away; tasks and their events are kept, as JetStream
    /// keeps them. `restart` comes back on the same port, as a restarted pod does behind its service.
    func stopListening() {
        let s = lock.withLock { () -> Server? in
            let s = server
            server = nil
            for (_, streams) in inboxes { streams.forEach { $0.close() } }
            inboxes = [:]
            for id in tasks.keys { tasks[id]?.watchers.forEach { $0.close() }; tasks[id]?.watchers = [] }
            return s
        }
        s?.stop()
    }

    func restart() throws { try listen() }

    func close() {
        keepalive?.cancel()
        stopListening()
    }

    // MARK: What a test reads

    func deliveries(of taskId: String) -> Int { lock.withLock { deliveries[taskId] ?? 0 } }
    /// Tasks dropped for disagreeing with their subject, as romar's relay does without a word.
    var droppedForAgreement: [String] { lock.withLock { agreementDrops } }
    func acks(of taskId: String) -> Int { lock.withLock { acks[taskId] ?? 0 } }
    func heartbeatCount(_ principal: String) -> Int { lock.withLock { heartbeats[principal] ?? 0 } }
    /// Inbox streams opened by `principal`, ever, restarts included.
    func inboxConnects(_ principal: String) -> Int { lock.withLock { inboxOpened[principal] ?? 0 } }
    func isOnline(_ principal: String) -> Bool { lock.withLock { inboxes[principal]?.last?.isOpen == true } }
    func task(_ id: String) -> TaskRecord? { lock.withLock { tasks[id] } }
    var taskIds: [String] { lock.withLock { Array(tasks.keys) } }

    // MARK: Routing

    private func handle(_ r: Server.Request) -> Server.Response {
        guard let auth = r.header("authorization"), auth.hasPrefix("Bearer "),
              let principal = tokens[String(auth.dropFirst("Bearer ".count))] else {
            return Self.json(401, ["error": "unauthorized"])
        }
        let path = r.path.split(separator: "?").first.map(String.init) ?? r.path
        let parts = path.split(separator: "/").map(String.init)
        // romar's authenticateIrisSelf: Iris's own routes are for the `iris` principal alone.
        if parts.starts(with: ["v1", "agents", "iris"]), principal != "iris" {
            return Self.json(403, ["error": "forbidden: not the iris principal"])
        }
        switch (r.method, parts) {
        case ("GET", ["v1", "agents", "iris", "inbox"]):
            return .stream { [self] stream in
                let replaced = lock.withLock { () -> [Server.Stream] in
                    let old = inboxes[principal] ?? []
                    inboxes[principal] = [stream]
                    inboxOpened[principal, default: 0] += 1
                    return old
                }
                // The new holder wins; the old stream ends with a FIN (whether its reader sees it is the reader's business).
                replaced.forEach { $0.close() }
                stream.send(": connected\n\n")
            }
        case ("DELETE", ["v1", "agents", "iris", "inbox"]):
            lock.withLock { inboxes[principal]?.last?.close() }
            return Self.json(200, [:])
        case ("POST", ["v1", "agents", "iris", "heartbeat"]):
            lock.withLock { heartbeats[principal, default: 0] += 1 }
            return Self.json(200, [:])
        case ("POST", let p) where p.count == 6 && p[0...3] == ["v1", "agents", "iris", "tasks"] && p[5] == "ack":
            return ack(taskId: p[4], by: principal)
        case ("POST", let p) where p.count == 6 && p[0...3] == ["v1", "agents", "iris", "tasks"] && p[5] == "events":
            return events(taskId: p[4], by: principal, frame: String(decoding: r.body, as: UTF8.self))
        case ("POST", let p) where p.count == 2 && p[0] == "a2a":
            return rpc(r, from: principal, to: p[1])
        default:
            return Self.json(404, ["error": "no route \(r.method) \(path)"])
        }
    }

    private func rpc(_ r: Server.Request, from sender: String, to addressee: String) -> Server.Response {
        guard let call = try? JSONSerialization.jsonObject(with: r.body) as? [String: Any],
              let id = call["id"], let method = call["method"] as? String,
              let params = call["params"] as? [String: Any] else { return Self.json(400, ["error": "bad request"]) }
        switch method {
        case "message/send":
            guard let frameObject = params["frame"],
                  let frameData = try? JSONSerialization.data(withJSONObject: frameObject, options: [.sortedKeys]),
                  let taskId = Self.taskId(ofFrame: frameData) else { return Self.json(400, ["error": "bad frame"]) }
            let frame = String(decoding: frameData, as: UTF8.self)
            lock.withLock { tasks[taskId] = TaskRecord(id: taskId, sender: sender, addressee: addressee, frame: frame) }
            if Self.agrees(frame: frameData, addressee: addressee) {
                deliver(taskId)
            } else {
                lock.withLock { agreementDrops.append(taskId) }
            }
            return Self.json(200, ["jsonrpc": "2.0", "id": id, "result": ["kind": "task", "id": taskId, "status": ["state": "submitted"]]])
        case "tasks/resubscribe":
            guard let taskId = params["id"] as? String, lock.withLock({ tasks[taskId]?.sender == sender }) else {
                return Self.json(404, ["error": "no such task"])
            }
            let after = Int(r.header("last-event-id") ?? "0") ?? 0
            return .stream { [self] stream in
                let (events, terminal) = lock.withLock { () -> ([String], Bool) in
                    tasks[taskId]?.watchers.append(stream)
                    return (tasks[taskId]?.events ?? [], tasks[taskId]?.terminal ?? false)
                }
                for (i, data) in events.enumerated() where i + 1 > after { stream.send(Self.event(id: i + 1, data)) }
                if terminal { stream.close() }
            }
        default:
            return Self.json(200, ["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "method not found"]])
        }
    }

    /// Writes the task to the addressee's inbox, or fails it at once when there's none open (`drop-if-offline`).
    private func deliver(_ taskId: String) {
        let delay = deliveryDelay
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [self] in
            let (stream, frame) = lock.withLock { () -> (Server.Stream?, String?) in
                guard let task = tasks[taskId] else { return (nil, nil) }
                return ((inboxes[task.addressee] ?? []).last { $0.isOpen }, task.frame)
            }
            guard let stream, let frame, stream.send("event: task-delivery\ndata: \(frame)\n\n") else {
                fail(taskId, reason: "iris is offline", signOff: false)
                return
            }
            lock.withLock { deliveries[taskId, default: 0] += 1 }
            DispatchQueue.global().asyncAfter(deadline: .now() + ackWindow) { [self] in
                if lock.withLock({ tasks[taskId]?.acked == false && tasks[taskId]?.terminal == false }) {
                    fail(taskId, reason: "delivery not acked within \(ackWindow) s", signOff: true)
                }
            }
        }
    }

    private func ack(taskId: String, by principal: String) -> Server.Response {
        let echo = Self.submittedEcho(taskId: taskId)
        // The echo goes out once, on the first ack, as romar's pendingAcks entry is gone after it; and after the lock,
        // as events() and fail() send.
        let outcome = lock.withLock { () -> (watchers: [Server.Stream], index: Int)? in
            acks[taskId, default: 0] += 1
            guard var task = tasks[taskId], task.addressee == principal, !task.terminal else { return nil }
            guard !task.acked else { return ([], 0) }
            task.acked = true
            task.events.append(echo)
            tasks[taskId] = task
            return (task.watchers, task.events.count)
        }
        guard let outcome else { return Self.json(409, ["error": "TaskAlreadyTerminal"]) }
        for w in outcome.watchers { w.send(Self.event(id: outcome.index, echo)) }
        return Self.json(200, [:])
    }

    private func events(taskId: String, by principal: String, frame: String) -> Server.Response {
        let (watchers, index, ends) = lock.withLock { () -> ([Server.Stream], Int, Bool)? in
            guard var task = tasks[taskId], task.addressee == principal, !task.terminal else { return nil }
            task.events.append(frame)
            let ends = Self.isTerminal(frame)
            task.terminal = ends
            tasks[taskId] = task
            return (task.watchers, task.events.count, ends)
        } ?? ([], 0, false)
        guard index > 0 else { return Self.json(409, ["error": "TaskAlreadyTerminal"]) }
        for w in watchers {
            w.send(Self.event(id: index, frame))
            if ends { w.close() }
        }
        return Self.json(200, [:])
    }

    /// The gateway's own word, unsigned: the task failed to its sender. With `signOff`, the addressee's inbox is closed
    /// too, so it must notice and reconnect.
    private func fail(_ taskId: String, reason: String, signOff: Bool) {
        let flat = #"{"kind":"status-update","taskId":"\#(taskId)","payload":{"taskId":"\#(taskId)","final":true,"status":{"state":"failed","message":{"role":"agent","parts":[{"kind":"text","text":"\#(reason)"}]}}}}"#
        let (watchers, index, addressee) = lock.withLock { () -> ([Server.Stream], Int, String?) in
            guard var task = tasks[taskId], !task.terminal else { return ([], 0, nil) }
            task.terminal = true
            task.events.append(flat)
            tasks[taskId] = task
            return (task.watchers, task.events.count, task.addressee)
        }
        for w in watchers { w.send(Self.event(id: index, flat)); w.close() }
        if signOff, let addressee { lock.withLock { inboxes[addressee]?.forEach { $0.close() } } }
    }

    private func sendKeepalives() {
        let open = lock.withLock { inboxes.values.flatMap { $0 } + tasks.values.flatMap(\.watchers) }
        for s in open where s.isOpen { s.send(": keepalive\n\n") }
    }

    // MARK: Wire helpers

    private static func event(id: Int, _ data: String) -> String { "id: \(id)\nevent: status-update\ndata: \(data)\n\n" }

    private static func json(_ status: Int, _ object: [String: Any]) -> Server.Response {
        .full(status: status, body: (try? JSONSerialization.data(withJSONObject: object)) ?? Data())
    }

    /// The task id inside a signed frame's envelope bytes.
    static func taskId(ofFrame data: Data) -> String? {
        guard let parts = try? A2AWireFrame.parts(from: data),
              let envelope = try? JSONSerialization.jsonObject(with: parts.envelopeBytes) as? [String: Any] else { return nil }
        return envelope["taskId"] as? String
    }

    /// romar's `checkTaskAgreement` for an `.in` message: when `to` is present, its `session` must be the subject's
    /// addressee (a missing session reads as ""). Presence isn't required.
    static func agrees(frame data: Data, addressee: String) -> Bool {
        guard let parts = try? A2AWireFrame.parts(from: data),
              let envelope = try? JSONSerialization.jsonObject(with: parts.envelopeBytes) as? [String: Any] else { return false }
        guard let to = envelope["to"] as? [String: Any] else { return true }
        return (to["session"] as? String ?? "") == addressee
    }

    /// The flat `submitted` status romar publishes when the addressee acks, under its own attestation.
    static func submittedEcho(taskId: String) -> String {
        #"{"protocol":"a2a-jetstream/0.4","envelopeId":"sub-\#(taskId)","taskId":"\#(taskId)","ts":"2026-12-13T00:00:00Z","from":{"session":"iris","profile":"iris"},"identity":{"verifiedBy":"a2a-gateway","principal":"iris","tokenId":"t-iris","sig":null},"authority":{"tier":"guest"},"kind":"status-update","payload":{"taskId":"\#(taskId)","status":{"state":"submitted"},"final":false}}"#
    }

    /// Whether an events frame (signed or the gateway's flat one) ends its task.
    static func isTerminal(_ frame: String) -> Bool {
        let data = Data(frame.utf8)
        let envelope: [String: Any]?
        if let parts = try? A2AWireFrame.parts(from: data) {
            envelope = try? JSONSerialization.jsonObject(with: parts.envelopeBytes) as? [String: Any]
        } else {
            envelope = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        }
        guard let payload = envelope?["payload"] as? [String: Any] else { return false }
        let state = (payload["status"] as? [String: Any])?["state"] as? String
        return payload["final"] as? Bool == true || ["completed", "failed", "canceled", "rejected"].contains(state ?? "")
    }
}
