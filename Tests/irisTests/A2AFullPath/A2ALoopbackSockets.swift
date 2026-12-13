import Foundation

/// #1729 S2: real loopback sockets for the a2a full-path test. A `URLProtocol` mock never opens a socket, so it can't
/// reproduce what failed live: a TCP flow that died without a FIN, which `URLSession.AsyncBytes` never woke from.

/// A listening TCP socket on 127.0.0.1 with a kernel-chosen port.
enum LoopbackSocket {
    /// `port` 0 takes any free one; a restart passes its old one, so whatever fronts it needn't move.
    static func listen(port: UInt16 = 0) throws -> (fd: Int32, port: UInt16) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = port.bigEndian
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, Darwin.listen(fd, 16) == 0 else {
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var actual = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
        return (fd, UInt16(bigEndian: actual.sin_port))
    }

    static func connect(port: UInt16) -> Int32? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = port.bigEndian
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard ok == 0 else { Darwin.close(fd); return nil }
        return fd
    }

    @discardableResult
    static func writeAll(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
        var offset = 0
        while offset < bytes.count {
            let n = bytes[offset...].withUnsafeBufferPointer { write(fd, $0.baseAddress, $0.count) }
            if n <= 0 { return false }
            offset += n
        }
        return true
    }
}

/// A one-request-per-connection HTTP/1.1 server. A handler answers whole (`Connection: close`) or holds the connection
/// as an event stream it writes to until it closes it, the way the gateway's SSE endpoints do.
final class LoopbackHTTPServer: @unchecked Sendable {
    struct Request: Sendable {
        let method: String
        let path: String
        let headers: [String: String]   // lowercased names
        let body: Data
        func header(_ name: String) -> String? { headers[name.lowercased()] }
    }

    /// An open event stream. `send` is false once the connection is gone.
    final class Stream: @unchecked Sendable {
        private let lock = NSLock()
        private var fd: Int32?
        let id = UUID()
        init(fd: Int32) { self.fd = fd }
        @discardableResult
        func send(_ text: String) -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard let fd else { return false }
            if LoopbackSocket.writeAll(fd, Array(text.utf8)) { return true }
            Darwin.close(fd)
            self.fd = nil
            return false
        }
        /// A FIN to the reader: the server ended the stream.
        func close() {
            lock.lock(); defer { lock.unlock() }
            if let fd { Darwin.close(fd) }
            fd = nil
        }
        var isOpen: Bool { lock.withLock { fd != nil } }
    }

    enum Response {
        case full(status: Int, body: Data)
        case stream((Stream) -> Void)
    }

    let port: UInt16
    private let listenFD: Int32
    private let lock = NSLock()
    private var connections: Set<Int32> = []
    private var stopped = false
    private let handle: @Sendable (Request) -> Response

    init(port: UInt16 = 0, handle: @escaping @Sendable (Request) -> Response) throws {
        (listenFD, self.port) = try LoopbackSocket.listen(port: port)
        self.handle = handle
        let thread = Thread { [self] in acceptLoop() }
        thread.name = "iris-test.a2a-gateway.accept"
        thread.start()
    }

    private func acceptLoop() {
        while true {
            let client = accept(listenFD, nil, nil)
            if client < 0 { return }
            var one: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            lock.lock()
            if stopped { lock.unlock(); Darwin.close(client); return }
            connections.insert(client)
            lock.unlock()
            let thread = Thread { [self] in serve(client) }
            thread.name = "iris-test.a2a-gateway.conn"
            thread.start()
        }
    }

    private func serve(_ fd: Int32) {
        guard let request = Self.read(fd) else { finish(fd); return }
        switch handle(request) {
        case .full(let status, let body):
            let head = "HTTP/1.1 \(status) \(status == 200 ? "OK" : "Status")\r\nContent-Type: application/json\r\n"
                + "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            LoopbackSocket.writeAll(fd, Array(head.utf8) + Array(body))
            finish(fd)
        case .stream(let open):
            let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n"
            guard LoopbackSocket.writeAll(fd, Array(head.utf8)) else { finish(fd); return }
            // The stream owns the fd from here; the handler closes it, or a stop does.
            let stream = Stream(fd: fd)
            lock.withLock { _ = connections.remove(fd); streams.append(stream) }
            open(stream)
        }
    }

    private var streams: [Stream] = []

    private func finish(_ fd: Int32) {
        lock.withLock { _ = connections.remove(fd) }
        Darwin.close(fd)
    }

    /// Stops listening and closes every connection, streams included, each with a FIN.
    func stop() {
        lock.lock()
        stopped = true
        let open = connections, live = streams
        connections = []
        streams = []
        lock.unlock()
        Darwin.shutdown(listenFD, SHUT_RDWR)
        Darwin.close(listenFD)
        for fd in open { Darwin.shutdown(fd, SHUT_RDWR) }
        for s in live { s.close() }
    }

    /// One request: its head, then `Content-Length` bytes of body.
    private static func read(_ fd: Int32) -> Request? {
        var buffer = [UInt8]()
        var chunk = [UInt8](repeating: 0, count: 8192)
        var headEnd: Int?
        while headEnd == nil {
            let n = recv(fd, &chunk, chunk.count, 0)
            if n <= 0 { return nil }
            buffer += chunk[0..<n]
            if let r = buffer.firstRange(of: Array("\r\n\r\n".utf8)) { headEnd = r.lowerBound }
            if buffer.count > 1 << 20 { return nil }
        }
        let head = String(decoding: buffer[0..<headEnd!], as: UTF8.self).components(separatedBy: "\r\n")
        let line = head[0].split(separator: " ")
        guard line.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for h in head.dropFirst() {
            guard let colon = h.firstIndex(of: ":") else { continue }
            headers[h[..<colon].lowercased()] = h[h.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        var body = Array(buffer[(headEnd! + 4)...])
        let length = Int(headers["content-length"] ?? "0") ?? 0
        while body.count < length {
            let n = recv(fd, &chunk, min(chunk.count, length - body.count), 0)
            if n <= 0 { return nil }
            body += chunk[0..<n]
        }
        return Request(method: String(line[0]), path: String(line[1]), headers: headers, body: Data(body))
    }
}

/// A TCP proxy between Iris and the gateway that can stall a live connection: it stops moving bytes either way and
/// closes nothing, so neither side sees a FIN. That's a dead flow as a network drop leaves it.
final class LoopbackFaultProxy: @unchecked Sendable {
    final class Link: @unchecked Sendable {
        let client: Int32
        let upstream: Int32
        /// The first bytes Iris sent, for telling an inbox stream from a heartbeat.
        let requestHead: String
        private let lock = NSLock()
        private var stalled = false
        private var closed = false
        init(client: Int32, upstream: Int32, requestHead: String) {
            self.client = client
            self.upstream = upstream
            self.requestHead = requestHead
        }
        var isStalled: Bool { lock.withLock { stalled } }
        var isClosed: Bool { lock.withLock { closed } }
        func stall() { lock.withLock { stalled = true } }
        func release() { lock.withLock { stalled = false } }
        func close() {
            lock.lock()
            guard !closed else { lock.unlock(); return }
            closed = true
            lock.unlock()
            Darwin.shutdown(client, SHUT_RDWR)
            Darwin.shutdown(upstream, SHUT_RDWR)
        }
    }

    let port: UInt16
    private let listenFD: Int32
    private let lock = NSLock()
    private let upstreamPort: UInt16
    private var links: [Link] = []
    private var stopped = false
    /// New links whose request matches are stalled from their first byte, until `releaseAll`.
    private var stallNew: (@Sendable (String) -> Bool)?

    init(upstreamPort: UInt16) throws {
        (listenFD, port) = try LoopbackSocket.listen()
        self.upstreamPort = upstreamPort
        let thread = Thread { [self] in acceptLoop() }
        thread.name = "iris-test.a2a-proxy.accept"
        thread.start()
    }

    func stallNewLinks(where match: (@Sendable (String) -> Bool)?) { lock.withLock { stallNew = match } }

    /// Releases every stalled link: bytes held in the kernel flow again.
    func releaseAll() { lock.withLock { links }.forEach { $0.release() } }

    /// Every live link whose request started with `prefix` (e.g. "GET /v1/agents/iris/inbox").
    func links(startingWith prefix: String) -> [Link] {
        lock.withLock { links.filter { !$0.isClosed && $0.requestHead.hasPrefix(prefix) } }
    }

    private func acceptLoop() {
        while true {
            let client = accept(listenFD, nil, nil)
            if client < 0 { return }
            var one: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            let thread = Thread { [self] in open(client) }
            thread.name = "iris-test.a2a-proxy.link"
            thread.start()
        }
    }

    private func open(_ client: Int32) {
        // The request's first bytes name the link before anything is forwarded.
        var first = [UInt8](repeating: 0, count: 8192)
        let n = recv(client, &first, first.count, 0)
        let target = lock.withLock { stopped ? nil : Optional(upstreamPort) }
        guard n > 0, let target, let upstream = LoopbackSocket.connect(port: target) else { Darwin.close(client); return }
        let link = Link(client: client, upstream: upstream, requestHead: String(decoding: first[0..<n], as: UTF8.self))
        let stall = lock.withLock { () -> Bool in
            links.append(link)
            return stallNew?(link.requestHead) == true
        }
        if stall {
            link.stall()
            // Hold even the request itself until released.
            while link.isStalled, !link.isClosed { usleep(10_000) }
        }
        guard LoopbackSocket.writeAll(upstream, Array(first[0..<n])) else { link.close(); return }
        let upDone = DispatchSemaphore(value: 0)
        let toServer = Thread { Self.pump(link, from: client, to: upstream); upDone.signal() }
        toServer.name = "iris-test.a2a-proxy.up"
        toServer.start()
        Self.pump(link, from: upstream, to: client)
        link.close()
        // Shut down first, which wakes the other pump from poll, recv or a blocked send, and wait for it before the
        // numbers are freed: a later accept or connect could reuse them under it.
        Darwin.shutdown(client, SHUT_RDWR)
        Darwin.shutdown(upstream, SHUT_RDWR)
        _ = upDone.wait(timeout: .now() + 5)   // the pump exits within one 50 ms poll of the shutdown
        Darwin.close(client)
        Darwin.close(upstream)
    }

    /// Moves bytes until either side closes. A stalled link reads nothing and writes nothing until released.
    private static func pump(_ link: Link, from: Int32, to: Int32) {
        var buffer = [UInt8](repeating: 0, count: 16384)
        while !link.isClosed {
            if link.isStalled { usleep(10_000); continue }
            var pfd = pollfd(fd: from, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, 50)
            if ready == 0 { continue }
            if ready < 0 { break }
            // Stalled while waiting: leave the bytes in the kernel, as a dead path does.
            if link.isStalled { continue }
            let n = recv(from, &buffer, buffer.count, 0)
            if n <= 0 { break }
            if !LoopbackSocket.writeAll(to, Array(buffer[0..<n])) { break }
        }
        link.close()
    }

    func stop() {
        lock.lock()
        stopped = true
        let all = links
        lock.unlock()
        Darwin.shutdown(listenFD, SHUT_RDWR)
        Darwin.close(listenFD)
        for link in all { link.release(); link.close() }
    }
}
