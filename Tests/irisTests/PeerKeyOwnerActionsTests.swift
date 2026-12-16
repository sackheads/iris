import Testing
import Foundation
@testable import IrisKit

/// #1013 part 2 (R1, R3, the planner's conditions): the owner adds, revokes and removes peers' keys from Settings
/// only, each change is logged where no agent can write, and the log's last ten show in Settings.
@Suite("Owner-only peer key register and revoke (#1013 part 2)", .timeLimit(.minutes(1)))
struct PeerKeyOwnerActionsTests {
    private func rig() -> (PeerKeyOwnerActions, IrisPaths, () -> Void) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("iris-1013p2-\(UUID().uuidString)")
        let paths = IrisPaths(root: root)
        var tick = 0.0
        let actions = PeerKeyOwnerActions(paths: paths, now: { tick += 60; return Date(timeIntervalSince1970: 1_800_000_000 + tick) })
        return (actions, paths, { try? FileManager.default.removeItem(at: root) })
    }

    private static func wire() -> String { IrisSigningKey().publicKeyWireString }

    @Test("adding a key registers it, resolves at once, and logs it once")
    func addRegistersAndLogs() throws {
        let (actions, _, done) = rig(); defer { done() }
        let key = Self.wire()
        try actions.add(principal: "rune", keyId: nil, publicKey: key + "\n").get()
        #expect(try actions.registry.resolve(principal: "rune", keyId: nil) != nil, "keyId defaults to the principal")
        try actions.add(principal: "rune", keyId: "", publicKey: key).get()
        let changes = actions.recentChanges()
        #expect(changes.count == 1, "re-adding the same key changes nothing and logs nothing")
        #expect(changes.first?.action == .add && changes.first?.keyId == "rune")
        #expect(changes.first?.fingerprint == PeerKeyRegistry.fingerprint(ofWire: key))
    }

    @Test("a bad principal, key id or key is refused with why, and nothing is written")
    func badInputRefused() throws {
        let (actions, paths, done) = rig(); defer { done() }
        #expect(actions.add(principal: "Rune!", keyId: nil, publicKey: Self.wire()).failed == .badPrincipal)
        #expect(actions.add(principal: "rune", keyId: "../x", publicKey: Self.wire()).failed == .badKeyId)
        #expect(actions.add(principal: "rune", keyId: nil, publicKey: "ssh-ed25519 AAAA").failed == .badKey)
        // #1672: an Ed25519 key in romar's old wire form is refused the same way, with a message saying why.
        #expect(actions.add(principal: "rune", keyId: nil, publicKey: "ed25519:A6EHv/POEL4dcN0Y50vAmWfk1jCbpQ1fHdyGZBJVMbg=").failed == .badKey)
        let message = PeerKeyOwnerActions.Failure.badKey.message
        #expect(message.contains("ML-DSA-65") && message.contains("`mldsa65:`"))
        #expect(message.contains("`ed25519:`") && message.contains("no longer accepted"))
        #expect(!FileManager.default.fileExists(atPath: paths.a2aPeersDir.path))
    }

    @Test("a key pasted wrapped across lines, or with spaces inside, is read as the one key")
    func wrappedKeyIsAccepted() throws {
        let (actions, _, done) = rig(); defer { done() }
        let key = Self.wire()
        let wrapped = "  " + stride(from: 0, to: key.count, by: 76).map { i -> String in
            let start = key.index(key.startIndex, offsetBy: i)
            return String(key[start..<key.index(start, offsetBy: min(76, key.count - i))])
        }.joined(separator: "\r\n \t") + "\n"
        try actions.add(principal: "rune", keyId: nil, publicKey: wrapped).get()
        #expect(try actions.registry.list(profile: "rune").map(\.publicKey) == [key], "stored as the unwrapped key")
        #expect(try actions.registry.resolve(principal: "rune", keyId: nil) != nil)
    }

    @Test("a legacy ed25519: peer entry reads in Settings as needing a new key")
    func legacyEntryReadsAsNeedingANewKey() {
        let legacy = RegisteredKey(profile: "rune", keyId: "rune", publicKey: "ed25519:A6EHv/POEL4dcN0Y50vAmWfk1jCbpQ1fHdyGZBJVMbg=")
        #expect(A2APeersSection.legacyKeyNote(legacy) == "rune: Ed25519 key, no longer accepted: use Add New Key… to replace it with the peer's ML-DSA-65 key")
        #expect(A2APeersSection.legacyKeyNote(RegisteredKey(profile: "rune", keyId: "rune", publicKey: Self.wire())) == nil)
    }

    @Test("a different key under a taken key id says to revoke first, and keeps the old one")
    func substitutionSaysRevokeFirst() throws {
        let (actions, _, done) = rig(); defer { done() }
        let first = Self.wire()
        try actions.add(principal: "rune", keyId: nil, publicKey: first).get()
        let result = actions.add(principal: "rune", keyId: nil, publicKey: Self.wire())
        #expect(result.failed == .keyIdTaken(principal: "rune", keyId: "rune"))
        guard case .failure(let why) = result else { return }
        #expect(why.message.contains("Revoke that one first"))
        #expect(try actions.registry.list(profile: "rune").map(\.publicKey) == [first])
    }

    @Test("revoking a key refuses it from the next lookup, and logs its fingerprint")
    func revokeTakesEffectAndLogs() throws {
        let (actions, _, done) = rig(); defer { done() }
        let key = Self.wire()
        try actions.add(principal: "rune", keyId: "k1", publicKey: key).get()
        try actions.revoke(principal: "rune", keyId: "k1").get()
        #expect(try actions.registry.resolve(principal: "rune", keyId: "k1") == nil)
        let latest = try #require(actions.recentChanges().first)
        #expect(latest.action == .revoke && latest.fingerprint == PeerKeyRegistry.fingerprint(ofWire: key))
        try actions.revoke(principal: "rune", keyId: "k1").get()
        #expect(actions.recentChanges().count == 2, "revoking a key that isn't there logs nothing")
    }

    @Test("removing a peer drops every key it had, and is logged")
    func removeDropsThePeer() throws {
        let (actions, _, done) = rig(); defer { done() }
        try actions.add(principal: "rune", keyId: "k1", publicKey: Self.wire()).get()
        try actions.add(principal: "rune", keyId: "k2", publicKey: Self.wire()).get()
        try actions.add(principal: "clomp", keyId: nil, publicKey: Self.wire()).get()
        try actions.remove(principal: "rune").get()
        #expect(actions.registry.principals() == ["clomp"], "the change log beside the keysets isn't a peer")
        #expect(try actions.registry.resolve(principal: "rune", keyId: "k1") == nil)
        #expect(actions.recentChanges().first?.action == .remove)
    }

    @Test("Recent changes is the last ten, newest first")
    func recentIsLastTen() throws {
        let (actions, _, done) = rig(); defer { done() }
        for i in 0..<12 { try actions.add(principal: "peer-\(i)", keyId: nil, publicKey: Self.wire()).get() }
        let recent = actions.recentChanges()
        #expect(recent.map(\.principal) == (2..<12).reversed().map { "peer-\($0)" })
        #expect(A2APeersSection.describe(recent[0]).contains("added peer-11's key peer-11"))
    }

    /// The planner's condition: the log is where agents can't write or truncate it.
    @Test("an agent's write to the change log is refused: write_file is protected, and a shell write is a person's call")
    func changeLogIsProtected() {
        let root = "/tmp/iris-1013p2-\(UUID().uuidString)/state"
        let paths = IrisPaths(root: URL(fileURLWithPath: root))
        let p = PermissionManager(paths: paths, identity: .dev, release: paths)
        let log = paths.a2aPeerChangesLog.path
        #expect(p.isProtectedWrite(toolName: "write_file", path: log))
        #expect(p.writesPolicyStore(toolName: "run_command", details: "echo x >> '\(log)'", workspace: nil, inSandbox: false))
        #expect(p.writesPolicyStore(toolName: "run_command", details: ": > '\(log)'", workspace: nil, inSandbox: false), "truncation too")
    }

    // MARK: #1754: Add New Key… on a legacy row

    /// A real Ed25519 public key in romar's old wire form, on disk as a pre-#1672 build left it (`enroll` refuses it now).
    private static let ed25519Wire = "ed25519:A6EHv/POEL4dcN0Y50vAmWfk1jCbpQ1fHdyGZBJVMbg="

    private func pinLegacy(_ actions: PeerKeyOwnerActions, principal: String = "rune", keyId: String = "rune") throws {
        let dir = actions.registry.directory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try JSONEncoder().encode([RegisteredKey(profile: principal, keyId: keyId, publicKey: Self.ed25519Wire)])
            .write(to: dir.appendingPathComponent("\(principal).json"))
    }

    private func replace(_ actions: PeerKeyOwnerActions, _ key: String, principal: String = "rune", keyId: String = "rune",
                         opened: A2APeersSection.Replacing? = .init(principal: "rune", keyId: "rune")) -> Result<Void, PeerKeyOwnerActions.Failure> {
        A2APeersSection.save(actions, replacing: opened, principal: principal, keyId: keyId, publicKey: key)
    }

    @Test("#1754: a legacy row's Add New Key… replaces the Ed25519 key with the ML-DSA-65 one in one step, logged as revoke and add")
    func legacyRowReplacedInOneStep() throws {
        let (actions, _, done) = rig(); defer { done() }
        try pinLegacy(actions)
        let key = Self.wire()
        try replace(actions, key + "\n").get()
        #expect(try actions.registry.list(profile: "rune") == [RegisteredKey(profile: "rune", keyId: "rune", publicKey: key)],
                "the new key, alone, under the same id")
        #expect(try actions.registry.resolve(principal: "rune", keyId: nil) != nil)
        let changes = actions.recentChanges()
        #expect(changes.map(\.action) == [.add, .revoke], "newest first: \(changes)")
        #expect(changes.first?.fingerprint == PeerKeyRegistry.fingerprint(ofWire: key))
        #expect(changes.last?.fingerprint == PeerKeyOwnerActions.legacyFingerprint(Self.ed25519Wire) && changes.last?.fingerprint?.count == 64)
    }

    @Test("#1754: a key that isn't a valid ML-DSA-65 one leaves the legacy row as it was, and logs nothing",
          arguments: ["", "ssh-ed25519 AAAA", "ed25519:A6EHv/POEL4dcN0Y50vAmWfk1jCbpQ1fHdyGZBJVMbg=", "mldsa65:AAAA"])
    func invalidKeyChangesNothing(_ bad: String) throws {
        let (actions, _, done) = rig(); defer { done() }
        try pinLegacy(actions)
        let before = try Data(contentsOf: actions.registry.directory.appendingPathComponent("rune.json"))
        #expect(replace(actions, bad).failed == .badKey)
        #expect(try Data(contentsOf: actions.registry.directory.appendingPathComponent("rune.json")) == before)
        #expect(actions.recentChanges().isEmpty)
    }

    @Test("#1754: a legacy row under a2a-gateway isn't replaced: the gateway's key is pinned apart, never as a peer's")
    func gatewayRowNotReplaced() throws {
        let (actions, _, done) = rig(); defer { done() }
        let gateway = A2AGatewayKeyStore.principal
        try pinLegacy(actions, principal: gateway, keyId: gateway)
        let before = try Data(contentsOf: actions.registry.directory.appendingPathComponent("\(gateway).json"))
        #expect(replace(actions, Self.wire(), principal: gateway, keyId: gateway,
                        opened: .init(principal: gateway, keyId: gateway)).failed == .reservedPrincipal)
        #expect(try Data(contentsOf: actions.registry.directory.appendingPathComponent("\(gateway).json")) == before)
        #expect(actions.recentChanges().isEmpty)
    }

    @Test("#1754: the action is only for a legacy row: none is offered on an ML-DSA-65 row, and a replace there is refused")
    func notOnAnMLDSARow() throws {
        let (actions, _, done) = rig(); defer { done() }
        let first = Self.wire()
        try actions.add(principal: "rune", keyId: nil, publicKey: first).get()
        let row = try #require(try actions.registry.list(profile: "rune").first)
        #expect(A2APeersSection.legacyKeyNote(row) == nil, "Add New Key… shows only where the note does")
        #expect(actions.replaceLegacyKey(principal: "rune", keyId: "rune", publicKey: Self.wire()).failed == .notLegacy)
        #expect(actions.replaceLegacyKey(principal: "rune", keyId: "other", publicKey: Self.wire()).failed == .notLegacy, "no key there either")
        #expect(try actions.registry.list(profile: "rune").map(\.publicKey) == [first])
    }

    @Test("#1754: a second key under a key id is still refused by the ordinary add, and by a form whose principal or key id was edited")
    func secondKeyStillRefused() throws {
        let (actions, _, done) = rig(); defer { done() }
        let first = Self.wire()
        try actions.add(principal: "rune", keyId: nil, publicKey: first).get()
        #expect(actions.add(principal: "rune", keyId: nil, publicKey: Self.wire()).failed == .keyIdTaken(principal: "rune", keyId: "rune"))
        #expect(replace(actions, Self.wire(), opened: nil).failed == .keyIdTaken(principal: "rune", keyId: "rune"), "no row opened it")
        #expect(try actions.registry.list(profile: "rune").map(\.publicKey) == [first])
    }

    @Test("#1754: Replace Key replaces the row the form was opened from, never an add beside it or a refusal to revoke first (the minder's review)")
    func replaceKeyIgnoresEditedFields() throws {
        let (actions, _, done) = rig(); defer { done() }
        let laptop = RegisteredKey(profile: "rune", keyId: "laptop", publicKey: Self.wire())
        let legacy = RegisteredKey(profile: "rune", keyId: "rune", publicKey: Self.ed25519Wire)
        func pinBoth() throws {
            try FileManager.default.createDirectory(at: actions.registry.directory, withIntermediateDirectories: true)
            try JSONEncoder().encode([legacy, laptop]).write(to: actions.registry.directory.appendingPathComponent("rune.json"))
        }
        func rows() throws -> [RegisteredKey] { try actions.registry.list(profile: "rune").sorted { $0.keyId < $1.keyId } }
        // Each edit, to a new id, to rune's taken `laptop` id, or to another principal, still replaces rune's legacy row alone.
        for (principal, keyId) in [("rune", "other"), ("rune", "laptop"), ("clomp", "clomp")] {
            try pinBoth()
            let key = Self.wire()
            try replace(actions, key, principal: principal, keyId: keyId).get()
            #expect(try rows() == [laptop, RegisteredKey(profile: "rune", keyId: "rune", publicKey: key)], "\(principal)/\(keyId)")
            #expect(try actions.registry.list(profile: "clomp").isEmpty)
        }
        // Opened from a row that isn't legacy: refused, and nothing changes.
        try pinBoth()
        #expect(replace(actions, Self.wire(), opened: .init(principal: "rune", keyId: "laptop")).failed == .notLegacy)
        #expect(try rows() == [laptop, legacy])
    }
}

/// R1: only Settings reaches the owner actions, and only the owner actions reach the registry's mutators. A tripwire,
/// read from the sources: a new caller fails here and has to be looked at.
@Suite("Peer keys change only from Settings (#1013 part 2)")
struct PeerKeyOwnerOnlyTests {
    /// Files whose text holds any needle. `excluding` skips one file, only for a needle its own definition would match.
    private func callers(of needles: [String], excluding definer: String? = nil) throws -> Set<String> {
        let dir = PerfPaths.repoRoot().appendingPathComponent("Sources/IrisKit")
        var found: Set<String> = []
        for case let url as URL in FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)! where url.pathExtension == "swift" {
            guard url.lastPathComponent != definer else { continue }
            let text = try String(contentsOf: url, encoding: .utf8)
            if needles.contains(where: text.contains) { found.insert(url.lastPathComponent) }
        }
        return found
    }

    /// Files that call any of `names`, qualified (`registry.enroll(`) or bare (`enroll(`, inside the type), at a word
    /// boundary, skipping each name's own `func` line (dev-2's #1495 review).
    private func callers(ofFunctions names: [String]) throws -> Set<String> {
        let dir = PerfPaths.repoRoot().appendingPathComponent("Sources/IrisKit")
        // NSRegularExpression, since Swift's Regex has no lookbehind.
        let patterns = try names.map { try NSRegularExpression(pattern: "(?<![A-Za-z0-9_])" + NSRegularExpression.escapedPattern(for: $0)) }
        var found: Set<String> = []
        for case let url as URL in FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)! where url.pathExtension == "swift" {
            let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map(String.init)
            let calls = lines.contains { line in
                zip(names, patterns).contains { name, pattern in
                    pattern.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
                        && !line.contains("func " + name) && !line.trimmingCharacters(in: .whitespaces).hasPrefix("//")
                }
            }
            if calls { found.insert(url.lastPathComponent) }
        }
        return found
    }

    @Test("the registry's mutators are called only by PeerKeyOwnerActions")
    func registryMutatorsOnlyFromOwnerActions() throws {
        // The registry's own file is scanned too, for bare calls (dev-2's #1495 review: exempting it hid any helper there).
        let found = try callers(ofFunctions: ["enroll(", "revoke(profile:", "removePrincipal(", "replaceLegacy("])
        #expect(found == ["PeerKeyOwnerActions.swift"])
    }

    @Test("a peer's access is written only by PeerKeyOwnerActions (#931 B2a)")
    func peerAccessOnlyFromOwnerActions() throws {
        let found = try callers(ofFunctions: ["A2APeerGrants.set(", "A2APeerGrants.unlink("])
        #expect(found == ["PeerKeyOwnerActions.swift"])
    }

    @Test("the owner actions are called only by A2APeersSection, and no tool is named for them")
    func ownerActionsOnlyFromSettings() async throws {
        // Any mention of the type, so `let a: PeerKeyOwnerActions = .init(…)` counts too (dev-2's #1495 review).
        let found = try callers(of: ["PeerKeyOwnerActions"], excluding: "PeerKeyOwnerActions.swift")
        #expect(found == ["A2APeersSection.swift"])
        let tools = await ToolExecutor().getTools(workspaceToolsEnabled: true, githubToolsEnabled: true).map(\.name)
        #expect(!tools.contains { $0.localizedCaseInsensitiveContains("peer") || $0.localizedCaseInsensitiveContains("a2a") })
    }
}

private extension Result where Success == Void, Failure == PeerKeyOwnerActions.Failure {
    var failed: PeerKeyOwnerActions.Failure? { if case .failure(let f) = self { f } else { nil } }
}
