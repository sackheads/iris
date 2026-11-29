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

    init(baseURL: URL, bearerToken: String, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.bearerToken = bearerToken
        self.session = session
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

    /// Why an event stream stopped on Iris's side: no byte for `idle` seconds (the gateway's keepalive is 15 s), or
    /// the caller's absolute bound passed.
    enum StreamStop: Error, Equatable { case idle, bound }

    /// A JSON-RPC call answered with an SSE stream (`tasks/resubscribe`). `lastEventId` resumes strictly after that
    /// sequence; nil replays from the task's first event. Every stream ends: at the server's close, at `idleSeconds`
    /// with no byte, or at `boundUptime` (`UptimeClock.live`), whichever is first, timed on dispatch, never the pool.
    func events<Params: Encodable & Sendable>(addressee: String, method: String, params: Params, lastEventId: UInt64?,
                                              idleSeconds: Double, boundUptime: Double,
                                              clock: UptimeClock = .live) -> AsyncThrowingStream<StreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let watchdog = StreamWatchdog(idleSeconds: idleSeconds, boundUptime: boundUptime, clock: clock)
            let task = Task {
                do {
                    var (request, id) = try rpcRequest(addressee: addressee, method: method, params: params,
                                                       accept: "text/event-stream")
                    if let lastEventId { request.setValue(String(lastEventId), forHTTPHeaderField: "Last-Event-ID") }
                    let (bytes, response) = try await session.bytes(for: request, delegate: NoRedirects.shared)
                    let http = try Self.httpResponse(response)
                    let type = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
                    guard http.statusCode == 200, type.hasPrefix("text/event-stream") else {
                        let data = try await Self.readCapped(bytes, expected: http.expectedContentLength)
                        try Self.checkStatus(http, body: data)
                        // A 200 that isn't a stream is a JSON-RPC error (an unowned task, a bad Last-Event-ID).
                        let _: JSONValue = try Self.result(of: data, id: id, method: method)
                        throw A2AError.malformedResponse("\(method) answered without a stream")
                    }
                    var lines = SSELineBuffer()
                    var parser = SSEParser()
                    var seq: UInt64?
                    // Per event, not per line: the parser joins an event's `data:` lines (dev-1).
                    var eventBytes = 0
                    for try await byte in bytes {
                        watchdog.touch()
                        eventBytes += 1
                        guard eventBytes <= Self.maxResponseBytes else { throw A2AError.responseTooLarge }
                        guard let line = lines.feed(byte) else { continue }
                        if line.isEmpty { eventBytes = 0 }
                        // `SSEParser` drops `id:`; the sequence is read here, beside it.
                        if line.hasPrefix("id:") { seq = UInt64(line.dropFirst(3).trimmingCharacters(in: .whitespaces)) }
                        if let sse = parser.feed(line) {
                            continuation.yield(StreamEvent(seq: seq, event: sse.event, data: sse.data))
                            seq = nil
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: watchdog.stop ?? error)
                }
                watchdog.cancel()
            }
            watchdog.start { task.cancel() }
            continuation.onTermination = { _ in task.cancel(); watchdog.cancel() }
        }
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

    private static func readCapped(_ bytes: URLSession.AsyncBytes, expected: Int64) async throws -> Data {
        guard expected <= Int64(maxResponseBytes) else { throw A2AError.responseTooLarge }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maxResponseBytes else { throw A2AError.responseTooLarge }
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
}
