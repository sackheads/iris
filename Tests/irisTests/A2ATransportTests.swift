import Foundation
import Testing
@testable import IrisKit

/// #931 A1: JSON-RPC to the gateway over a local fake (`MockURLProtocol`, never the live gateway),
/// and the settings it reads.
@Suite("A2A transport and gateway config (#931 A1)")
struct A2ATransportTests {
    private static let base = URL(string: "https://gateway.test/base")!

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var requests: [URLRequest] = []
        func add(_ request: URLRequest) { lock.withLock { requests.append(request) } }
        var all: [URLRequest] { lock.withLock { requests } }
    }

    private static func reply(_ request: URLRequest, status: Int = 200, _ body: (String) -> String) -> (HTTPURLResponse, Data) {
        let sent = request.bodyData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let id = sent?["id"] as? String ?? ""
        return (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, Data(body(id).utf8))
    }

    private struct SendParams: Encodable, Sendable { let id: String }

    @Test("a call POSTs JSON-RPC 2.0 to <base>/a2a/<addressee> with the bearer token and decodes its result")
    func callShapeAndResult() async throws {
        let box = Box()
        let (session, remove) = MockURLProtocol.scopedSession { request in
            box.add(request)
            return Self.reply(request) { id in
                #"{"jsonrpc":"2.0","id":"\#(id)","result":{"kind":"task","id":"iris--9f8e","contextId":"ctx-1","status":{"state":"submitted","timestamp":"2026-11-29T12:00:00Z"}}}"#
            }
        }
        defer { remove() }
        let transport = A2ATransport(baseURL: Self.base, bearerToken: "tok-123", session: session)
        let task: A2ATask = try await transport.rpc(addressee: "clomp", method: "tasks/get", params: SendParams(id: "iris--9f8e"))
        #expect(task == A2ATask(kind: "task", id: "iris--9f8e", contextId: "ctx-1",
                                status: A2AStatus(state: "submitted", timestamp: "2026-11-29T12:00:00Z")))

        let request = try #require(box.all.first)
        #expect(request.url?.absoluteString == "https://gateway.test/base/a2a/clomp")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer tok-123")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        let body = try #require(request.bodyData.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        #expect(body["jsonrpc"] as? String == "2.0" && body["method"] as? String == "tasks/get")
        #expect((body["params"] as? [String: Any])?["id"] as? String == "iris--9f8e")
        #expect((body["id"] as? String)?.hasPrefix("iris-") == true)
    }

    @Test("a JSON-RPC error, an HTTP error, a wrong id and a body with no result each fail as what they are")
    func failures() async throws {
        let cases: [(Int, (String) -> String, A2AError)] = [
            (200, { #"{"jsonrpc":"2.0","id":"\#($0)","error":{"code":-32602,"message":"inline file over 128 KiB"}}"# },
             .rpc(code: -32602, message: "inline file over 128 KiB")),
            (403, { _ in #"{"error":"forbidden: missing submit scope for rain"}"# },
             .http(status: 403, message: "forbidden: missing submit scope for rain")),
            (429, { _ in "slow down" }, .http(status: 429, message: "")),
            (200, { _ in #"{"jsonrpc":"2.0","id":"someone-else","result":{"kind":"task","id":"iris--1","status":{"state":"working"}}}"# }, .malformedResponse("the reply's id isn't this call's")),
            (200, { #"{"jsonrpc":"2.0","id":"\#($0)"}"# }, .malformedResponse("no result")),
            (200, { _ in "<html>" }, .malformedResponse("not a JSON-RPC response for tasks/get")),
        ]
        for (status, body, expected) in cases {
            let (session, remove) = MockURLProtocol.scopedSession { Self.reply($0, status: status, body) }
            defer { remove() }
            let transport = A2ATransport(baseURL: Self.base, bearerToken: "tok-123", session: session)
            await #expect(throws: expected) {
                let _: A2ATask = try await transport.rpc(addressee: "clomp", method: "tasks/get", params: SendParams(id: "x"))
            }
        }
    }

    @Test("gateway text in an error is cut to 200 characters with control characters removed, and no error names the token")
    func errorTextIsSafe() async throws {
        let long = String(repeating: "a", count: 300)
        let (session, remove) = MockURLProtocol.scopedSession { request in
            Self.reply(request) { #"{"jsonrpc":"2.0","id":"\#($0)","error":{"code":-32003,"message":"not\u001b[31m owned \#(long)"}}"# }
        }
        defer { remove() }
        let transport = A2ATransport(baseURL: Self.base, bearerToken: "secret-token-value", session: session)
        do {
            let _: A2ATask = try await transport.rpc(addressee: "clomp", method: "tasks/get", params: SendParams(id: "x"))
            Issue.record("expected an rpc error")
        } catch let error as A2AError {
            guard case .rpc(-32003, let message) = error else { Issue.record("\(error)"); return }
            #expect(message.count == 200 && message.hasPrefix("not[31m owned "))
            #expect(!(error.errorDescription ?? "").contains("secret-token-value"))
        }
    }

    @Test("an addressee outside the gateway's DNS-1123 grammar is refused before any request is made")
    func addresseeGrammar() async throws {
        let box = Box()
        let (session, remove) = MockURLProtocol.scopedSession { box.add($0); return Self.reply($0) { _ in "{}" } }
        defer { remove() }
        let transport = A2ATransport(baseURL: Self.base, bearerToken: "t", session: session)
        for name in ["../v1/objects", "Clomp", "clomp/x", "", "-clomp", "clomp-", "a b", String(repeating: "a", count: 64)] {
            await #expect(throws: A2AError.invalidAddressee(name)) {
                let _: A2ATask = try await transport.rpc(addressee: name, method: "tasks/get", params: SendParams(id: "x"))
            }
        }
        #expect(box.all.isEmpty)
        #expect(A2ATransport.isValidAddressee("clomp") && A2ATransport.isValidAddressee("a2a-peer-9")
                && A2ATransport.isValidAddressee(String(repeating: "a", count: 63)))
    }

    /// Answers an https call with a same-host 307 to http, as a hostile or misconfigured hop would, and
    /// records every request it's asked to load, so a followed redirect shows up as an http request.
    final class RedirectingProtocol: URLProtocol, @unchecked Sendable {
        private static let lock = NSLock()
        nonisolated(unsafe) private static var loaded: [URLRequest] = []
        static var requests: [URLRequest] { lock.withLock { loaded } }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}

        override func startLoading() {
            Self.lock.withLock { Self.loaded.append(request) }
            let url = request.url!
            if url.scheme == "https" {
                var components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
                components.scheme = "http"
                let target = components.url!
                let response = HTTPURLResponse(url: url, statusCode: 307, httpVersion: "HTTP/1.1",
                                               headerFields: ["Location": target.absoluteString])!
                var next = request
                next.url = target
                client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocolDidFinishLoading(self)
            } else {
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data(#"{"jsonrpc":"2.0","id":"x","result":{}}"#.utf8))
                client?.urlProtocolDidFinishLoading(self)
            }
        }
    }

    @Test("a redirect is never followed, so a same-host https-to-http hop can't carry the token in clear (dev-2)")
    func redirectsAreRefused() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RedirectingProtocol.self]
        let host = "redirect-\(UUID().uuidString.lowercased()).test"
        let transport = A2ATransport(baseURL: URL(string: "https://\(host)/base")!, bearerToken: "secret-token-value",
                                     session: URLSession(configuration: config))
        await #expect(throws: A2AError.redirected(status: 307, location: "http://\(host)/base/a2a/clomp")) {
            let _: A2ATask = try await transport.rpc(addressee: "clomp", method: "tasks/get", params: SendParams(id: "x"))
        }
        let mine = RedirectingProtocol.requests.filter { $0.url?.host == host }
        #expect(mine.map { $0.url?.scheme } == ["https"], "only the https call was made: \(mine.compactMap(\.url))")
    }

    @Test("a reply over 1 MiB is refused as it's read")
    func replyCap() async throws {
        let big = String(repeating: "a", count: A2ATransport.maxResponseBytes + 10)
        let (session, remove) = MockURLProtocol.scopedSession { Self.reply($0) { _ in big } }
        defer { remove() }
        let transport = A2ATransport(baseURL: Self.base, bearerToken: "t", session: session)
        await #expect(throws: A2AError.responseTooLarge) {
            let _: A2ATask = try await transport.rpc(addressee: "clomp", method: "tasks/get", params: SendParams(id: "x"))
        }
    }

    private static func isolated() -> (ConfigManager, KeychainManager, () -> Void) {
        let name = "iris-a2a-gateway-\(UUID().uuidString)"
        let store = UserDefaults(suiteName: name)!
        let keychain = KeychainManager(serviceSuffix: ".a2a-test-\(UUID().uuidString)")
        let config = ConfigManager(store: store)
        return (config, keychain, {
            store.removePersistentDomain(forName: name)
            IrisDefaults.removeSuiteFile(named: name, in: IrisDefaults.preferencesDirectory)
            keychain.deleteSecrets(service: KeychainManager.a2aGatewayService)
        })
    }

    @Test("the gateway URL is https with a host and nothing else; the token is read from its own Keychain item")
    func config() throws {
        let (config, keychain, done) = Self.isolated(); defer { done() }
        #expect(throws: A2AError.notConfigured("gateway URL")) { try A2AConfig.transport(config: config, keychain: keychain) }
        #expect(A2AConfig.status(config: config, keychain: keychain) == "No gateway URL.")

        for bad in ["http://gateway.test", "gateway.test", "https://", "https://u:p@gateway.test", "https://gateway.test/?x=1",
                    "https://gateway.test/#frag", "ftp://gateway.test"] {
            config.a2aGatewayBaseURL = bad
            #expect(A2AConfig.baseURL(config: config) == nil, "\(bad)")
        }
        config.a2aGatewayBaseURL = "  https://gateway.test:8443/base  "
        #expect(A2AConfig.baseURL(config: config)?.absoluteString == "https://gateway.test:8443/base")
        #expect(throws: A2AError.notConfigured("gateway token")) { try A2AConfig.transport(config: config, keychain: keychain) }
        #expect(A2AConfig.status(config: config, keychain: keychain) == "No gateway token.")

        try keychain.updateSecretsOrThrow(service: KeychainManager.a2aGatewayService) { $0["token"] = "tok-1" }
        let transport = try A2AConfig.transport(config: config, keychain: keychain)
        #expect(transport.baseURL.absoluteString == "https://gateway.test:8443/base")
        #expect(A2AConfig.status(config: config, keychain: keychain) == "Gateway URL and token set.")
        #expect(keychain.secrets(service: KeychainManager.legacyService)["token"] == nil, "not in the main secrets item")
    }

    @Test("a pasted token is trimmed, and one with interior whitespace or a control character is refused")
    func tokenShape() {
        #expect(A2AConfig.normalizedToken("  abc123\n") == "abc123")
        for bad in ["", "   ", "abc 123", "abc\n123", "abc\u{7}"] { #expect(A2AConfig.normalizedToken(bad) == nil, "\(bad)") }
    }

    @Test("the gateway URL is a guarded setting, so a value written to defaults outside the app doesn't take effect")
    func urlIsGuarded() {
        #expect(GuardedKey.a2aGatewayBaseURL.rawValue == "A2A_GATEWAY_BASE_URL")
        guard case .url = GuardedKey.a2aGatewayBaseURL.kind else { Issue.record("not a .url guarded key"); return }
        #expect(GuardedKey.a2aGatewayBaseURL.protective == "", "unset is not configured")
        #expect(!GuardedKey.a2aGatewayBaseURL.carriesOver("https://elsewhere.test"), "an old defaults value never carries over")
    }

    @Test("the dev-home seeder never copies the gateway token")
    func notSeeded() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("a2a-gateway-seed-\(UUID().uuidString)")
        let src = IrisPaths(root: base.appendingPathComponent("release"))
        let dst = IrisPaths(root: base.appendingPathComponent("dev"))
        defer { try? FileManager.default.removeItem(at: base) }
        try src.ensureDirectories()
        _ = try ConversationStore.onDisk(at: src.conversationsDB)
        try FileManager.default.createDirectory(at: src.modelsDir, withIntermediateDirectories: true)
        let srcKC = KeychainManager(serviceSuffix: "")
        let dstKC = KeychainManager(serviceSuffix: ".dev")
        srcKC.replaceSecrets(["token": "release-gateway-token"], service: KeychainManager.a2aGatewayService)
        defer { srcKC.deleteSecrets(service: KeychainManager.a2aGatewayService) }

        let report = try DevHomeSeeder.seed(from: src, to: dst, identity: .dev, sourceKeychain: srcKC, destKeychain: dstKC)
        #expect(dstKC.secrets(service: KeychainManager.a2aGatewayService).isEmpty)
        #expect(!report.keychainServices.contains(dstKC.resolvedService(KeychainManager.a2aGatewayService)))
    }
}
