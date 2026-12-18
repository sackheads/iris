import Foundation
import Testing
@testable import IrisKit

/// #1799: what the live suite can be checked for without the test gateway: it's off unless asked for, and it refuses a
/// token file it shouldn't read while never showing a token, in a refusal or anywhere else.
@Suite("a2a live suite settings (#1799)")
struct A2ALiveConfigTests {
    static let sentinel = "live-secret-\(UUID().uuidString)"

    /// A directory of token files, removed by `close`.
    final class Files {
        let dir: URL
        init() throws {
            dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("iris-a2a-live-config-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        @discardableResult
        func token(_ name: String, _ text: String = A2ALiveConfigTests.sentinel, mode: Int16 = 0o600) throws -> String {
            let path = dir.appendingPathComponent(name).path
            try Data((text + "\n").utf8).write(to: URL(fileURLWithPath: path))
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
            return path
        }
        /// Every variable set, each token file 0600 and the user's own.
        func environment() throws -> [String: String] {
            var env = [A2ALiveConfig.urlVariable: "https://gateway.example.invalid"]
            for role in ["INBOX", "PEER", "NOSUBMIT", "EXPIRED"] {
                env[A2ALiveConfig.tokenVariable(role)] = try token(role.lowercased(), "\(A2ALiveConfigTests.sentinel)-\(role)")
            }
            return env
        }
        func close() { try? FileManager.default.removeItem(at: dir) }
    }

    /// Nothing derived from a refusal may hold the token text.
    private func expectNoSecret(_ refusal: A2ALiveConfig.Refusal, sourceLocation: SourceLocation = #_sourceLocation) {
        for shown in ["\(refusal)", String(reflecting: refusal), refusal.testDescription, "\(refusal as Error)",
                      (refusal as NSError).localizedDescription] {
            #expect(!shown.contains(Self.sentinel), sourceLocation: sourceLocation)
        }
    }

    @Test("off unless IRIS_A2A_LIVE is exactly 1: unset, 0, true and empty all skip the suite")
    func offByDefault() {
        #expect(!A2ALiveConfig.isEnabled([:]))
        for value in ["0", "true", "", "yes", " 1"] { #expect(!A2ALiveConfig.isEnabled([A2ALiveConfig.enableVariable: value])) }
        #expect(A2ALiveConfig.isEnabled([A2ALiveConfig.enableVariable: "1"]))
    }

    @Test("the suite's own switch: this run didn't ask for the live suite, so it's skipped",
          .enabled(if: ProcessInfo.processInfo.environment["IRIS_A2A_LIVE"] == nil))
    func skippedInThisRun() {
        #expect(!A2ALiveConfig.isEnabled())
    }

    @Test("every file 0600 and the user's own: the settings load, the tokens trimmed, the principals defaulted")
    func loads() throws {
        let files = try Files()
        defer { files.close() }
        let config = try A2ALiveConfig.load(files.environment()).get()
        #expect(config.inbox.secret == "\(Self.sentinel)-INBOX" && config.expired.secret == "\(Self.sentinel)-EXPIRED")
        #expect(config.inboxPrincipal == "iris" && config.peerPrincipal == "iris-livetest" && config.noSubmitPrincipal == "iris-nosubmit")
        #expect(config.url.absoluteString == "https://gateway.example.invalid")
        guard case .failure(.missing(A2ALiveConfig.gatewayKeyVariable)) = config.gatewayKey else {
            Issue.record("no gateway key set should read as missing")
            return
        }
    }

    @Test("a token file group- or world-readable, or with any other mode than 0600, is refused naming only its path",
          arguments: [0o644, 0o640, 0o604, 0o700, 0o400, 0o4600] as [Int16])
    func refusesMode(_ mode: Int16) throws {
        let files = try Files()
        defer { files.close() }
        var env = try files.environment()
        let path = try files.token("loose", mode: mode)
        env[A2ALiveConfig.tokenVariable("PEER")] = path
        guard case .failure(let refusal) = A2ALiveConfig.load(env) else { Issue.record("mode \(String(mode, radix: 8)) loaded"); return }
        #expect(refusal == .mode(path: path, mode: mode_t(mode)))
        #expect("\(refusal)".contains(path))
        expectNoSecret(refusal)
    }

    /// The test can't `chown` to another user, so it names a different owner instead: the file is the user's own, and
    /// the loader is told to expect someone else.
    @Test("a token file someone else owns is refused naming only its path")
    func refusesOwner() throws {
        let files = try Files()
        defer { files.close() }
        let env = try files.environment()
        guard case .failure(let refusal) = A2ALiveConfig.load(env, uid: getuid() &+ 1) else { Issue.record("loaded"); return }
        #expect(refusal == .owner(path: env[A2ALiveConfig.tokenVariable("INBOX")]!))
        expectNoSecret(refusal)
    }

    @Test("a symlink to a 0600 token file, a directory, a FIFO, a missing file and an empty one are all refused")
    func refusesOtherShapes() throws {
        let files = try Files()
        defer { files.close() }
        let real = try files.token("real")
        let link = files.dir.appendingPathComponent("link").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: real)
        let empty = try files.token("empty", "  ")
        let missing = files.dir.appendingPathComponent("missing").path
        // A FIFO with no writer: a blocking open would never return (dev-3).
        let fifo = files.dir.appendingPathComponent("fifo").path
        try #require(mkfifo(fifo, 0o600) == 0)
        for (path, expected) in [(link, nil), (files.dir.path, A2ALiveConfig.Refusal.notAFile(path: files.dir.path)),
                                 (fifo, .notAFile(path: fifo)),
                                 (missing, nil), (empty, .empty(path: empty))] as [(String, A2ALiveConfig.Refusal?)] {
            var env = try files.environment()
            env[A2ALiveConfig.tokenVariable("NOSUBMIT")] = path
            guard case .failure(let refusal) = A2ALiveConfig.load(env) else { Issue.record("\(path) loaded"); continue }
            if let expected { #expect(refusal == expected) } else {
                guard case .unreadable(path, _) = refusal else { Issue.record("\(path): \(refusal)"); continue }
            }
            expectNoSecret(refusal)
        }
    }

    @Test("a missing variable or a URL that isn't http(s) is refused by name")
    func refusesMissing() throws {
        let files = try Files()
        defer { files.close() }
        var env = try files.environment()
        env[A2ALiveConfig.tokenVariable("EXPIRED")] = nil
        #expect(A2ALiveConfig.load(env).failure == .missing(variable: A2ALiveConfig.tokenVariable("EXPIRED")))
        for url in ["", "gateway.example.invalid", "file:///etc/passwd", "ftp://gateway.example.invalid"] {
            var env = try files.environment()
            env[A2ALiveConfig.urlVariable] = url
            #expect(A2ALiveConfig.load(env).failure == (url.isEmpty ? .missing(variable: A2ALiveConfig.urlVariable)
                                                                      : .badURL(variable: A2ALiveConfig.urlVariable)))
        }
    }

    @Test("the gateway key: from the variable or the file it names, never both, and one that won't parse is refused")
    func gatewayKey() throws {
        let files = try Files()
        defer { files.close() }
        let wire = IrisSigningKey().publicKeyWireString
        let keyFile = try files.token("gateway.pub", wire, mode: 0o644)
        let inline = A2ALiveConfig.gatewayKey([A2ALiveConfig.gatewayKeyVariable: wire])
        let fromFile = A2ALiveConfig.gatewayKey([A2ALiveConfig.gatewayKeyFileVariable: keyFile])
        #expect(try inline.get().rawRepresentation == PeerKeyRegistry.parsePublicKey(wire)?.rawRepresentation)
        #expect(try fromFile.get().rawRepresentation == PeerKeyRegistry.parsePublicKey(wire)?.rawRepresentation)
        #expect(A2ALiveConfig.gatewayKey([A2ALiveConfig.gatewayKeyVariable: wire, A2ALiveConfig.gatewayKeyFileVariable: keyFile]).failure
                == .bothGatewayKeys)
        #expect(A2ALiveConfig.gatewayKey([A2ALiveConfig.gatewayKeyVariable: "ed25519:AAAA"]).failure
                == .badGatewayKey(source: A2ALiveConfig.gatewayKeyVariable))
        let missing = files.dir.appendingPathComponent("nope").path
        #expect(A2ALiveConfig.gatewayKey([A2ALiveConfig.gatewayKeyFileVariable: missing]).failure == .unreadableKeyFile(path: missing))
    }

    @Test("a loaded token never shows its text: description, debugDescription, interpolation, dump and the whole config")
    func tokenNeverShown() throws {
        let files = try Files()
        defer { files.close() }
        let config = try A2ALiveConfig.load(files.environment()).get()
        var dumped = "", dumpedConfig = ""
        dump(config.peer, to: &dumped)
        dump(config, to: &dumpedConfig)
        for shown in ["\(config.peer)", String(reflecting: config.peer), config.peer.testDescription, dumped,
                      "\(config)", String(reflecting: config), dumpedConfig] {
            #expect(!shown.contains(Self.sentinel))
        }
        #expect(config.peer.secret.contains(Self.sentinel), "the secret is still there for the transport")
    }

    /// Two hand-moved clocks: `asleep` moves the continuous one alone, as a sleep does.
    final class Clocks: @unchecked Sendable {
        private let lock = NSLock()
        private var awake = 100.0, slept = 0.0
        func pass(_ seconds: Double) { lock.withLock { awake += seconds } }
        func sleep(_ seconds: Double) { lock.withLock { slept += seconds } }
        var continuous: Double { lock.withLock { awake + slept } }
        var uptime: Double { lock.withLock { awake } }
        func watch() -> A2ALiveSleepWatch { A2ALiveSleepWatch(continuous: { self.continuous }, uptime: { self.uptime }) }
    }

    @Test("a scenario the Mac slept through says so, with the time asleep; one it stayed awake for, however long, says nothing")
    func sleepNote() {
        let clocks = Clocks()
        let watch = clocks.watch()
        clocks.pass(120)
        #expect(watch.note == nil, "two minutes awake isn't a sleep")
        clocks.sleep(1.5)
        #expect(watch.note == nil, "under the threshold: the clocks' own jitter")
        clocks.sleep(35)
        clocks.pass(3)
        #expect(watch.secondsAsleep == 36.5)
        #expect(watch.note == "the Mac slept during this scenario (37 s asleep); the gateway signs iris off on sleep; rerun with the lid open")
    }

    @Test("a scenario that spanned a sleep records the note as an issue; one that didn't records nothing")
    func sleepRecorded() {
        let clocks = Clocks()
        var recorded: [String] = []
        let awake = clocks.watch()
        clocks.pass(10)
        awake.recordIfSlept { note, _ in recorded.append(note) }
        #expect(recorded.isEmpty)
        let slept = clocks.watch()
        clocks.sleep(12)
        slept.recordIfSlept { note, _ in recorded.append(note) }
        #expect(recorded == ["the Mac slept during this scenario (12 s asleep); the gateway signs iris off on sleep; rerun with the lid open"])
    }

    @Test("the real clocks: a watch started now reads no sleep")
    func realClocks() {
        #expect(A2ALiveSleepWatch().note == nil)
    }
}

private extension Result {
    var failure: Failure? { if case .failure(let f) = self { f } else { nil } }
}
