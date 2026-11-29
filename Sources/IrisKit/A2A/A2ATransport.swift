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
        let id = "iris-\(UUID().uuidString.lowercased())"
        var request = URLRequest(url: try endpoint(for: addressee))
        request.httpMethod = "POST"
        request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONEncoder().encode(RPCRequest(id: id, method: method, params: params))

        let (bytes, response) = try await session.bytes(for: request, delegate: NoRedirects.shared)
        guard let http = response as? HTTPURLResponse else { throw A2AError.malformedResponse("not HTTP") }
        guard http.expectedContentLength <= Int64(Self.maxResponseBytes) else { throw A2AError.responseTooLarge }
        var data = Data()
        for try await byte in bytes {
            guard data.count < Self.maxResponseBytes else { throw A2AError.responseTooLarge }
            data.append(byte)
        }
        if (300..<400).contains(http.statusCode) {
            throw A2AError.redirected(status: http.statusCode, location: A2AError.shown(http.value(forHTTPHeaderField: "Location") ?? ""))
        }
        guard http.statusCode == 200 else {
            let message = (try? JSONDecoder().decode(HTTPErrorBody.self, from: data))?.error ?? ""
            throw A2AError.http(status: http.statusCode, message: A2AError.shown(message))
        }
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

    /// Every redirect is refused, so the 3xx itself is the answer. A gateway call has no reason to
    /// be redirected, CFNetwork strips `Authorization` only when the origin changes (a same-origin
    /// scheme downgrade isn't covered), and a followed POST re-sends its body to the new location.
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
