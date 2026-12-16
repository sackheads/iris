import Foundation

/// What a call to the A2A gateway can fail with (#931 A1). None of them carries the bearer token,
/// and text the gateway sends back is cut short and stripped of control characters before it is.
enum A2AError: Error, Equatable, LocalizedError {
    /// The named setting isn't there or isn't usable.
    case notConfigured(String)
    /// Not a DNS-1123 label, which the gateway requires and which keeps it a single path component.
    case invalidAddressee(String)
    /// A non-200 status, with the gateway's `error` text when it sent one.
    case http(status: Int, message: String)
    /// A 3xx, never followed: a gateway that moved is a settings change, not a hop to take silently.
    case redirected(status: Int, location: String)
    /// A JSON-RPC error object, e.g. -32602 invalid params, -32003 task not owned.
    case rpc(code: Int, message: String)
    /// A 200 that isn't the JSON-RPC response this call asked for.
    case malformedResponse(String)
    case responseTooLarge

    var errorDescription: String? {
        switch self {
        case .notConfigured(let what): "A2A isn't set up: no usable \(what) (Settings → Integrations)."
        case .invalidAddressee(let name): "\"\(Self.shown(name))\" isn't an agent name the gateway accepts."
        case .http(let status, let message): "The A2A gateway answered HTTP \(status)\(message.isEmpty ? "" : ": \(message)")."
        case .redirected(let status, let location):
            "The A2A gateway answered HTTP \(status), a redirect to \(location.isEmpty ? "nowhere named" : location). Iris doesn't follow it: if the gateway moved, change its URL in Settings."
        case .rpc(let code, let message): "The A2A gateway refused the call (\(code)): \(message)"
        case .malformedResponse(let what): "The A2A gateway's reply wasn't usable: \(what)."
        case .responseTooLarge: "The A2A gateway's reply was over \(A2ATransport.maxResponseBytes / 1024) KiB."
        }
    }

    /// Peer- or gateway-supplied text, made safe to show: at most 200 characters, no control characters.
    static func shown(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }).prefix(200))
    }
}

/// Plain JSON-RPC 2.0 over HTTPS to the A2A gateway, with the bearer token on every request
/// (#931 A1). Outbound calls only; it never opens a stream (A2's) or a listening socket.
struct A2ATransport: Sendable {
    /// The gateway's own cap on a JSON-RPC body, applied to what comes back too, as it's read.
    static let maxResponseBytes = 1 << 20

    let baseURL: URL
    private let bearerToken: String
    let session: URLSession
    /// A stream's own session, lent per request (#931): see `StreamSessionLease`. Nil uses `session`.
    let streamLease: StreamSessionLease?

    init(baseURL: URL, bearerToken: String, session: URLSession = .shared, streamLease: StreamSessionLease? = nil) {
        self.baseURL = baseURL
        self.bearerToken = bearerToken
        self.session = session
        self.streamLease = streamLease
    }

    /// The same gateway and token over another session: the inbox stream's own, which a watchdog drop replaces (#931).
    func on(_ lease: StreamSessionLease) -> A2ATransport {
        A2ATransport(baseURL: baseURL, bearerToken: bearerToken, session: session, streamLease: lease)
    }

    /// The gateway's identifier grammar (DNS-1123 label).
    static func isValidAddressee(_ name: String) -> Bool {
        name.wholeMatch(of: /[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?/) != nil
    }

    /// The endpoint for an addressee: `<base>/a2a/<addressee>`.
    func endpoint(for addressee: String) throws -> URL {
        guard Self.isValidAddressee(addressee) else { throw A2AError.invalidAddressee(addressee) }
        return baseURL.appendingPathComponent("a2a").appendingPathComponent(addressee)
    }

    /// One JSON-RPC call to `addressee`'s endpoint, returning its `result` decoded as `Result`.
    func rpc<Params: Encodable & Sendable, Result: Decodable>(
        addressee: String, method: String, params: Params, as: Result.Type = Result.self
    ) async throws -> Result {
        let (request, id) = try rpcRequest(addressee: addressee, method: method, params: params, accept: "application/json")
        let (bytes, response) = try await session.bytes(for: request, delegate: NoRedirects.shared)
        let http = try Self.httpResponse(response)
        let data = try await Self.readCapped(bytes, expected: http.expectedContentLength)
        try Self.checkStatus(http, body: data)
        return try Self.result(of: data, id: id, method: method)
    }

    /// A GET of `<base>/<path…>` decoded as `Result`, e.g. an agent card. The path components are checked by the caller.
    func get<Result: Decodable>(_ components: [String], as: Result.Type = Result.self) async throws -> Result {
        var url = baseURL
        for component in components { url.appendPathComponent(component) }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: request, delegate: NoRedirects.shared)
        let http = try Self.httpResponse(response)
        let data = try await Self.readCapped(bytes, expected: http.expectedContentLength)
        try Self.checkStatus(http, body: data)
        do { return try JSONDecoder().decode(Result.self, from: data) }
        catch { throw A2AError.malformedResponse("not the JSON expected from \(components.joined(separator: "/"))") }
    }

    /// One SSE event the gateway streams: its JetStream sequence (`id:`), its name (the frame's kind) and its data
    /// (the raw outer frame, unverified).
    struct StreamEvent: Sendable, Equatable {
        let seq: UInt64?
        let event: String?
        let data: String
    }

    /// Why an event stream stopped on Iris's side: no byte for `idle` seconds (the gateway's keepalive is 15 s),
    /// the caller's absolute bound passed, or the gateway said no stream is attached (`detached`, a heartbeat's 409
    /// `InboxStreamNotConnected`, romar#560 §4.2, #1734).
    enum StreamStop: Error, Equatable { case idle, bound, detached }

    /// A JSON-RPC call answered with an SSE stream (`tasks/resubscribe`). `lastEventId` resumes strictly after that
    /// sequence; nil replays from the task's first event. Every stream ends: at the server's close, at `idleSeconds`
    /// with no byte, or at `boundUptime` (`UptimeClock.live`), whichever is first, timed on dispatch, never the pool.
    func events<Params: Encodable & Sendable>(addressee: String, method: String, params: Params, lastEventId: UInt64?,
                                              idleSeconds: Double, boundUptime: Double,
                                              clock: UptimeClock = .live) -> AsyncThrowingStream<StreamEvent, Error> {
        sse(idleSeconds: idleSeconds, boundUptime: boundUptime, clock: clock) {
            var (request, rpcId) = try rpcRequest(addressee: addressee, method: method, params: params, accept: "text/event-stream")
            if let lastEventId { request.setValue(String(lastEventId), forHTTPHeaderField: "Last-Event-ID") }
            let id = rpcId
            // A 200 that isn't a stream is a JSON-RPC error (an unowned task, a bad Last-Event-ID).
            return (request, { data in let _: JSONValue = try Self.result(of: data, id: id, method: method) })
        }
    }

    /// A stream request's response and bytes in place of `session.bytes`: a test's, so a read that never wakes can be
    /// driven (#931). Nil in production.
    @TaskLocal static var scopedStreamBytes: (@Sendable (URLRequest) async throws -> (HTTPURLResponse, PulledBytes))?

    /// Bytes pulled one at a time by a closure: what `scopedStreamBytes` hands back.
    struct PulledBytes: AsyncSequence, Sendable {
        typealias Element = UInt8
        let pull: @Sendable () async throws -> UInt8?
        struct AsyncIterator: AsyncIteratorProtocol {
            let pull: @Sendable () async throws -> UInt8?
            mutating func next() async throws -> UInt8? { try await pull() }
        }
        func makeAsyncIterator() -> AsyncIterator { AsyncIterator(pull: pull) }
    }

    /// The SSE loop both streams share: `make` builds the request and says what a non-stream 200 means (it throws,
    /// or the stream fails as `malformedResponse`). The watchdog ends the stream for its reader itself, without waiting
    /// for the read to notice its cancel: a read on a dead flow may never wake, and the inbox sat on one for minutes
    /// while its heartbeats kept it "online" at the gateway (#931). Whatever that read yields after is dropped, since a
    /// finished continuation takes nothing, so a stale connection can't deliver a task or move a cursor.
    private func sse(idleSeconds: Double, boundUptime: Double, clock: UptimeClock, announceOpen: Bool = false,
                     onLine: (@Sendable () -> Void)? = nil, stopper: StreamStopper? = nil,
                     make: @escaping @Sendable () throws -> (URLRequest, @Sendable (Data) throws -> Void))
        -> AsyncThrowingStream<StreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let watchdog = StreamWatchdog(idleSeconds: idleSeconds, boundUptime: boundUptime, clock: clock)
            let task = Task {
                do {
                    let (request, nonStream) = try make()
                    if let scoped = Self.scopedStreamBytes {
                        let (_, bytes) = try await scoped(request)
                        try await Self.readEvents(bytes, announceOpen: announceOpen, watchdog: watchdog, onLine: onLine, continuation: continuation)
                    } else {
                        let (bytes, response) = try await streamBytes(for: request)
                        let http = try Self.httpResponse(response)
                        let type = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
                        guard http.statusCode == 200, type.hasPrefix("text/event-stream") else {
                            let data = try await Self.readCapped(bytes, expected: http.expectedContentLength)
                            try Self.checkStatus(http, body: data)
                            try nonStream(data)
                            throw A2AError.malformedResponse("\(request.url?.lastPathComponent ?? "the call") answered without a stream")
                        }
                        try await Self.readEvents(bytes, announceOpen: announceOpen, watchdog: watchdog, onLine: onLine, continuation: continuation)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: watchdog.stop ?? error)
                }
                watchdog.cancel()
            }
            watchdog.start {
                task.cancel()
                continuation.finish(throwing: watchdog.stop ?? StreamStop.idle)
            }
            stopper?.attach(watchdog)
            continuation.onTermination = { _ in task.cancel(); watchdog.cancel() }
        }
    }

    /// An open stream's bytes, as events: per byte the watchdog is touched; per complete event, it's yielded.
    private static func readEvents<Bytes: AsyncSequence>(_ bytes: Bytes, announceOpen: Bool, watchdog: StreamWatchdog,
                                                         onLine: (@Sendable () -> Void)?,
                                                         continuation: AsyncThrowingStream<StreamEvent, Error>.Continuation) async throws
        where Bytes.Element == UInt8 {
        if announceOpen { continuation.yield(StreamEvent(seq: nil, event: openEvent, data: "")) }
        var lines = SSELineBuffer()
        var parser = SSEParser()
        var seq: UInt64?
        // Per event, not per line: the parser joins an event's `data:` lines (dev-1).
        var eventBytes = 0
        for try await byte in bytes {
            watchdog.touch()
            eventBytes += 1
            guard eventBytes <= maxResponseBytes else { throw A2AError.responseTooLarge }
            guard let line = lines.feed(byte) else { continue }
            onLine?()
            if line.isEmpty { eventBytes = 0 }
            // `SSEParser` drops `id:`; the sequence is read here, beside it.
            if line.hasPrefix("id:") { seq = UInt64(line.dropFirst(3).trimmingCharacters(in: .whitespaces)) }
            if let sse = parser.feed(line) {
                continuation.yield(StreamEvent(seq: seq, event: sse.event, data: sse.data))
                seq = nil
            }
        }
    }

    /// A stream request's bytes, through the lease when there is one, so its session is never invalidated while the
    /// request is being made: URLSession raises (and the app dies) on a task created in an invalidated session.
    private func streamBytes(for request: URLRequest) async throws -> (URLSession.AsyncBytes, URLResponse) {
        guard let lease = streamLease else { return try await session.bytes(for: request, delegate: NoRedirects.shared) }
        let leased = try lease.begin()
        defer { lease.end() }
        return try await leased.bytes(for: request, delegate: NoRedirects.shared)
    }

    // MARK: Iris's own inbox (#931 B1)

    /// `<base>/v1/agents/iris/…`. The gateway names Iris's inbox `iris` whatever principal a build signs as; the
    /// token decides whose inbox it is (romar iris-client-spec §4).
    func agentURL(_ components: [String]) -> URL {
        (["v1", "agents", "iris"] + components).reduce(baseURL) { $0.appendingPathComponent($1) }
    }

    /// Iris's inbox (`GET /v1/agents/iris/inbox`): the gateway's `task-delivery` events, read until the server
    /// closes or nothing, not even its 15 s keepalive, arrives for `idleSeconds`. It has no bound of its own. Its first
    /// event is always `openEvent`, Iris's own, once the gateway has answered 200 with a stream: the gateway's
    /// `: connected` is an SSE comment, which no event carries.
    /// `onLine` runs for every line the gateway sends, its `: keepalive` comments included (#1729 S1's last data).
    /// `stopper` ends it from outside, as the watchdog would (#1734).
    func inboxEvents(idleSeconds: Double, clock: UptimeClock = .live, stopper: StreamStopper? = nil,
                     onLine: (@Sendable () -> Void)? = nil) -> AsyncThrowingStream<StreamEvent, Error> {
        let url = agentURL(["inbox"])
        let token = bearerToken
        return sse(idleSeconds: idleSeconds, boundUptime: .infinity, clock: clock, announceOpen: true, onLine: onLine, stopper: stopper) {
            var request = URLRequest(url: url)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            return (request, { _ in })
        }
    }

    /// How the gateway answered a POST to Iris's inbox endpoints: done, or a 409 naming why the task is past it
    /// (`TaskAlreadyTerminal`, `TaskNotAckedOrNotInFlight`). Anything else throws.
    /// The inbox stream's first event, Iris's own; no gateway event name starts with `:`.
    static let openEvent = ":open"

    enum AgentPost: Equatable, Sendable {
        case ok
        case conflict(String)
    }

    /// One POST under `/v1/agents/iris/` (a heartbeat, an ack, a task's event), its body JSON as given. `timeout` is
    /// `URLRequest`'s idle timeout, reset by every byte, not a bound on the whole request; a caller that needs one (the
    /// inbox's ack) wraps the call in `withTimeout` (dev-1).
    func postAgent(_ components: [String], body: Data, timeout: TimeInterval = 30) async throws -> AgentPost {
        for component in components where !Self.isValidAddressee(component) && !["heartbeat", "tasks", "ack", "events"].contains(component) {
            throw A2AError.invalidAddressee(component)
        }
        var request = URLRequest(url: agentURL(components))
        request.httpMethod = "POST"
        request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        request.timeoutInterval = timeout
        let (bytes, response) = try await session.bytes(for: request, delegate: NoRedirects.shared)
        let http = try Self.httpResponse(response)
        let data = try await Self.readCapped(bytes, expected: http.expectedContentLength)
        if http.statusCode == 409 {
            return .conflict(A2AError.shown((try? JSONDecoder().decode(HTTPErrorBody.self, from: data))?.error ?? "conflict"))
        }
        try Self.checkStatus(http, body: data)
        return .ok
    }

    /// `DELETE /v1/agents/iris/inbox`: Iris signs off now, so the gateway marks it offline at once and queues or fails
    /// what arrives, per each task's `queuePolicy`.
    func deleteInbox() async throws {
        var request = URLRequest(url: agentURL(["inbox"]))
        request.httpMethod = "DELETE"
        request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        let (bytes, response) = try await session.bytes(for: request, delegate: NoRedirects.shared)
        let http = try Self.httpResponse(response)
        let data = try await Self.readCapped(bytes, expected: http.expectedContentLength)
        if (200..<300).contains(http.statusCode) { return }
        try Self.checkStatus(http, body: data)
    }

    // MARK: Object store (#931 A3)

    /// The gateway's cap on one stored object (romar spec §5.2); a download is read to no more than this.
    static let maxObjectBytes = 64 * 1024 * 1024

    /// What a PUT stored: the gateway's `uri` for it, which a file part then names.
    struct StoredObject: Decodable, Sendable, Equatable {
        let uri: String
        let sha256: String
        let sizeBytes: Int?
    }

    /// The `/v1/objects/{taskId}/{sha256}` path for an object, after checking both parts' grammar.
    static func objectPath(taskId: String, sha256: String) -> String? {
        guard isValidAddressee(taskId), isSHA256(sha256) else { return nil }
        return "/v1/objects/\(taskId)/\(sha256)"
    }

    static func isSHA256(_ text: String) -> Bool { text.wholeMatch(of: /[0-9a-f]{64}/) != nil }

    /// Uploads `data` under `taskId` (one Iris minted for a send, or a peer's task addressed to Iris), addressed by its
    /// own SHA-256. The gateway answers 201 with the object's `uri`; one for another object is refused.
    func putObject(taskId: String, data: Data) async throws -> StoredObject {
        guard data.count <= Self.maxObjectBytes else { throw A2AError.malformedResponse("the file is over the gateway's 64 MiB object cap") }
        let sha = ArtifactStore.sha256(data)
        guard let path = Self.objectPath(taskId: taskId, sha256: sha) else { throw A2AError.invalidAddressee(taskId) }
        var request = URLRequest(url: try objectURL(path))
        request.httpMethod = "PUT"
        request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = data
        let (stream, response) = try await session.bytes(for: request, delegate: NoRedirects.shared)
        let http = try Self.httpResponse(response)
        let bytes = try await Self.readCapped(stream, expected: http.expectedContentLength)
        if http.statusCode != 201 { try Self.checkStatus(http, body: bytes) }
        guard http.statusCode == 201 else { throw A2AError.http(status: http.statusCode, message: "") }
        guard let stored = try? JSONDecoder().decode(StoredObject.self, from: bytes) else {
            throw A2AError.malformedResponse("not the JSON expected from an object upload")
        }
        guard stored.sha256 == sha, stored.uri == path || stored.uri == baseURL.absoluteString + path else {
            throw A2AError.malformedResponse("the gateway stored another object than the one sent")
        }
        return stored
    }

    /// Downloads the object a peer's signed file part names, and returns its bytes only when they hash to `sha256`,
    /// the digest the peer signed. The bearer token goes only to this gateway: a `uri` is either the gateway's
    /// relative `/v1/objects/{taskId}/{sha256}`, or that same path under this transport's own base URL, and the
    /// path's digest must be the signed one. Anything else is refused before a request is made.
    func getObject(uri: String, sha256: String) async throws -> Data {
        guard Self.isSHA256(sha256) else { throw A2AError.malformedResponse("the file part carries no SHA-256 to check it against") }
        guard let path = objectPath(of: uri), path.hasSuffix("/" + sha256) else {
            throw A2AError.malformedResponse("\"\(A2AError.shown(uri))\" isn't an object on this gateway for the signed digest")
        }
        var request = URLRequest(url: try objectURL(path))
        request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        let (bytes, response) = try await session.bytes(for: request, delegate: NoRedirects.shared)
        let http = try Self.httpResponse(response)
        let data: Data
        do { data = try await Self.readCapped(bytes, expected: http.expectedContentLength, limit: Self.maxObjectBytes) }
        catch A2AError.responseTooLarge { throw A2AError.malformedResponse("the file is over the gateway's 64 MiB object cap") }
        try Self.checkStatus(http, body: data)
        guard ArtifactStore.sha256(data) == sha256 else {
            throw A2AError.malformedResponse("the downloaded file doesn't match the SHA-256 the peer signed")
        }
        return data
    }

    /// The object path a `uri` names on this gateway, or nil when it names anything else.
    func objectPath(of uri: String) -> String? {
        var path = uri
        let base = baseURL.absoluteString.hasSuffix("/") ? String(baseURL.absoluteString.dropLast()) : baseURL.absoluteString
        if path.hasPrefix(base + "/") { path = String(path.dropFirst(base.count)) }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 5, parts[0].isEmpty, parts[1] == "v1", parts[2] == "objects" else { return nil }
        return Self.objectPath(taskId: parts[3], sha256: parts[4])
    }

    /// Built from checked components under the base URL, like every other gateway call, never parsed from a string.
    private func objectURL(_ path: String) throws -> URL {
        let parts = path.split(separator: "/").map(String.init)
        guard parts.count == 4, Self.objectPath(taskId: parts[2], sha256: parts[3]) == path else {
            throw A2AError.malformedResponse("an object path outside the gateway")
        }
        return parts.reduce(baseURL) { $0.appendingPathComponent($1) }
    }

    private func rpcRequest<Params: Encodable>(addressee: String, method: String, params: Params,
                                               accept: String) throws -> (URLRequest, String) {
        let id = "iris-\(UUID().uuidString.lowercased())"
        var request = URLRequest(url: try endpoint(for: addressee))
        request.httpMethod = "POST"
        request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.httpBody = try JSONEncoder().encode(RPCRequest(id: id, method: method, params: params))
        return (request, id)
    }

    private static func httpResponse(_ response: URLResponse) throws -> HTTPURLResponse {
        guard let http = response as? HTTPURLResponse else { throw A2AError.malformedResponse("not HTTP") }
        return http
    }

    private static func readCapped(_ bytes: URLSession.AsyncBytes, expected: Int64, limit: Int = maxResponseBytes) async throws -> Data {
        guard expected <= Int64(limit) else { throw A2AError.responseTooLarge }
        var data = Data()
        if expected > 0 { data.reserveCapacity(Int(expected)) }
        for try await byte in bytes {
            guard data.count < limit else { throw A2AError.responseTooLarge }
            data.append(byte)
        }
        return data
    }

    private static func checkStatus(_ http: HTTPURLResponse, body data: Data) throws {
        if (300..<400).contains(http.statusCode) {
            throw A2AError.redirected(status: http.statusCode, location: A2AError.shown(http.value(forHTTPHeaderField: "Location") ?? ""))
        }
        guard http.statusCode == 200 else {
            let message = (try? JSONDecoder().decode(HTTPErrorBody.self, from: data))?.error ?? ""
            throw A2AError.http(status: http.statusCode, message: A2AError.shown(message))
        }
    }

    private static func result<Result: Decodable>(of data: Data, id: String, method: String) throws -> Result {
        let reply: RPCResponse<Result>
        do {
            reply = try JSONDecoder().decode(RPCResponse<Result>.self, from: data)
        } catch {
            throw A2AError.malformedResponse("not a JSON-RPC response for \(method)")
        }
        guard reply.jsonrpc == "2.0", reply.id == id else { throw A2AError.malformedResponse("the reply's id isn't this call's") }
        if let error = reply.error { throw A2AError.rpc(code: error.code, message: A2AError.shown(error.message)) }
        guard let result = reply.result else { throw A2AError.malformedResponse("no result") }
        return result
    }

    /// Every redirect is refused, so the 3xx itself is the answer. A gateway call has no reason to be redirected, and
    /// whether CFNetwork keeps `Authorization` across one depends on the hop: reviewers measured a host or port change
    /// stripping it, and a same-host scheme downgrade was never measured. A followed POST also re-sends its body.
    final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
        static let shared = NoRedirects()

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            nil
        }
    }

    private struct RPCRequest<Params: Encodable>: Encodable {
        let jsonrpc = "2.0"
        let id: String
        let method: String
        let params: Params
    }

    private struct RPCResponse<Result: Decodable>: Decodable {
        struct Failure: Decodable {
            let code: Int
            let message: String
        }
        let jsonrpc: String
        let id: String?
        let result: Result?
        let error: Failure?
    }

    private struct HTTPErrorBody: Decodable {
        let error: String
    }
}

/// Ends an event stream that went quiet or outlived its bound (#931 A2). A dispatch timer on its own queue, never
/// `Task.sleep` (Invariant 4), checked against `UptimeClock`, so a Mac asleep doesn't count as idle.
final class StreamWatchdog: @unchecked Sendable {
    private let idleSeconds: Double
    private let boundUptime: Double
    private let clock: UptimeClock
    private let lock = NSLock()
    private var last: Double
    private var stopped: A2ATransport.StreamStop?
    private var timer: DispatchSourceTimer?
    private var onStop: (@Sendable () -> Void)?

    init(idleSeconds: Double, boundUptime: Double, clock: UptimeClock = .live) {
        self.idleSeconds = idleSeconds
        self.boundUptime = boundUptime
        self.clock = clock
        last = clock.now()
    }

    /// Why it stopped the stream, if it did.
    var stop: A2ATransport.StreamStop? { lock.withLock { stopped } }

    func touch() { let now = clock.now(); lock.withLock { last = now } }

    func start(onStop: @escaping @Sendable () -> Void) {
        lock.withLock { self.onStop = onStop }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "iris.a2a.stream-watchdog"))
        let tick = max(0.05, min(idleSeconds / 4, 1))
        timer.schedule(deadline: .now() + tick, repeating: tick)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let now = self.clock.now()
            let fired: A2ATransport.StreamStop? = self.lock.withLock {
                guard self.stopped == nil else { return nil }
                if now >= self.boundUptime { self.stopped = .bound } else if now - self.last >= self.idleSeconds { self.stopped = .idle }
                return self.stopped
            }
            if fired != nil { self.cancel(); onStop() }
        }
        lock.withLock { self.timer = timer }
        timer.resume()
    }

    func cancel() {
        let timer = lock.withLock { () -> DispatchSourceTimer? in defer { self.timer = nil }; return self.timer }
        timer?.cancel()
    }

    /// Ends the stream now, for `reason`, as a timer firing would; a no-op once it has stopped.
    func stopNow(_ reason: A2ATransport.StreamStop) {
        let fire = lock.withLock { () -> (@Sendable () -> Void)? in
            guard stopped == nil else { return nil }
            stopped = reason
            return onStop
        }
        guard let fire else { return }
        cancel()
        fire()
    }
}

/// Ends one open stream from outside it (#1734): the inbox's heartbeat, told by the gateway that no stream is
/// attached. A stop asked before the stream has its watchdog lands once it does.
final class StreamStopper: @unchecked Sendable {
    private let lock = NSLock()
    private var watchdog: StreamWatchdog?
    private var pending: A2ATransport.StreamStop?

    func attach(_ watchdog: StreamWatchdog) {
        let pending = lock.withLock { () -> A2ATransport.StreamStop? in self.watchdog = watchdog; return self.pending }
        if let pending { watchdog.stopNow(pending) }
    }

    func stop(_ reason: A2ATransport.StreamStop) {
        let watchdog = lock.withLock { () -> StreamWatchdog? in
            if self.watchdog == nil { pending = reason }
            return self.watchdog
        }
        watchdog?.stopNow(reason)
    }
}

/// A stream's own URLSession, retired when the stream it served is given up (#931). A retired session is invalidated
/// only once no request is being made on it, since URLSession raises on a task created in an invalidated session; one
/// asked for after retiring throws `CancellationError` instead.
final class StreamSessionLease: @unchecked Sendable {
    let session: URLSession
    private let lock = NSLock()
    private var opening = 0
    private var retired = false
    private var invalidated = false
    /// How the session is thrown away: `invalidateAndCancel`. A test counts it here, at Iris's own decision, rather than
    /// by the delegate's `didBecomeInvalid`, which URLSession delivers on its own queue and, under load, not always (#1790).
    private let invalidate: @Sendable (URLSession) -> Void

    init(_ session: URLSession, invalidate: @escaping @Sendable (URLSession) -> Void = { $0.invalidateAndCancel() }) {
        self.session = session
        self.invalidate = invalidate
    }

    func begin() throws -> URLSession {
        try lock.withLock {
            guard !retired else { throw CancellationError() }
            opening += 1
            return session
        }
    }

    func end() {
        lock.withLock { opening -= 1 }
        invalidateIfDone()
    }

    func retire() {
        lock.withLock { retired = true }
        invalidateIfDone()
    }

    private func invalidateIfDone() {
        let now = lock.withLock { () -> Bool in
            guard retired, opening == 0, !invalidated else { return false }
            invalidated = true
            return true
        }
        if now { invalidate(session) }
    }
}
