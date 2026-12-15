import CryptoKit
import Foundation
import Testing
@testable import IrisKit

/// What `A2AFullPathTests` needs from a gateway: where it listens, and a restart that keeps its tasks.
protocol A2AGatewayFixture: AnyObject, Sendable {
    var port: UInt16 { get }
    /// Every connection ends with a FIN and nothing listens until `restart`.
    func stopListening()
    func restart() throws
    func close()
}

extension FakeA2AGateway: A2AGatewayFixture {}

/// #1729 S2's opt-in mode: romar's real gateway and NATS, built by `scripts/a2a-gateway-build.sh`, on loopback ports of
/// their own with a fresh JetStream directory and throwaway tokens. It keeps the fake honest: the same scenarios run
/// against both, and a difference is a bug in the fake.
final class RealA2AGateway: A2AGatewayFixture, @unchecked Sendable {
    static let gatewayBin = ProcessInfo.processInfo.environment["IRIS_A2A_GATEWAY_BIN"]
    static let natsBin = ProcessInfo.processInfo.environment["IRIS_A2A_NATS_BIN"]
    static var isEnabled: Bool { gatewayBin != nil && natsBin != nil }

    let port: UInt16
    private let natsPort: UInt16
    private let dir: URL
    private let tokensFile: URL
    /// #597's gateway signs its `.supervisor` failures and won't start without a seed (romar#598 in prod); a fresh one per
    /// run here, never `-allow-unsigned-supervisor`, so a test can pin `supervisorPublicKeyWire` as a test home would.
    private let seedFile: URL
    let supervisorSeed = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    /// The gateway's `.supervisor` key, as a peer registry stores it: `mldsa65:` + standard base64.
    var supervisorPublicKeyWire: String? { IrisSigningKey(base64Seed: supervisorSeed.base64EncodedString())?.publicKeyWireString }
    private let lock = NSLock()
    private var nats: Process?
    private var gateway: Process?

    /// `tokens` maps each bearer secret to its principal; each gets a token entry valid for a day.
    init(tokens: [String: String]) throws {
        guard let gatewayBin = Self.gatewayBin, let natsBin = Self.natsBin else { throw CocoaError(.fileNoSuchFile) }
        dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("iris-a2a-real-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("js"), withIntermediateDirectories: true)
        tokensFile = dir.appendingPathComponent("tokens.json")
        let now = Date(), iso = ISO8601DateFormatter()
        let entries: [[String: Any]] = tokens.map { secret, principal in
            ["tokenId": "t-\(principal)", "secretSha256": Self.sha256Hex(secret), "principal": principal, "agentType": "iris",
             "authorityTier": "standard", "notBefore": iso.string(from: now.addingTimeInterval(-3600)),
             "expiresAt": iso.string(from: now.addingTimeInterval(86_400)), "revoked": false, "allowRegisterSelf": principal == "iris" ? "iris" : "",
             "permissions": principal == "iris" ? [String: [String]]() : ["iris": ["submit", "read", "cancel"]], "limits": ["rateLimitRpm": 6000, "maxConcurrentTasks": 8, "maxOpenSSE": 4]]
        }
        try JSONSerialization.data(withJSONObject: ["tokens": entries]).write(to: tokensFile)
        seedFile = dir.appendingPathComponent("signing-seed")
        try Data(supervisorSeed.base64EncodedString().utf8).write(to: seedFile)
        natsPort = try Self.freePort()
        port = try Self.freePort()
        let n = Process()
        n.executableURL = URL(fileURLWithPath: natsBin)
        n.arguments = ["-js", "-sd", dir.appendingPathComponent("js").path, "-a", "127.0.0.1", "-p", "\(natsPort)"]
        n.standardOutput = FileHandle.nullDevice
        n.standardError = FileHandle.nullDevice
        try n.run()
        nats = n
        // As prod runs it: `-provision` once, until the JetStream plane exists, then the gateway without it, so its relay
        // consumer binds to streams that are already there (a first bind before them failed and wasn't retried).
        try startGateway(provision: true)
        try waitForLog("provision A2A plane complete", within: 20)
        stopListening()
        try startGateway(provision: false)
        let dir = URL(fileURLWithPath: gatewayBin).deletingLastPathComponent()
        let sha = (try? String(contentsOf: dir.appendingPathComponent("romar.sha"), encoding: .utf8)) ?? "unknown"
        let natsVersion = (try? String(contentsOf: dir.appendingPathComponent("nats.version"), encoding: .utf8)) ?? "unknown"
        print("A2AFullPathTests: real gateway, romar \(sha.trimmingCharacters(in: .whitespacesAndNewlines)), nats-server \(natsVersion.trimmingCharacters(in: .whitespacesAndNewlines))")
    }

    private func startGateway(provision: Bool = false) throws {
        let g = Process()
        g.executableURL = URL(fileURLWithPath: Self.gatewayBin!)
        g.arguments = ["-listen", "127.0.0.1:\(port)", "-nats-url", "nats://127.0.0.1:\(natsPort)", "-tokens-file", tokensFile.path,
                       "-signing-seed-file", seedFile.path]
            + (provision ? ["-provision"] : [])
        g.standardOutput = FileHandle.nullDevice
        let log = dir.appendingPathComponent("gateway.log").path
        if !FileManager.default.fileExists(atPath: log) { FileManager.default.createFile(atPath: log, contents: nil) }
        g.standardError = FileHandle(forWritingAtPath: log) ?? .nullDevice
        try g.run()
        lock.withLock { gateway = g }
        // Up when /healthz answers; the JetStream plane is provisioned behind it, retried by the gateway itself.
        let deadline = TestClock.deadline(20)
        while TestClock.now() < deadline {
            if let fd = LoopbackSocket.connect(port: port) { Darwin.close(fd); Thread.sleep(forTimeInterval: 0.5); return }
            Thread.sleep(forTimeInterval: 0.05)
        }
        throw CocoaError(.fileReadUnknown)
    }

    private func waitForLog(_ line: String, within seconds: Double) throws {
        let deadline = TestClock.deadline(seconds)
        let log = dir.appendingPathComponent("gateway.log")
        while TestClock.now() < deadline {
            if let text = try? String(contentsOf: log, encoding: .utf8), text.contains(line) { return }
            Thread.sleep(forTimeInterval: 0.05)
        }
        throw CocoaError(.fileReadUnknown)
    }

    func stopListening() {
        let g = lock.withLock { () -> Process? in let g = gateway; gateway = nil; return g }
        g?.terminate()
        g?.waitUntilExit()
    }

    /// Same port, same NATS: JetStream keeps the tasks, as a pod restart does.
    func restart() throws { try startGateway() }

    func close() {
        if ProcessInfo.processInfo.environment["IRIS_A2A_GATEWAY_LOG"] != nil,
           let log = try? String(contentsOf: dir.appendingPathComponent("gateway.log"), encoding: .utf8) {
            print("A2AFullPathTests: gateway log tail:\n" + log.split(separator: "\n").suffix(15).joined(separator: "\n"))
        }
        stopListening()
        nats?.terminate()
        nats?.waitUntilExit()
        try? FileManager.default.removeItem(at: dir)
    }

    private static func freePort() throws -> UInt16 {
        let (fd, port) = try LoopbackSocket.listen()
        Darwin.close(fd)
        return port
    }

    private static func sha256Hex(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
