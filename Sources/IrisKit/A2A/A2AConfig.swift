import Foundation

/// Where the A2A client connects and what it presents there (#931 A1): the guarded gateway URL
/// and the gateway's bearer token, in its own Keychain item. Nothing about any particular gateway
/// is written into this code: both are the person's settings.
enum A2AConfig {
    /// The gateway's base URL, or nil when it isn't usable. https only, since every call carries
    /// the bearer token, and nothing beyond scheme, host, port and path: a user, password, query or
    /// fragment in it is a mistake at best.
    static func baseURL(config: ConfigManager) -> URL? {
        let raw = config.a2aGatewayBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: raw), parts.scheme?.lowercased() == "https",
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              let url = parts.url
        else { return nil }
        return url
    }

    /// The stored bearer token, or nil if none is.
    static func bearerToken(keychain: KeychainManager) -> String? {
        let token = keychain.secrets(service: KeychainManager.a2aGatewayService)["token"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return token.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// A pasted token as it would be stored, or nil when it can't be one: empty, or with interior
    /// whitespace or a control character (two pasted lines would otherwise become one token).
    static func normalizedToken(_ raw: String) -> String? {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let bad = token.unicodeScalars.contains {
            CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0)
        }
        return token.isEmpty || bad ? nil : token
    }

    /// Settings' one-line state for the gateway: what's still missing, or that both are set.
    static func status(config: ConfigManager, keychain: KeychainManager) -> String {
        let raw = config.a2aGatewayBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty { return "No gateway URL." }
        if baseURL(config: config) == nil { return "The gateway URL must be https://host[:port][/path], with no user, query or fragment." }
        return bearerToken(keychain: keychain) == nil ? "No gateway token." : "Gateway URL and token set."
    }

    /// A transport for the configured gateway, or `A2AError.notConfigured` naming what's missing.
    static func transport(config: ConfigManager, keychain: KeychainManager,
                          session: URLSession = .shared) throws -> A2ATransport {
        guard let baseURL = baseURL(config: config) else { throw A2AError.notConfigured("gateway URL") }
        guard let token = bearerToken(keychain: keychain) else { throw A2AError.notConfigured("gateway token") }
        return A2ATransport(baseURL: baseURL, bearerToken: token, session: session)
    }
}
