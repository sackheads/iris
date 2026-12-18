import CryptoKit
import Darwin
import Foundation
import Testing
@testable import IrisKit

/// A bearer token read from a file for #1799's live suite. Every way a value is shown (`print`, string interpolation,
/// `dump`, an `#expect` failure's expansion) prints a placeholder: the secret goes only to `A2ATransport`.
struct A2ALiveToken: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomTestStringConvertible,
                     CustomReflectable {
    static let shown = "<token>"
    let secret: String
    var description: String { Self.shown }
    var debugDescription: String { Self.shown }
    var testDescription: String { Self.shown }
    var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// #1799: the live suite's settings, from the environment only, never from Iris's settings (a dev build's gateway URL
/// setting was once found pointing at the wrong gateway). Nothing here prints a token: a refusal names the variable and
/// the path, never the file's contents.
struct A2ALiveConfig: Sendable {
    let url: URL
    /// The gateway's Iris routes (`/v1/agents/iris/...`) are `iris`'s alone, so the answering side is always `iris`.
    let inboxPrincipal = "iris"
    let peerPrincipal: String
    let noSubmitPrincipal: String
    /// `iris`'s inbox token; the side that answers.
    let inbox: A2ALiveToken
    /// The asker's: submit scope for the inbox principal.
    let peer: A2ALiveToken
    /// Read scope only for the inbox principal, so an ask is refused 403.
    let noSubmit: A2ALiveToken
    /// Past its expiry, so the gateway answers 401.
    let expired: A2ALiveToken
    /// The gateway's signing key, or why there isn't a usable one. Only the offline scenario needs it, and it fails
    /// without one: a missing key would let the unsigned path pass in its place.
    let gatewayKey: Result<MLDSA65.PublicKey, Refusal>

    static let enableVariable = "IRIS_A2A_LIVE"
    static let urlVariable = "IRIS_A2A_LIVE_URL"
    static let gatewayKeyVariable = "IRIS_A2A_LIVE_GATEWAY_KEY"
    static let gatewayKeyFileVariable = "IRIS_A2A_LIVE_GATEWAY_KEY_FILE"
    static func tokenVariable(_ role: String) -> String { "IRIS_A2A_LIVE_\(role)_TOKEN_FILE" }
    static func principalVariable(_ role: String) -> String { "IRIS_A2A_LIVE_\(role)_PRINCIPAL" }

    /// Whether this run asked for the live suite. Off unless exactly `1`, so CI and a plain `swift test` skip it.
    static func isEnabled(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        environment[enableVariable] == "1"
    }

    enum Refusal: Error, Equatable, CustomStringConvertible, CustomTestStringConvertible {
        case missing(variable: String)
        case badURL(variable: String)
        case unreadable(path: String, errno: Int32)
        case unreadableKeyFile(path: String)
        case notAFile(path: String)
        case mode(path: String, mode: mode_t)
        case owner(path: String)
        case empty(path: String)
        case bothGatewayKeys
        case badGatewayKey(source: String)

        var description: String {
            switch self {
            case .missing(let variable): "\(variable) isn't set"
            case .badURL(let variable): "\(variable) isn't an https:// or http:// URL"
            case .unreadable(let path, let code): "\(path) can't be opened (\(String(cString: strerror(code))))"
            case .unreadableKeyFile(let path): "\(path) can't be read"
            case .notAFile(let path): "\(path) isn't a regular file"
            case .mode(let path, let mode): "\(path) is mode \(String(mode, radix: 8)), and must be 0600"
            case .owner(let path): "\(path) isn't owned by the user running the suite"
            case .empty(let path): "\(path) is empty"
            case .bothGatewayKeys: "both \(gatewayKeyVariable) and \(gatewayKeyFileVariable) are set; set one"
            case .badGatewayKey(let source): "the gateway key from \(source) isn't an ML-DSA-65 public key (mldsa65:…)"
            }
        }
        var testDescription: String { description }
    }

    /// Reads every setting, or the first refusal. `uid` is who must own the token files: the test passes another to
    /// stage a file someone else owns, which it can't `chown`.
    static func load(_ environment: [String: String] = ProcessInfo.processInfo.environment,
                     uid: uid_t = getuid()) -> Result<A2ALiveConfig, Refusal> {
        Result { () throws(Refusal) -> A2ALiveConfig in
            guard let text = environment[urlVariable], !text.isEmpty else { throw Refusal.missing(variable: urlVariable) }
            guard let url = URL(string: text), ["https", "http"].contains(url.scheme ?? ""), url.host != nil else {
                throw Refusal.badURL(variable: urlVariable)
            }
            func token(_ role: String) throws(Refusal) -> A2ALiveToken {
                let variable = tokenVariable(role)
                guard let path = environment[variable], !path.isEmpty else { throw Refusal.missing(variable: variable) }
                return A2ALiveToken(secret: try readSecret(path: path, uid: uid))
            }
            func principal(_ role: String, _ fallback: String) -> String {
                environment[principalVariable(role)].flatMap { $0.isEmpty ? nil : $0 } ?? fallback
            }
            return A2ALiveConfig(url: url, peerPrincipal: principal("PEER", "iris-livetest"),
                                 noSubmitPrincipal: principal("NOSUBMIT", "iris-nosubmit"),
                                 inbox: try token("INBOX"), peer: try token("PEER"), noSubmit: try token("NOSUBMIT"),
                                 expired: try token("EXPIRED"), gatewayKey: gatewayKey(environment))
        }
    }

    /// A token file's contents, trimmed, once it's a regular file of mode 0600 owned by `uid`. The checks run on the
    /// opened descriptor, so a file swapped after the check isn't the one read, and a symlink is refused. Non-blocking,
    /// so a FIFO with no writer is refused as not a file rather than hanging the run before any bound applies.
    static func readSecret(path: String, uid: uid_t) throws(Refusal) -> String {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw Refusal.unreadable(path: path, errno: errno) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw Refusal.unreadable(path: path, errno: errno) }
        guard info.st_mode & S_IFMT == S_IFREG else { throw Refusal.notAFile(path: path) }
        guard info.st_mode & 0o7777 == 0o600 else { throw Refusal.mode(path: path, mode: info.st_mode & 0o7777) }
        guard info.st_uid == uid else { throw Refusal.owner(path: path) }
        let data = FileHandle(fileDescriptor: fd, closeOnDealloc: false).readDataToEndOfFile()
        let secret = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !secret.isEmpty else { throw Refusal.empty(path: path) }
        return secret
    }

    /// The pinned gateway key, from the variable or the file it names, never both. A public key, so the file has no
    /// mode check.
    static func gatewayKey(_ environment: [String: String]) -> Result<MLDSA65.PublicKey, Refusal> {
        let inline = environment[gatewayKeyVariable].flatMap { $0.isEmpty ? nil : $0 }
        let file = environment[gatewayKeyFileVariable].flatMap { $0.isEmpty ? nil : $0 }
        switch (inline, file) {
        case (.some, .some): return .failure(.bothGatewayKeys)
        case (nil, nil): return .failure(.missing(variable: gatewayKeyVariable))
        case (let wire?, nil):
            return PeerKeyRegistry.parsePublicKey(wire.trimmingCharacters(in: .whitespacesAndNewlines))
                .map { .success($0) } ?? .failure(.badGatewayKey(source: gatewayKeyVariable))
        case (nil, let path?):
            guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return .failure(.unreadableKeyFile(path: path)) }
            return PeerKeyRegistry.parsePublicKey(text.trimmingCharacters(in: .whitespacesAndNewlines))
                .map { .success($0) } ?? .failure(.badGatewayKey(source: path))
        }
    }
}

/// #1799: whether the Mac slept during a live scenario. The gateway's heartbeat window runs on its wall clock, so a
/// sleep longer than it signs `iris` off, and the scenario's next ask ends `IrisOffline`: a failure that looks real
/// and isn't. The continuous clock counts sleep and the uptime clock doesn't, so their difference is time asleep.
struct A2ALiveSleepWatch: Sendable {
    /// Below this, the difference is the two clocks' own jitter.
    static let threshold: Double = 2
    let continuous: @Sendable () -> Double
    let uptime: @Sendable () -> Double
    private let start: (continuous: Double, uptime: Double)

    init(continuous: @escaping @Sendable () -> Double = { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9 },
         uptime: @escaping @Sendable () -> Double = { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9 }) {
        self.continuous = continuous
        self.uptime = uptime
        start = (continuous(), uptime())
    }

    var secondsAsleep: Double { (continuous() - start.continuous) - (uptime() - start.uptime) }

    /// Why the scenario can't be trusted, or nil when the Mac stayed awake.
    var note: String? {
        let asleep = secondsAsleep
        guard asleep > Self.threshold else { return nil }
        return "the Mac slept during this scenario (\(Int(asleep.rounded())) s asleep); the gateway signs iris off on sleep; rerun with the lid open"
    }

    /// Records the note as an issue: a scenario that spanned a sleep proves nothing either way, so it fails and says
    /// why, whatever else it recorded.
    func recordIfSlept(sourceLocation: SourceLocation = #_sourceLocation,
                       record: (String, SourceLocation) -> Void = { Issue.record(Comment(rawValue: $0), sourceLocation: $1) }) {
        if let note { record(note, sourceLocation) }
    }
}
