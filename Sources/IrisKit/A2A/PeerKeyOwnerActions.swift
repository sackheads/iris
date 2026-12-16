import Foundation
import CryptoKit

/// #1013 part 2 (R1, R3): the owner's add, revoke and remove of peers' public keys. The only caller of
/// `PeerKeyRegistry`'s mutators, and only `A2APeersSection` (Settings) calls these: no tool, command or agent path
/// reaches them (`PeerKeyOwnerActionsTests` pins it). Each change is appended to `IrisPaths.a2aPeerChangesLog`.
struct PeerKeyOwnerActions {
    let registry: PeerKeyRegistry
    var now: () -> Date = Date.init

    init(paths: IrisPaths = .default, now: @escaping () -> Date = Date.init) {
        self.registry = PeerKeyRegistry(paths: paths)
        self.now = now
    }

    enum Failure: Error, Equatable {
        case badPrincipal, badKeyId, badKey, reservedPrincipal, notLegacy
        case keyIdTaken(principal: String, keyId: String)
        case store(String)

        var message: String {
            switch self {
            case .badPrincipal: return "The principal must be lowercase letters, digits and dashes, at most 32 characters."
            case .reservedPrincipal: return "a2a-gateway is the gateway's own name, never a peer's: pin its key under Settings → Integrations → A2A gateway → Gateway key."
            case .badKeyId: return "The key id must be lowercase letters, digits and dashes, at most 32 characters."
            case .badKey: return "That isn't an ML-DSA-65 public key: paste the peer's `mldsa65:` line exactly as it gave it. Ed25519 keys (`ed25519:`) are no longer accepted, so a peer that sent one must send its new key."
            case .keyIdTaken(let p, let k): return "\(p) already has a different key under the id \(k). Revoke that one first."
            case .notLegacy: return "That key id no longer holds an Ed25519 key, so there's nothing to replace: add the key with Add Peer Key… instead."
            case .store(let why): return "The peer registry couldn't be changed: \(why)"
            }
        }
    }

    /// Registers a peer's key; `keyId` defaults to the principal. Re-adding the same key changes nothing and logs nothing.
    func add(principal: String, keyId: String?, publicKey wire: String) -> Result<Void, Failure> {
        let keyId = keyId.flatMap { $0.isEmpty ? nil : $0 } ?? principal
        // A 2.6 KB key often arrives wrapped across lines; base64 has no whitespace of its own.
        let wire = String(wire.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) })
        guard PeerKeyRegistry.isValidPrincipal(principal) else { return .failure(.badPrincipal) }
        // #1761: the gateway's key lives apart (`A2AGatewayKeyStore`); a peer by its name, as romar reserves it, is refused.
        guard principal != A2AGatewayKeyStore.principal else { return .failure(.reservedPrincipal) }
        guard PeerKeyRegistry.isValidPrincipal(keyId) else { return .failure(.badKeyId) }
        // nil for anything `enroll` would refuse: not `mldsa65:` (an `ed25519:` key included), or not 1,952 bytes.
        guard let fingerprint = PeerKeyRegistry.fingerprint(ofWire: wire) else {
            return .failure(.badKey)
        }
        let before = (try? registry.list(profile: principal)) ?? []
        do {
            try registry.enroll(RegisteredKey(profile: principal, keyId: keyId, publicKey: wire))
        } catch is PeerKeySubstitutionError {
            return .failure(.keyIdTaken(principal: principal, keyId: keyId))
        } catch {
            return .failure(.store(String(describing: error)))
        }
        if !before.contains(where: { $0.keyId == keyId }) {
            log(.init(date: now(), action: .add, principal: principal, keyId: keyId, fingerprint: fingerprint))
        }
        return .success(())
    }

    /// #1754: the legacy row's Add New Key…: the peer's ML-DSA-65 key replaces the Ed25519 one under the same key id, in
    /// one write (`PeerKeyRegistry.replaceLegacy`), so it's never revoked and then left without a key. A key that isn't
    /// valid, or a key id that holds no Ed25519 key, changes nothing. Logged as the revoke and the add it stands for.
    func replaceLegacyKey(principal: String, keyId: String, publicKey wire: String) -> Result<Void, Failure> {
        let wire = String(wire.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) })
        guard PeerKeyRegistry.isValidPrincipal(principal) else { return .failure(.badPrincipal) }
        // As `add`: a legacy row under the gateway's name, from before #1761, is never re-pinned as a peer's.
        guard principal != A2AGatewayKeyStore.principal else { return .failure(.reservedPrincipal) }
        guard PeerKeyRegistry.isValidPrincipal(keyId) else { return .failure(.badKeyId) }
        guard let fingerprint = PeerKeyRegistry.fingerprint(ofWire: wire) else { return .failure(.badKey) }
        let replaced: String
        do {
            replaced = try registry.replaceLegacy(RegisteredKey(profile: principal, keyId: keyId, publicKey: wire))
        } catch is PeerKeyNotLegacyError {
            return .failure(.notLegacy)
        } catch {
            return .failure(.store(String(describing: error)))
        }
        log(.init(date: now(), action: .revoke, principal: principal, keyId: keyId, fingerprint: Self.legacyFingerprint(replaced)))
        log(.init(date: now(), action: .add, principal: principal, keyId: keyId, fingerprint: fingerprint))
        return .success(())
    }

    /// An `ed25519:` key's fingerprint as a pre-#1672 build showed it: the SHA-256, hex, of the raw public key.
    static func legacyFingerprint(_ wire: String) -> String {
        guard let raw = Data(base64Encoded: String(wire.dropFirst(PeerKeyRegistry.legacyKeyPrefix.count))) else { return "unreadable" }
        return SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
    }

    /// Revokes one key; the next signature under it is refused (`resolve` reads the file each time).
    func revoke(principal: String, keyId: String) -> Result<Void, Failure> {
        guard PeerKeyRegistry.isValidPrincipal(principal) else { return .failure(.badPrincipal) }
        let existing = ((try? registry.list(profile: principal)) ?? []).first { $0.keyId == keyId }
        do { try registry.revoke(profile: principal, keyId: keyId) } catch { return .failure(.store(String(describing: error))) }
        if let existing {
            log(.init(date: now(), action: .revoke, principal: principal, keyId: keyId,
                      fingerprint: PeerKeyRegistry.fingerprint(ofWire: existing.publicKey) ?? "unreadable"))
        }
        return .success(())
    }

    /// Removes a peer, every key it had and the access it was given (#931 B2a), so a peer added back later starts
    /// unlinked. The keys go first: a peer whose access couldn't be removed is still unable to send anything.
    func remove(principal: String) -> Result<Void, Failure> {
        guard PeerKeyRegistry.isValidPrincipal(principal) else { return .failure(.badPrincipal) }
        let had = registry.principals().contains(principal)
        do { try registry.removePrincipal(principal) } catch { return .failure(.store(String(describing: error))) }
        if had { log(.init(date: now(), action: .remove, principal: principal, keyId: nil, fingerprint: nil)) }
        if case .failure(let why) = A2APeerGrants.unlink(principal: principal, store: accessStore, writer: accessWriter) {
            return .failure(.store("its keys are removed, but its access wasn't, so adding it back may bring that back. \(why.message)"))
        }
        return .success(())
    }

    // MARK: Access (#931 B2a)

    private var accessStore: AccessProfileStore { AccessProfileStore(paths: registry.paths) }
    private var accessWriter: AccessProfileWriter { AccessProfileWriter(paths: registry.paths) }

    /// What the peer's tasks may use. Unlinked until the owner grants something.
    func access(principal: String) -> A2APeerGrants.State {
        A2APeerGrants.state(principal: principal, store: accessStore)
    }

    /// Sets the peer's tools and folders; an empty grant unlinks it. Logged when it changes what the peer has.
    func setAccess(principal: String, _ grant: A2APeerGrants.Grant,
                   rootRefusal: (String, Bool) -> String? = { A2APeerGrants.rootRefusal($0, readOnly: $1) }) -> Result<Void, A2APeerGrants.Failure> {
        let before = access(principal: principal)
        let result = A2APeerGrants.set(grant, principal: principal, store: accessStore, writer: accessWriter, rootRefusal: rootRefusal)
        let after = access(principal: principal)
        if case .success = result, after != before {
            log(.init(date: now(), action: .access, principal: principal, keyId: nil, fingerprint: nil, detail: Self.summary(after)))
        }
        return result
    }

    static func summary(_ state: A2APeerGrants.State) -> String {
        switch state {
        case .unlinked: return "no access"
        case .ownerMapped(let id): return "the profile \(id)"
        case .unreadable: return "unreadable"
        case .linked(let grant):
            let tools = grant.tools.isEmpty ? "no tools" : grant.tools.sorted().joined(separator: ", ")
            let roots = grant.roots.isEmpty ? "no folders" : grant.roots.map { $0.readOnly ? "\($0.path) (read-only)" : $0.path }.joined(separator: ", ")
            return "\(tools); \(roots)"
        }
    }

    // MARK: The change log

    struct Change: Codable, Equatable {
        enum Action: String, Codable { case add, revoke, remove, access }
        var date: Date
        var action: Action
        var principal: String
        var keyId: String?
        var fingerprint: String?
        /// For `.access`: what the peer may use after the change.
        var detail: String? = nil
    }

    /// The last `limit` changes, newest first. A line that doesn't decode is skipped, not fatal.
    func recentChanges(limit: Int = 10) -> [Change] {
        guard let text = try? String(contentsOf: registry.paths.a2aPeerChangesLog, encoding: .utf8) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let changes = text.split(separator: "\n").compactMap { try? decoder.decode(Change.self, from: Data($0.utf8)) }
        return Array(changes.suffix(limit).reversed())
    }

    /// One JSON line appended. Best effort: the registry change has already happened, and a log that can't be written
    /// mustn't undo it.
    private func log(_ change: Change) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .sortedKeys
        guard let line = try? encoder.encode(change) else { return }
        let url = registry.paths.a2aPeerChangesLog
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: line + Data("\n".utf8))
        } else {
            try? (line + Data("\n".utf8)).write(to: url)
        }
    }
}
