import Foundation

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
        case badPrincipal, badKeyId, badKey
        case keyIdTaken(principal: String, keyId: String)
        case store(String)

        var message: String {
            switch self {
            case .badPrincipal: return "The principal must be lowercase letters, digits and dashes, at most 32 characters."
            case .badKeyId: return "The key id must be lowercase letters, digits and dashes, at most 32 characters."
            case .badKey: return "That isn't an Ed25519 public key: paste the peer's `ed25519:` line exactly as it gave it."
            case .keyIdTaken(let p, let k): return "\(p) already has a different key under the id \(k). Revoke that one first."
            case .store(let why): return "The peer registry couldn't be changed: \(why)"
            }
        }
    }

    /// Registers a peer's key; `keyId` defaults to the principal. Re-adding the same key changes nothing and logs nothing.
    func add(principal: String, keyId: String?, publicKey wire: String) -> Result<Void, Failure> {
        let keyId = keyId.flatMap { $0.isEmpty ? nil : $0 } ?? principal
        let wire = wire.trimmingCharacters(in: .whitespacesAndNewlines)
        guard PeerKeyRegistry.isValidPrincipal(principal) else { return .failure(.badPrincipal) }
        guard PeerKeyRegistry.isValidPrincipal(keyId) else { return .failure(.badKeyId) }
        // nil for anything `enroll` would refuse: not `ed25519:`, not 32 bytes, or a small-order point.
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

    /// Removes a peer and every key it had.
    func remove(principal: String) -> Result<Void, Failure> {
        guard PeerKeyRegistry.isValidPrincipal(principal) else { return .failure(.badPrincipal) }
        let had = registry.principals().contains(principal)
        do { try registry.removePrincipal(principal) } catch { return .failure(.store(String(describing: error))) }
        if had { log(.init(date: now(), action: .remove, principal: principal, keyId: nil, fingerprint: nil)) }
        return .success(())
    }

    // MARK: The change log

    struct Change: Codable, Equatable {
        enum Action: String, Codable { case add, revoke, remove }
        var date: Date
        var action: Action
        var principal: String
        var keyId: String?
        var fingerprint: String?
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
