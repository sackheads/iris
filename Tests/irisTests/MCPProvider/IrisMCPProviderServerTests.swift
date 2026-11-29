import Testing
import Foundation
import Network
import Security
@testable import IrisKit
import MCP

private func temporaryTestDirectory() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("iris-mcp-server-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

private struct Fixture {
    let keychain: KeychainManager
    let registry: ProviderTokenRegistry
    let mailbox: ProviderMailbox
    let artifactStore: ProviderArtifactStore
    let doorGate: ProviderRequestGate
    let mailboxGate: ProviderRequestGate
    let server: IrisMCPProviderServer
    let doorCallCounter: CallCounter

    static func build(doorGateCapacity: Int = 1000, mailboxGateCapacity: Int = 1000,
                      closeGuestSession: @escaping @Sendable (String) async -> Void = { _ in },
                      guestDriver: ((ProviderTokenRegistry, ProviderMailbox) -> GuestSessionDriver)? = nil,
                      serverConstructedHook: (@Sendable (Server, StatelessHTTPServerTransport) -> Void)? = nil) -> Fixture {
        let keychain = KeychainManager(serviceSuffix: ".test-\(UUID().uuidString)", inMemory: true)
        let registry = ProviderTokenRegistry(keychain: keychain)
        let mailbox = ProviderMailbox(registry: registry)
        let artifactStore = ProviderArtifactStore(root: temporaryTestDirectory(),
                                                  isRegistered: { registry.isRegistered(clientId: $0) })
        let counter = CallCounter()
        let door = SelfReportDoor(
            windowOwnerReader: { counter.increment(); return "com.example.test" },
            responderClassReader: { counter.increment(); return "NSView" },
            composerStateReader: {
                counter.increment()
                return SelfReportDoor.ComposerState(isPresent: false, isFirstResponder: false, isEmpty: true)
            },
            turnStateReader: { counter.increment(); return SelfReportDoor.TurnState(any: false, count: 0) },
            activationReader: { counter.increment(); return (true, true) },
            eventRingReader: { [] }
        )
        let doorGate = ProviderRequestGate(registry: registry, capacity: doorGateCapacity, refillInterval: .seconds(60))
        let mailboxGate = ProviderRequestGate(registry: registry, capacity: mailboxGateCapacity, refillInterval: .seconds(60))
        let server = IrisMCPProviderServer(tokenRegistry: registry, mailbox: mailbox, artifactStore: artifactStore,
                                           door: door, doorGate: doorGate, mailboxGate: mailboxGate, port: 0,
                                           closeGuestSession: closeGuestSession,
                                           guestDriver: guestDriver?(registry, mailbox),
                                           serverConstructedHook: serverConstructedHook)
        return Fixture(keychain: keychain, registry: registry, mailbox: mailbox, artifactStore: artifactStore,
                       doorGate: doorGate, mailboxGate: mailboxGate, server: server, doorCallCounter: counter)
    }
}

// MARK: - minimal raw TCP helper (mirrors LoopbackHTTPListenerTests' RawConnection, scoped here
// to this file's one real-socket preBodyCheck test — never reads a body, so no Content-Length
// framing beyond what's needed to prove that)

private final class OneShotResumer<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?
    init(_ continuation: CheckedContinuation<T, Never>) { self.continuation = continuation }
    func resume(_ value: T) {
        lock.lock(); let c = continuation; continuation = nil; lock.unlock()
        c?.resume(returning: value)
    }
}

private final class OneShotThrowingResumer: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    init(_ continuation: CheckedContinuation<Void, Error>) { self.continuation = continuation }
    func resume() {
        lock.lock(); let c = continuation; continuation = nil; lock.unlock()
        c?.resume()
    }
    func resume(throwing error: Error) {
        lock.lock(); let c = continuation; continuation = nil; lock.unlock()
        c?.resume(throwing: error)
    }
}

private final class RawConnection: @unchecked Sendable {
    let connection: NWConnection
    init(_ connection: NWConnection) { self.connection = connection }

    func send(_ string: String) async throws {
        // hang-ok: [completion] resumed by .contentProcessed, which Network calls once the bytes are taken or the connection fails
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: Data(string.utf8), completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    func readSome(timeout: TimeInterval) async -> String? {
        // hang-ok: [bounded] OneShotResumer raced against asyncAfter(timeout)
        await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            let resumer = OneShotResumer(continuation)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                resumer.resume(data.flatMap { String(data: $0, encoding: .utf8) })
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { resumer.resume(nil) }
        }
    }

    func cancel() { connection.cancel() }
}

private func rawConnect(port: UInt16) async throws -> RawConnection {
    let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
    let raw = RawConnection(connection)
    // #1340: bounded, as `LoopbackHTTPListenerTests.rawConnect` is: `.waiting` forever would otherwise park
    // a bare continuation that `.timeLimit` cannot end (#428).
    let ready = Task<Void, any Error> {
        // hang-ok: [bounded] inside a Task awaited with value(of:within: 10)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let resumer = OneShotThrowingResumer(continuation)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: resumer.resume()
                case .failed(let error): resumer.resume(throwing: error)
                case .cancelled: resumer.resume(throwing: CancellationError())
                default: break
                }
            }
            connection.start(queue: .global())
        }
    }
    do { try await value(of: ready, within: 10) } catch { connection.cancel(); throw error }
    return raw
}

/// A teardown that never returns until the test releases it (#1490).
private final class HungTeardown: @unchecked Sendable {
    private let lock = NSLock()
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var released = false
    private var didEnter = false
    var entered: Bool { lock.withLock { didEnter } }

    func wait() async {
        // hang-ok: [bounded] only ever awaited inside the 504 path's 0.25 s withTimeout, and released by the test's defer
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let resumeNow: Bool = lock.withLock {
                didEnter = true
                if released { return true }
                waiters.append(c)
                return false
            }
            if resumeNow { c.resume() }
        }
    }

    func release() {
        let pending: [CheckedContinuation<Void, Never>] = lock.withLock {
            released = true
            defer { waiters = [] }
            return waiters
        }
        pending.forEach { $0.resume() }
    }
}

private final class TransportBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _transport: StatelessHTTPServerTransport?
    var transport: StatelessHTTPServerTransport? {
        get { lock.withLock { _transport } }
        set { lock.withLock { _transport = newValue } }
    }
}

private func rpcBody(method: String, id: Int? = 1, params: [String: Any]? = nil) -> Data {
    var obj: [String: Any] = ["jsonrpc": "2.0", "method": method]
    if let id { obj["id"] = id }
    if let params { obj["params"] = params }
    return try! JSONSerialization.data(withJSONObject: obj)
}

private func httpRequest(body: Data, token: String?, method: String = "POST", extraHeaders: [String: String] = [:], omitHeaders: Set<String> = []) -> HTTPRequest {
    var headers = ["Content-Type": "application/json", "Accept": "application/json"]
    for name in omitHeaders { headers.removeValue(forKey: name) }
    for (name, value) in extraHeaders { headers[name] = value }
    if let token { headers["Authorization"] = "Bearer \(token)" }
    return HTTPRequest(method: method, headers: headers, body: body, path: "/")
}

private func isErrorResponse(_ response: HTTPResponse) -> Bool {
    response.statusCode >= 400
}

private func decodedBody(_ response: HTTPResponse) -> [String: Any]? {
    guard let data = response.bodyData else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}

@Suite("IrisMCPProviderServer", .timeLimit(.minutes(1)))
struct IrisMCPProviderServerTests {
    @Test("initialize, tools/list, ping, and a tool call are all rejected pre-Server on a missing, malformed, or unknown-but-well-formed token")
    func allMethodsAuthEnforcedBeforeServerConstruction() async throws {
        let fixture = Fixture.build(doorGateCapacity: 1, mailboxGateCapacity: 1)
        let unissued = "unissued-token-xyz"

        for token in [nil, "garbage", unissued] {
            for body in [
                rpcBody(method: "initialize", params: ["protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": "t", "version": "1"]]),
                rpcBody(method: "tools/list"),
                rpcBody(method: "ping"),
                rpcBody(method: "tools/call", params: ["name": "iris_window_owner"]),
            ] {
                let response = await fixture.server.handleAuthenticated(httpRequest(body: body, token: token))
                #expect(isErrorResponse(response), "token=\(String(describing: token))")
            }
        }
        #expect(fixture.doorCallCounter.value == 0)
        // Neither gate's single unit of budget was spent by any of the rejected attempts.
        let goodToken = try fixture.registry.issueToken(forClientId: "a")
        let realDoorCall = await fixture.server.handleAuthenticated(
            httpRequest(body: rpcBody(method: "tools/call", params: ["name": "iris_window_owner"]), token: goodToken))
        #expect(!isErrorResponse(realDoorCall))
    }

    @Test("a JSON-RPC batch (top-level array) body is rejected before any gate is touched")
    func batchBodyRejected() async throws {
        let fixture = Fixture.build()
        let token = try fixture.registry.issueToken(forClientId: "a")
        let batchBody = try! JSONSerialization.data(withJSONObject: [
            ["jsonrpc": "2.0", "id": 1, "method": "ping"],
            ["jsonrpc": "2.0", "id": 2, "method": "ping"],
        ])
        let response = await fixture.server.handleAuthenticated(httpRequest(body: batchBody, token: token))
        #expect(isErrorResponse(response))
    }

    @Test("initialize, tools/list, and ping consume no gate budget; only tools/call does")
    func onlyToolCallConsumesBudget() async throws {
        let fixture = Fixture.build(doorGateCapacity: 1, mailboxGateCapacity: 1)
        let token = try fixture.registry.issueToken(forClientId: "a")
        for _ in 0..<5 {
            for method in ["initialize", "tools/list", "ping"] {
                let body = method == "initialize"
                    ? rpcBody(method: method, params: ["protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": "t", "version": "1"]])
                    : rpcBody(method: method)
                let response = await fixture.server.handleAuthenticated(httpRequest(body: body, token: token))
                #expect(!isErrorResponse(response), "method=\(method)")
            }
        }
        // The door gate's single unit is still available.
        let doorCall = await fixture.server.handleAuthenticated(
            httpRequest(body: rpcBody(method: "tools/call", params: ["name": "iris_window_owner"]), token: token))
        #expect(!isErrorResponse(doorCall))
        // Now it's spent.
        let secondDoorCall = await fixture.server.handleAuthenticated(
            httpRequest(body: rpcBody(method: "tools/call", params: ["name": "iris_responder_class"]), token: token))
        #expect(isErrorResponse(secondDoorCall))
    }

    @Test("a door tool call over its gate's budget never reaches the door's MainActor hop")
    func doorBudgetExceededNeverConstructsDoor() async throws {
        let fixture = Fixture.build(doorGateCapacity: 1, mailboxGateCapacity: 1000)
        let token = try fixture.registry.issueToken(forClientId: "a")
        let first = await fixture.server.handleAuthenticated(
            httpRequest(body: rpcBody(method: "tools/call", params: ["name": "iris_window_owner"]), token: token))
        #expect(!isErrorResponse(first))
        let countAfterFirst = fixture.doorCallCounter.value
        let second = await fixture.server.handleAuthenticated(
            httpRequest(body: rpcBody(method: "tools/call", params: ["name": "iris_window_owner"]), token: token))
        #expect(isErrorResponse(second))
        #expect(fixture.doorCallCounter.value == countAfterFirst)
    }

    @Test("a method not on the allowlist is refused, spending neither gate's budget")
    func disallowedMethodRefused() async throws {
        let fixture = Fixture.build(doorGateCapacity: 1, mailboxGateCapacity: 1)
        let token = try fixture.registry.issueToken(forClientId: "a")
        for body in [
            rpcBody(method: "prompts/list"),
            rpcBody(method: "logging/setLevel"),
            rpcBody(method: "tools/call", params: ["name": "not_a_real_tool"]),
        ] {
            let response = await fixture.server.handleAuthenticated(httpRequest(body: body, token: token))
            #expect(isErrorResponse(response))
        }
        let doorCall = await fixture.server.handleAuthenticated(
            httpRequest(body: rpcBody(method: "tools/call", params: ["name": "iris_window_owner"]), token: token))
        #expect(!isErrorResponse(doorCall))
        let mailboxCall = await fixture.server.handleAuthenticated(
            httpRequest(body: rpcBody(method: "tools/call", params: ["name": "iris_discover"]), token: token))
        #expect(!isErrorResponse(mailboxCall))
    }

    @Test("resources/read is charged to mailboxGate, not left free or uncharged")
    func resourcesReadChargedToMailboxGate() async throws {
        let fixture = Fixture.build(doorGateCapacity: 1000, mailboxGateCapacity: 1)
        let tokenA = try fixture.registry.issueToken(forClientId: "a")
        let tokenB = try fixture.registry.issueToken(forClientId: "b")
        let sha = try await fixture.artifactStore.put(bytes: Data("hello".utf8), from: "a")
        try await fixture.artifactStore.authorize(sha256: sha, by: "a", adding: ["b"])

        let first = await fixture.server.handleAuthenticated(
            httpRequest(body: rpcBody(method: "resources/read", params: ["uri": "iris-artifact://\(sha)"]), token: tokenB))
        #expect(!isErrorResponse(first))
        let second = await fixture.server.handleAuthenticated(
            httpRequest(body: rpcBody(method: "resources/read", params: ["uri": "iris-artifact://\(sha)"]), token: tokenB))
        #expect(isErrorResponse(second))
        // doorGate is untouched by either call.
        let doorCall = await fixture.server.handleAuthenticated(
            httpRequest(body: rpcBody(method: "tools/call", params: ["name": "iris_window_owner"]), token: tokenA))
        #expect(!isErrorResponse(doorCall))
    }

    @Test("resources/list and resources/templates/list are free and return an empty list")
    func resourcesListReturnsEmpty() async throws {
        let fixture = Fixture.build(doorGateCapacity: 1, mailboxGateCapacity: 1)
        let token = try fixture.registry.issueToken(forClientId: "a")
        for method in ["resources/list", "resources/templates/list"] {
            let response = await fixture.server.handleAuthenticated(httpRequest(body: rpcBody(method: method), token: token))
            #expect(!isErrorResponse(response), "method=\(method)")
        }
        // Neither gate was touched.
        let doorCall = await fixture.server.handleAuthenticated(
            httpRequest(body: rpcBody(method: "tools/call", params: ["name": "iris_window_owner"]), token: token))
        #expect(!isErrorResponse(doorCall))
        let mailboxCall = await fixture.server.handleAuthenticated(
            httpRequest(body: rpcBody(method: "tools/call", params: ["name": "iris_discover"]), token: token))
        #expect(!isErrorResponse(mailboxCall))
    }

    @Test("a body with a duplicate top-level JSON key is rejected at the gate, never reaches dispatch")
    func duplicateTopLevelKeyRejected() async throws {
        let fixture = Fixture.build()
        let token = try fixture.registry.issueToken(forClientId: "a")
        let raw = """
        {"jsonrpc":"2.0","id":1,"method":"ping","method":"tools/call"}
        """
        let response = await fixture.server.handleAuthenticated(httpRequest(body: Data(raw.utf8), token: token))
        #expect(isErrorResponse(response))
    }

    @Test("a body with a duplicate key inside params is rejected too, not just at the top level")
    func duplicateParamsKeyRejected() async throws {
        let fixture = Fixture.build()
        let token = try fixture.registry.issueToken(forClientId: "a")
        let raw = """
        {"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"iris_window_owner","name":"iris_send"}}
        """
        let response = await fixture.server.handleAuthenticated(httpRequest(body: Data(raw.utf8), token: token))
        #expect(isErrorResponse(response))
    }

    @Test("an unlisted notification is accepted and dropped, not refused")
    func unlistedNotificationAcceptedAndDropped() async throws {
        let fixture = Fixture.build(doorGateCapacity: 1, mailboxGateCapacity: 1)
        let token = try fixture.registry.issueToken(forClientId: "a")
        let response = await fixture.server.handleAuthenticated(
            httpRequest(body: rpcBody(method: "notifications/cancelled", id: nil), token: token))
        #expect(!isErrorResponse(response))
        // Neither gate was touched.
        let doorCall = await fixture.server.handleAuthenticated(
            httpRequest(body: rpcBody(method: "tools/call", params: ["name": "iris_window_owner"]), token: token))
        #expect(!isErrorResponse(doorCall))
    }

    @Test("the tools/list response names exactly the tool names the dispatch allowlist accepts")
    func listToolsMatchesDispatchAllowlist() async throws {
        let fixture = Fixture.build()
        let token = try fixture.registry.issueToken(forClientId: "a")
        let response = await fixture.server.handleAuthenticated(httpRequest(body: rpcBody(method: "tools/list"), token: token))
        #expect(!isErrorResponse(response))
        let json = decodedBody(response)
        let result = json?["result"] as? [String: Any]
        let tools = result?["tools"] as? [[String: Any]]
        let names = Set((tools ?? []).compactMap { $0["name"] as? String })
        #expect(names == IrisMCPProviderServer.allToolNames)
    }

    @Test("two clients can each initialize without the second failing on \"already initialized\"")
    func secondClientInitializeSucceeds() async throws {
        let fixture = Fixture.build()
        let tokenA = try fixture.registry.issueToken(forClientId: "a")
        let tokenB = try fixture.registry.issueToken(forClientId: "b")
        let initBody = rpcBody(method: "initialize", params: ["protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": "t", "version": "1"]])
        let first = await fixture.server.handleAuthenticated(httpRequest(body: initBody, token: tokenA))
        #expect(!isErrorResponse(first))
        let second = await fixture.server.handleAuthenticated(httpRequest(body: initBody, token: tokenB))
        #expect(!isErrorResponse(second))
    }

    @Test("the initialize response advertises both a tools and a resources capability")
    func initializeAdvertisesCapabilities() async throws {
        let fixture = Fixture.build()
        let token = try fixture.registry.issueToken(forClientId: "a")
        let initBody = rpcBody(method: "initialize", params: ["protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": "t", "version": "1"]])
        let response = await fixture.server.handleAuthenticated(httpRequest(body: initBody, token: token))
        #expect(!isErrorResponse(response))
        let json = decodedBody(response)
        let result = json?["result"] as? [String: Any]
        let capabilities = result?["capabilities"] as? [String: Any]
        #expect(capabilities?["tools"] != nil)
        #expect(capabilities?["resources"] != nil)
    }

    @Test("the per-request Server and transport are stopped after handleRequest returns, on every request")
    func perRequestServerIsTornDown() async throws {
        let box = TransportBox()
        let fixture = Fixture.build(serverConstructedHook: { _, transport in box.transport = transport })
        let token = try fixture.registry.issueToken(forClientId: "a")
        for _ in 0..<5 {
            box.transport = nil
            let response = await fixture.server.handleAuthenticated(httpRequest(body: rpcBody(method: "ping"), token: token))
            #expect(!isErrorResponse(response))
            let transport = try #require(box.transport)
            // A terminated transport answers every further handleRequest with a fixed "Not
            // Found" rather than routing it anywhere — proof stop() actually ran, not just that
            // the call compiles.
            let postTeardown = await transport.handleRequest(httpRequest(body: rpcBody(method: "ping"), token: token))
            #expect(postTeardown.statusCode == 404)
        }
    }

    /// #1490: the 504 path awaits its own stop, so a 504 means torn down. With the cancellation handler's detached stop held back
    /// (it never runs), that awaited stop alone must leave the transport answering 404; the race it closes got a 500.
    @Test("a request that exceeds requestDeadline is torn down before its 504 is sent, not whenever the abandoned operation gets around to it",
          arguments: [false, true])
    func timedOutRequestTornDownPromptly(holdCancelTeardown: Bool) async throws {
        let keychain = KeychainManager(serviceSuffix: ".test-\(UUID().uuidString)", inMemory: true)
        let registry = ProviderTokenRegistry(keychain: keychain)
        let mailbox = ProviderMailbox(registry: registry)
        let artifactStore = ProviderArtifactStore(root: temporaryTestDirectory(), isRegistered: { registry.isRegistered(clientId: $0) })
        // A door whose MainActor read blocks far longer than requestDeadline, so
        // handleAuthenticated's own timeout fires first; the door's own internal race (5s here,
        // well above requestDeadline) is what eventually lets the blocked reader return, in the
        // background, long after the 504 was already sent.
        let door = SelfReportDoor(
            windowOwnerReader: { Thread.sleep(forTimeInterval: 0.3); return "slow" },
            responderClassReader: { "NSView" },
            composerStateReader: { .init(isPresent: false, isFirstResponder: false, isEmpty: true) },
            turnStateReader: { .init(any: false, count: 0) },
            activationReader: { (true, true) },
            eventRingReader: { [] },
            mainActorTimeout: .seconds(5))
        let doorGate = ProviderRequestGate(registry: registry, capacity: 1000, refillInterval: .seconds(60))
        let mailboxGate = ProviderRequestGate(registry: registry, capacity: 1000, refillInterval: .seconds(60))
        let box = TransportBox()
        // Held back, the cancellation handler's stop never runs, so only the 504 path's own stop can tear it down.
        let cancelTeardown: @Sendable (MCP.Server) -> Void
        if holdCancelTeardown {
            cancelTeardown = { _ in }
        } else {
            cancelTeardown = { server in Task { await server.stop() } }
        }
        let server = IrisMCPProviderServer(tokenRegistry: registry, mailbox: mailbox, artifactStore: artifactStore,
                                           door: door, doorGate: doorGate, mailboxGate: mailboxGate, port: 0,
                                           requestDeadline: .milliseconds(20),
                                           serverConstructedHook: { _, transport in box.transport = transport },
                                           cancelTeardown: cancelTeardown)
        let token = try registry.issueToken(forClientId: "a")

        let response = await server.handleAuthenticated(
            httpRequest(body: rpcBody(method: "tools/call", params: ["name": "iris_window_owner"]), token: token))
        #expect(response.statusCode == 504)

        let transport = try #require(box.transport)
        let postTeardown = await transport.handleRequest(httpRequest(body: rpcBody(method: "ping"), token: token))
        #expect(postTeardown.statusCode == 404, "the transport must already be torn down, not merely eventually torn down once the abandoned operation finishes")
    }

    /// The planner's #1490 condition: the 504 path's stop is bounded, so a stop that never returns still lets the 504 go.
    @Test("a deadline whose teardown never returns still answers 504, within the grace")
    func hungTeardownStillAnswers504() async throws {
        let keychain = KeychainManager(serviceSuffix: ".test-\(UUID().uuidString)", inMemory: true)
        let registry = ProviderTokenRegistry(keychain: keychain)
        let mailbox = ProviderMailbox(registry: registry)
        let artifactStore = ProviderArtifactStore(root: temporaryTestDirectory(), isRegistered: { registry.isRegistered(clientId: $0) })
        let door = SelfReportDoor(
            windowOwnerReader: { Thread.sleep(forTimeInterval: 0.3); return "slow" },
            responderClassReader: { "NSView" },
            composerStateReader: { .init(isPresent: false, isFirstResponder: false, isEmpty: true) },
            turnStateReader: { .init(any: false, count: 0) },
            activationReader: { (true, true) },
            eventRingReader: { [] },
            mainActorTimeout: .seconds(5))
        let doorGate = ProviderRequestGate(registry: registry, capacity: 1000, refillInterval: .seconds(60))
        let mailboxGate = ProviderRequestGate(registry: registry, capacity: 1000, refillInterval: .seconds(60))
        let hung = HungTeardown()
        defer { hung.release() }
        let server = IrisMCPProviderServer(tokenRegistry: registry, mailbox: mailbox, artifactStore: artifactStore,
                                           door: door, doorGate: doorGate, mailboxGate: mailboxGate, port: 0,
                                           requestDeadline: .milliseconds(20),
                                           deadlineTeardown: { _ in await hung.wait() })
        let token = try registry.issueToken(forClientId: "a")
        let request = httpRequest(body: rpcBody(method: "tools/call", params: ["name": "iris_window_owner"]), token: token)

        let started = TestClock.now()
        let response = try await value(of: Task { await server.handleAuthenticated(request) }, within: 10)
        #expect(response.statusCode == 504)
        #expect(TestClock.seconds(since: started) < 5, "the hung teardown held the 504")
        #expect(hung.entered, "the 504 path did try to stop the server")
    }

    @Test("iris_discover over a real loopback socket returns Iris's own identity, never a client roster")
    func discoverReturnsIrisIdentityOverHTTP() async throws {
        let fixture = Fixture.build()
        _ = try fixture.registry.issueToken(forClientId: "a")
        _ = try fixture.registry.issueToken(forClientId: "b")
        let realToken = try fixture.registry.issueToken(forClientId: "caller")

        try await fixture.server.start()
        defer { Task { await fixture.server.stop() } }
        let port = try #require(fixture.server.boundPort)

        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(realToken)", forHTTPHeaderField: "Authorization")
        request.httpBody = rpcBody(method: "tools/call", params: ["name": "iris_discover"])

        let (data, urlResponse) = try await URLSession.shared.data(for: request)
        let httpURLResponse = try #require(urlResponse as? HTTPURLResponse)
        #expect(httpURLResponse.statusCode == 200)

        let json = try #require((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])
        let result = json["result"] as? [String: Any]
        let structured = result?["structuredContent"] as? [String: Any]
        #expect(structured?["peerId"] as? String == "iris")
        let bodyString = String(data: data, encoding: .utf8) ?? ""
        #expect(!bodyString.contains("\"a\""))
        #expect(!bodyString.contains("\"b\""))
    }

    @Test("over a real loopback socket, a bad token gets 401 from preBodyCheck and never reaches the door")
    func realSocketBadTokenNeverReachesHandler() async throws {
        let fixture = Fixture.build()
        try await fixture.server.start()
        defer { Task { await fixture.server.stop() } }
        let port = try #require(fixture.server.boundPort)

        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer not-a-real-token", forHTTPHeaderField: "Authorization")
        request.httpBody = rpcBody(method: "tools/call", params: ["name": "iris_window_owner"])

        let (_, urlResponse) = try await URLSession.shared.data(for: request)
        let httpURLResponse = try #require(urlResponse as? HTTPURLResponse)
        #expect(httpURLResponse.statusCode == 401)
        #expect(fixture.doorCallCounter.value == 0)
    }

    @Test("preBodyAuthCheck answers a bad token before the body is ever read, over a real socket")
    func preBodyAuthCheckNeverReadsTheBody() async throws {
        let fixture = Fixture.build()
        try await fixture.server.start()
        defer { Task { await fixture.server.stop() } }
        let port = try #require(fixture.server.boundPort)

        // A huge Content-Length with no body ever sent: if the token check ran only after the
        // body was buffered, this would hang waiting for bytes that never arrive. Answering
        // within 2s proves the 401 came from preBodyCheck, not from handleAuthenticated's own
        // (identical-looking, but post-body-read) auth check.
        let connection = try await rawConnect(port: port)
        try await connection.send("POST / HTTP/1.1\r\nAuthorization: Bearer nope\r\nContent-Length: 1000000\r\n\r\n")
        let response = await connection.readSome(timeout: 2)
        #expect(response?.contains("401") == true)
        #expect(fixture.doorCallCounter.value == 0)
        connection.cancel()
    }

    @Test("sending a file reference authorizes Iris, but nobody else")
    func sendAuthorizesIrisOnly() async throws {
        let fixture = Fixture.build()
        let tokenA = try fixture.registry.issueToken(forClientId: "a")
        _ = try fixture.registry.issueToken(forClientId: "b")

        let putResponse = await fixture.server.handleAuthenticated(
            httpRequest(body: rpcBody(method: "tools/call", params: ["name": "artifact_put", "arguments": ["bytes": Data("hi".utf8).base64EncodedString()]]), token: tokenA))
        #expect(!isErrorResponse(putResponse))
        let sha = ((decodedBody(putResponse)?["result"] as? [String: Any])?["structuredContent"] as? [String: Any])?["sha256"] as? String
        let sha256 = try #require(sha)

        let sendResponse = await fixture.server.handleAuthenticated(
            httpRequest(body: rpcBody(method: "tools/call", params: ["name": "iris_send", "arguments": ["text": "hi", "fileRefs": [sha256]]]), token: tokenA))
        #expect(!isErrorResponse(sendResponse))

        #expect(try await fixture.artifactStore.get(sha256: sha256, requestingClientId: ProviderTokenRegistry.reservedClientId) == Data("hi".utf8))
        await #expect(throws: ProviderArtifactStore.ArtifactError.unauthorized) {
            try await fixture.artifactStore.get(sha256: sha256, requestingClientId: "b")
        }
    }

    @Test("a client cannot name an object it never held and thereby grant Iris access to someone else's upload")
    func sendCannotGrantAccessToAnUnheldHash() async throws {
        let fixture = Fixture.build()
        let tokenA = try fixture.registry.issueToken(forClientId: "a")
        let tokenC = try fixture.registry.issueToken(forClientId: "c")
        let sha = try await fixture.artifactStore.put(bytes: Data("secret".utf8), from: "a")

        let sendResponse = await fixture.server.handleAuthenticated(
            httpRequest(body: rpcBody(method: "tools/call", params: ["name": "iris_send", "arguments": ["text": "claiming", "fileRefs": [sha]]]), token: tokenC))
        _ = sendResponse  // isError content, not a transport error — the request itself still "succeeds" at the transport level
        let cStatus = await fixture.mailbox.status(for: "c")
        #expect(cStatus.pendingCount == 0)
        await #expect(throws: ProviderArtifactStore.ArtifactError.unauthorized) {
            try await fixture.artifactStore.get(sha256: sha, requestingClientId: ProviderTokenRegistry.reservedClientId)
        }
        _ = tokenA
    }

    @Test("the listener's handleTimeout always sits strictly above requestDeadline")
    func listenerLimitsMarginAboveRequestDeadline() {
        for deadline: Duration in [.milliseconds(20), .seconds(1), .seconds(10), .seconds(60)] {
            let limits = IrisMCPProviderServer.listenerLimits(requestDeadline: deadline)
            #expect(limits.handleTimeout > deadline)
        }
    }

    @Test("the caller's real method and headers reach the SDK's own validation pipeline, not a fixed stand-in")
    func realRequestReachesSDKValidation() async throws {
        let fixture = Fixture.build()
        let token = try fixture.registry.issueToken(forClientId: "a")

        let wrongMethod = await fixture.server.handleAuthenticated(
            httpRequest(body: rpcBody(method: "ping"), token: token, method: "PUT"))
        #expect(wrongMethod.statusCode == 405)

        let noAccept = await fixture.server.handleAuthenticated(
            httpRequest(body: rpcBody(method: "ping"), token: token, omitHeaders: ["Accept"]))
        #expect(isErrorResponse(noAccept))

        let noContentType = await fixture.server.handleAuthenticated(
            httpRequest(body: rpcBody(method: "ping"), token: token, omitHeaders: ["Content-Type"]))
        #expect(isErrorResponse(noContentType))
    }

    @Test("iris_send refuses a malformed shape outright rather than silently defaulting it")
    func sendRejectsMalformedShape() async throws {
        let fixture = Fixture.build()
        let token = try fixture.registry.issueToken(forClientId: "a")

        let nonStringText = await fixture.server.handleAuthenticated(
            httpRequest(body: rpcBody(method: "tools/call", params: ["name": "iris_send", "arguments": ["text": 5]]), token: token))
        var body = try #require(decodedBody(nonStringText))
        var result = try #require(body["result"] as? [String: Any])
        #expect(result["isError"] as? Bool == true)

        let nonArrayFileRefs = await fixture.server.handleAuthenticated(
            httpRequest(body: rpcBody(method: "tools/call", params: ["name": "iris_send", "arguments": ["text": "x", "fileRefs": "not-an-array"]]), token: token))
        body = try #require(decodedBody(nonArrayFileRefs))
        result = try #require(body["result"] as? [String: Any])
        #expect(result["isError"] as? Bool == true)

        let mixedFileRefs = await fixture.server.handleAuthenticated(
            httpRequest(body: rpcBody(method: "tools/call", params: ["name": "iris_send", "arguments": ["text": "x", "fileRefs": [String(repeating: "a", count: 64), 5]]]), token: token))
        body = try #require(decodedBody(mixedFileRefs))
        result = try #require(body["result"] as? [String: Any])
        #expect(result["isError"] as? Bool == true)

        // Nothing above should have reached mailbox.send: a real send still gets sequence 1.
        let realSend = try await fixture.mailbox.send(from: "a", text: "first real one", fileRefs: [])
        #expect(realSend.sequence == 1)
    }

    @Test("iris_send rejects an oversized fileRefs list, never delivering the message")
    func sendRejectsTooManyFileRefs() async throws {
        let fixture = Fixture.build()
        let token = try fixture.registry.issueToken(forClientId: "a")
        let tooMany = Array(repeating: String(repeating: "a", count: 64), count: ProviderMailbox.maxFileRefsPerMessage + 1)

        let response = await fixture.server.handleAuthenticated(
            httpRequest(body: rpcBody(method: "tools/call", params: ["name": "iris_send", "arguments": ["text": "x", "fileRefs": tooMany]]), token: token))
        let body = try #require(decodedBody(response))
        let result = try #require(body["result"] as? [String: Any])
        #expect(result["isError"] as? Bool == true)

        // This proves the end state (refused, nothing sent), not that the count check runs
        // before the per-ref preflight — that ordering (cheap count check before N actor hops)
        // is verified by reading the code, not by this black-box test: a held hash repeated here
        // would preflight clean regardless of which check runs first, and `mailbox.send`'s own
        // count guard would still catch it afterward either way.
        let realSend = try await fixture.mailbox.send(from: "a", text: "first real one", fileRefs: [])
        #expect(realSend.sequence == 1)
    }

    @Test("a send refused at preflight never reaches mailbox.send at all, not send-then-retract")
    func sendPreflightNeverCallsMailboxSend() async throws {
        let fixture = Fixture.build()
        let tokenC = try fixture.registry.issueToken(forClientId: "c")
        let unheldHash = String(repeating: "a", count: 64)

        _ = await fixture.server.handleAuthenticated(
            httpRequest(body: rpcBody(method: "tools/call", params: ["name": "iris_send", "arguments": ["text": "x", "fileRefs": [unheldHash]]]), token: tokenC))

        // ProviderMailbox.send's sequence counter is monotonic and never rewound by retract — if
        // the bad-ref attempt above had reached mailbox.send at all (then been retracted), this
        // next, valid send would get sequence 2, not 1.
        let validMessage = try await fixture.mailbox.send(from: "c", text: "first real message", fileRefs: [])
        #expect(validMessage.sequence == 1)
    }

    @Test("a send with one valid and one invalid fileRef delivers nothing, not a partially-authorized message")
    func sendWithOneBadRefDeliversNoMessage() async throws {
        let fixture = Fixture.build()
        let tokenA = try fixture.registry.issueToken(forClientId: "a")
        let sha1 = try await fixture.artifactStore.put(bytes: Data("one".utf8), from: "a")
        let sha2 = String(repeating: "b", count: 64)  // never uploaded, never authorized

        _ = await fixture.server.handleAuthenticated(
            httpRequest(body: rpcBody(method: "tools/call", params: ["name": "iris_send", "arguments": ["text": "x", "fileRefs": [sha1, sha2]]]), token: tokenA))

        let aStatus = await fixture.mailbox.status(for: "a")
        #expect(aStatus.pendingCount == 0)
        await #expect(throws: ProviderArtifactStore.ArtifactError.unauthorized) {
            try await fixture.artifactStore.get(sha256: sha1, requestingClientId: ProviderTokenRegistry.reservedClientId)
        }
    }

    @Test("a tool call argument named from, clientId, or to is ignored; provenance is the resolved token's client id and the recipient is always Iris")
    func toolArgumentsCannotOverrideResolvedIdentity() async throws {
        let fixture = Fixture.build()
        let tokenA = try fixture.registry.issueToken(forClientId: "a")
        _ = try fixture.registry.issueToken(forClientId: "b")
        _ = try fixture.registry.issueToken(forClientId: "c")

        _ = await fixture.server.handleAuthenticated(
            httpRequest(body: rpcBody(method: "tools/call",
                                      params: ["name": "iris_send", "arguments": ["text": "x", "from": "b", "to": "c", "clientId": "b"]]),
                        token: tokenA))

        let bStatus = await fixture.mailbox.status(for: "b")
        #expect(bStatus.pendingCount == 0)
        let cStatus = await fixture.mailbox.status(for: "c")
        #expect(cStatus.pendingCount == 0)
    }

    @Test("iris_poll ignores a clientId tool argument; it always polls the resolved token's own identity")
    func pollArgumentCannotOverrideResolvedIdentity() async throws {
        let fixture = Fixture.build()
        let tokenA = try fixture.registry.issueToken(forClientId: "a")
        _ = try fixture.registry.issueToken(forClientId: "b")
        _ = try await fixture.mailbox.deliverReply(to: "b", text: "for b only", fileRefs: [])

        let response = await fixture.server.handleAuthenticated(
            httpRequest(body: rpcBody(method: "tools/call", params: ["name": "iris_poll", "arguments": ["clientId": "b"]]), token: tokenA))
        #expect(!isErrorResponse(response))
        let result = (decodedBody(response)?["result"] as? [String: Any])
        let structured = result?["structuredContent"]
        // "a" has nothing pending; a poll that honored the "clientId": "b" argument would return
        // b's message instead of an empty list.
        if let array = structured as? [[String: Any]] {
            #expect(array.isEmpty)
        } else {
            Issue.record("expected structuredContent to be an array, got \(String(describing: structured))")
        }
    }

    // MARK: #1066 Task 8: iris_send with guest sessions

    @MainActor
    private func guestFixture(enabled: Bool = true, maxLive: Int = 4, dailyCap: Int = GuestSessionDriver.dailyTokenCap) throws -> (Fixture, GuestSessionRegistry, AppState) {
        let app = AppState(store: try ConversationStore.inMemory(), createIfEmpty: false, emitLaunchNotices: false)
        let sessions = GuestSessionRegistry(state: app, maxLive: maxLive) { s, c in
            IrisEngine.makeGuestEngine(state: s, clientId: c, client: CapturingLLMClient(reply: "unused"), protectionEnabled: false)
        }
        let fixture = Fixture.build(guestDriver: { tokens, mailbox in
            let gate = ProviderRequestGate(registry: tokens, capacity: GuestSessionDriver.turnsPerHour,
                                           refillInterval: GuestSessionDriver.turnRefillInterval)
            return GuestSessionDriver(state: app, registry: sessions, mailbox: mailbox, turnGate: gate, isEnabled: { enabled },
                                      dailyCap: dailyCap,
                                      runTurn: { conversationId, _, _, _ in
                                          await MainActor.run { app.appendMessage(role: .agent, content: "guest answer", to: conversationId) }
                                      })
        })
        return (fixture, sessions, app)
    }

    private func sendResult(_ fixture: Fixture, token: String, text: String) async throws -> [String: Any] {
        let response = await fixture.server.handleAuthenticated(
            httpRequest(body: rpcBody(method: "tools/call", params: ["name": "iris_send", "arguments": ["text": text]]), token: token))
        let body = try #require(decodedBody(response))
        return try #require(body["result"] as? [String: Any])
    }

    @Test("iris_send with guest sessions off stores the message and starts no session or turn, as in Phase 1")
    @MainActor
    func sendGuestOffIsPhase1() async throws {
        let (fixture, sessions, _) = try guestFixture(enabled: false)
        let token = try fixture.registry.issueToken(forClientId: "a")
        let result = try await sendResult(fixture, token: token, text: "hi")
        #expect(result["isError"] as? Bool != true)
        #expect(sessions.liveCount == 0)
        #expect(await fixture.mailbox.poll(for: "a", sinceSequence: nil).isEmpty)
    }

    @Test("iris_send with guest sessions on starts a turn, and the reply is what iris_poll then returns")
    @MainActor
    func sendGuestOnAnswersThroughPoll() async throws {
        let (fixture, sessions, _) = try guestFixture()
        let token = try fixture.registry.issueToken(forClientId: "a")
        let result = try await sendResult(fixture, token: token, text: "hi")
        #expect(result["isError"] as? Bool != true)
        #expect(sessions.liveCount == 1)
        let replies = await polledReplies(fixture, "a")
        #expect(replies.map(\.text) == ["guest answer"] && replies.first?.sequence == 2, "the client's own message was sequence 1")
    }

    @Test("iris_send to a full guest registry is a tool error and leaves no message queued")
    @MainActor
    func sendGuestBusyIsAToolError() async throws {
        let (fixture, sessions, _) = try guestFixture(maxLive: 1)
        _ = try sessions.session(for: "other")
        let token = try fixture.registry.issueToken(forClientId: "a")
        let result = try await sendResult(fixture, token: token, text: "hi")
        #expect(result["isError"] as? Bool == true)
        #expect(sessions.liveCount == 1)
        // The refused message was retracted, not left queued: the client's whole inbox allowance is
        // still free (a left-behind message would make the last of these `inboxFull`).
        for i in 0..<ProviderMailbox.maxPendingPerClient {
            _ = try await fixture.mailbox.send(from: "a", text: "m\(i)", fileRefs: [])
        }
    }

    @Test("iris_send over the daily token cap is a tool error that names the budget and leaves no message queued")
    @MainActor
    func sendGuestOverDailyBudgetIsAToolError() async throws {
        let (fixture, sessions, _) = try guestFixture(dailyCap: 0)
        let token = try fixture.registry.issueToken(forClientId: "a")
        let result = try await sendResult(fixture, token: token, text: "hi")
        #expect(result["isError"] as? Bool == true)
        let text = ((result["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        #expect(text.contains("daily token budget"))
        #expect(sessions.liveCount == 0)
        for i in 0..<ProviderMailbox.maxPendingPerClient {
            _ = try await fixture.mailbox.send(from: "a", text: "m\(i)", fileRefs: [])
        }
    }

    private func polledReplies(_ fixture: Fixture, _ client: String) async -> [ProviderMailbox.Message] {
        for _ in 0..<200 {
            let replies = await fixture.mailbox.poll(for: client, sinceSequence: nil)
            if !replies.isEmpty { return replies }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return []
    }

    @Test("ProviderMailbox.deliverReply is never called from production code outside ProviderMailbox.swift and GuestSessionDriver.swift")
    func deliverReplyHasNoProductionCallSite() throws {
        let sourcesRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        var offendingFiles: [String] = []
        for subdirectory in ["IrisKit", "iris"] {
            let root = sourcesRoot.appendingPathComponent(subdirectory)
            guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { continue }
            while let url = enumerator.nextObject() as? URL {
                guard url.pathExtension == "swift" else { continue }
                guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
                guard text.contains("deliverReply(") else { continue }
                // Phase 2 (#1066): the guest driver files a guest turn's reply; no MCP tool does.
                if !["ProviderMailbox.swift", "GuestSessionDriver.swift"].contains(url.lastPathComponent) {
                    offendingFiles.append(url.path)
                }
            }
        }
        #expect(offendingFiles.isEmpty, "deliverReply( referenced outside ProviderMailbox.swift and GuestSessionDriver.swift: \(offendingFiles)")
    }

    @Test("revoke tears down the token, the mailbox, and the store's grants for that client in one call")
    func revokeTearsDownEverything() async throws {
        let fixture = Fixture.build()
        let tokenX = try fixture.registry.issueToken(forClientId: "x")
        let tokenA = try fixture.registry.issueToken(forClientId: "a")
        let sha = try await fixture.artifactStore.put(bytes: Data("hi".utf8), from: "a")

        _ = await fixture.server.handleAuthenticated(
            httpRequest(body: rpcBody(method: "tools/call", params: ["name": "iris_send", "arguments": ["text": "hi", "fileRefs": [sha]]]), token: tokenA))
        try await fixture.artifactStore.authorize(sha256: sha, by: "a", adding: ["x"])
        #expect(try await fixture.artifactStore.get(sha256: sha, requestingClientId: "x") == Data("hi".utf8))

        try await fixture.server.revoke(clientId: "x")

        #expect(fixture.registry.clientId(forToken: tokenX) == nil)
        let xStatus = await fixture.mailbox.status(for: "x")
        #expect(xStatus.pendingCount == 0)
        await #expect(throws: ProviderArtifactStore.ArtifactError.unauthorized) {
            try await fixture.artifactStore.get(sha256: sha, requestingClientId: "x")
        }

        let newTokenX = try fixture.registry.issueToken(forClientId: "x")
        #expect(newTokenX != tokenX)
        let newXStatus = await fixture.mailbox.status(for: "x")
        #expect(newXStatus.pendingCount == 0)
        await #expect(throws: ProviderArtifactStore.ArtifactError.unauthorized) {
            try await fixture.artifactStore.get(sha256: sha, requestingClientId: "x")
        }
    }

    @Test("revoke still purges the mailbox and the store's grants even when the Keychain write throws")
    func revokePurgesEverythingDespiteKeychainThrow() async throws {
        let fixture = Fixture.build()
        _ = try fixture.registry.issueToken(forClientId: "a")
        for _ in 0..<ProviderMailbox.maxPendingPerClient {
            _ = try await fixture.mailbox.send(from: "a", text: "x", fileRefs: [])
        }
        let sha = try await fixture.artifactStore.put(bytes: Data("hi".utf8), from: "a")

        fixture.keychain.simulateReadFailure(errSecIO)
        await #expect(throws: (any Error).self) {
            try await fixture.server.revoke(clientId: "a")
        }
        fixture.keychain.simulateReadFailure(nil)

        // The purges ran anyway: once "a" is re-registered (revokeToken's cache clear already
        // deregistered it, independent of the Keychain throw), its sent-to-Iris cap is free
        // again, and its grant on sha is gone.
        _ = try fixture.registry.issueToken(forClientId: "a")
        let afterRevoke = try await fixture.mailbox.send(from: "a", text: "fits now", fileRefs: [])
        #expect(afterRevoke.from == .client("a"))
        await #expect(throws: ProviderArtifactStore.ArtifactError.unauthorized) {
            try await fixture.artifactStore.get(sha256: sha, requestingClientId: "a")
        }
    }

    @Test("revoke closes the client's guest session, even when the token revoke throws (#1066)")
    func revokeClosesGuestSessionDespiteThrow() async throws {
        final class Closed: @unchecked Sendable {
            private let lock = NSLock(); private var ids: [String] = []
            func add(_ id: String) { lock.withLock { ids.append(id) } }
            var value: [String] { lock.withLock { ids } }
        }
        let closed = Closed()
        let fixture = Fixture.build(closeGuestSession: { closed.add($0) })
        _ = try fixture.registry.issueToken(forClientId: "a")
        try await fixture.server.revoke(clientId: "a")
        #expect(closed.value == ["a"])

        _ = try fixture.registry.issueToken(forClientId: "b")
        fixture.keychain.simulateReadFailure(errSecIO)
        await #expect(throws: (any Error).self) { try await fixture.server.revoke(clientId: "b") }
        fixture.keychain.simulateReadFailure(nil)
        #expect(closed.value == ["a", "b"], "the guest session closes whether or not the token revoke threw")
    }

    @Test("revoke frees both gates' budget for the revoked client id")
    func revokeFreesGateBudget() async throws {
        let fixture = Fixture.build(doorGateCapacity: 1, mailboxGateCapacity: 1)
        let token = try fixture.registry.issueToken(forClientId: "a")

        let first = await fixture.server.handleAuthenticated(
            httpRequest(body: rpcBody(method: "tools/call", params: ["name": "iris_window_owner"]), token: token))
        #expect(!isErrorResponse(first))
        let secondBeforeRevoke = await fixture.server.handleAuthenticated(
            httpRequest(body: rpcBody(method: "tools/call", params: ["name": "iris_window_owner"]), token: token))
        #expect(isErrorResponse(secondBeforeRevoke), "the door gate's single unit should already be spent")

        try await fixture.server.revoke(clientId: "a")
        let newToken = try fixture.registry.issueToken(forClientId: "a")

        let afterRevoke = await fixture.server.handleAuthenticated(
            httpRequest(body: rpcBody(method: "tools/call", params: ["name": "iris_window_owner"]), token: newToken))
        #expect(!isErrorResponse(afterRevoke), "a re-issued \"a\" must not inherit its predecessor's spent budget")
    }
}
