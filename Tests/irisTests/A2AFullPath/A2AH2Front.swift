import Foundation
import Security

/// #1729 S2's opt-in TLS + HTTP/2 front (`IRIS_A2A_H2_PROXY_BIN`, built by `scripts/a2a-gateway-build.sh`): the live
/// gateway is reached over TLS that negotiates h2, so the inbox stream and the heartbeats share one connection. It fronts
/// either gateway, and its control port can stall the inbox streams open at that moment while the rest of the
/// connection flows (a dead stream on a live connection).
final class A2AH2Front: @unchecked Sendable {
    static let bin = ProcessInfo.processInfo.environment["IRIS_A2A_H2_PROXY_BIN"]
    static var isEnabled: Bool { bin != nil }

    let tlsPort: UInt16
    let controlPort: UInt16
    let certificate: SecCertificate
    private let process: Process
    private let dir: URL

    init(upstreamPort: UInt16) throws {
        guard let bin = Self.bin else { throw CocoaError(.fileNoSuchFile) }
        dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("iris-a2a-h2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let cert = dir.appendingPathComponent("cert.pem"), ready = dir.appendingPathComponent("ready")
        process = Process()
        process.executableURL = URL(fileURLWithPath: bin)
        process.arguments = ["-upstream", "http://127.0.0.1:\(upstreamPort)", "-listen", "127.0.0.1:0", "-control", "127.0.0.1:0",
                             "-cert-out", cert.path, "-ready-out", ready.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        let deadline = TestClock.deadline(10)
        var line = ""
        while TestClock.now() < deadline {
            if let text = try? String(contentsOf: ready, encoding: .utf8), text.hasSuffix("\n") { line = text; break }
            Thread.sleep(forTimeInterval: 0.02)
        }
        let ports = line.split(separator: " ").compactMap { UInt16($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        guard ports.count == 2, let pem = try? String(contentsOf: cert, encoding: .utf8),
              let der = Data(base64Encoded: pem.components(separatedBy: "\n").filter { !$0.hasPrefix("-----") }.joined()),
              let certificate = SecCertificateCreateWithData(nil, der as CFData) else {
            process.terminate()
            throw CocoaError(.fileReadCorruptFile)
        }
        (tlsPort, controlPort, self.certificate) = (ports[0], ports[1], certificate)
    }

    /// Stalls every inbox stream open now; later ones flow.
    func stallInbox() { control("stall-inbox") }
    func releaseInbox() { control("release-inbox") }

    private func control(_ path: String) {
        guard let fd = LoopbackSocket.connect(port: controlPort) else { return }
        LoopbackSocket.writeAll(fd, Array("POST /\(path) HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
        var buf = [UInt8](repeating: 0, count: 512)
        _ = recv(fd, &buf, buf.count, 0)
        Darwin.close(fd)
    }

    func close() {
        process.terminate()
        process.waitUntilExit()
        try? FileManager.default.removeItem(at: dir)
    }

    /// A session that trusts this front's certificate and nothing else, for 127.0.0.1 only.
    func session() -> URLSession {
        URLSession(configuration: .ephemeral, delegate: PinnedTrust(certificate), delegateQueue: nil)
    }
}

/// Trusts exactly one certificate, for the loopback test front, by its bytes. Test-only: production keeps the system's
/// trust. Answered at the session and the task level, since a request with a task delegate asks that one first.
final class PinnedTrust: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let der: Data
    init(_ certificate: SecCertificate) { der = SecCertificateCopyData(certificate) as Data }

    private func answer(_ challenge: URLAuthenticationChallenge) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              challenge.protectionSpace.host == "127.0.0.1", let trust = challenge.protectionSpace.serverTrust else {
            return (.performDefaultHandling, nil)
        }
        let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first
        guard let leaf, SecCertificateCopyData(leaf) as Data == der else { return (.cancelAuthenticationChallenge, nil) }
        return (.useCredential, URLCredential(trust: trust))
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let (d, c) = answer(challenge); completionHandler(d, c)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let (d, c) = answer(challenge); completionHandler(d, c)
    }
}
