import Foundation
import Security

/// Bearer tokens for clients of the loopback MCP provider (#1067). One token per registered
/// client id, Keychain-bound under `KeychainManager.mcpProviderService`. The in-memory cache is
/// the hot-path read: a Keychain lookup on every HTTP request is unacceptable (a locked or
/// denied item can raise a user-facing prompt), so every mutation re-reads the whole map once and
/// keeps it resident.
final class ProviderTokenRegistry: @unchecked Sendable {
    /// `ProviderMailbox.MailboxParty.iris` (Task 6) is distinct from this string by construction
    /// at the mailbox layer, but `ProviderArtifactStore`'s authorized-reader sets (Task 7) are
    /// plain `Set<String>` with no equivalent type separation — a client registered under this
    /// literal could still gain a read via `authorizeAll(adding: Self.reservedClientId)`'s string
    /// match alone. Reserving it here closes that second surface.
    static let reservedClientId = "iris"

    enum RegistryError: Error, Equatable {
        case reservedClientId
        case invalidClientId
        /// A role name `SessionRoles.normalizedName` rejects (invalid or reserved).
        case invalidRole
        /// A grant needs a registered client: an id with no token must not lend its roles to the
        /// next registrant.
        case notRegistered
        /// The access-profile store (`profiles/`) cannot be read, so a grant cannot be recorded in it.
        case accessStoreUnreadable
        /// The guest is mapped to a profile the provider did not write, and the store wins, so a grant made
        /// here would have no effect on its reach. Change that profile instead.
        case storeOwnsGrant
    }

    private let keychain: KeychainManager
    /// Guards the dictionaries only — a reader (`clientId(forToken:)`, `isRegistered`,
    /// `allClientIds`) takes this and nothing else, so it is never blocked behind a slow or
    /// prompting Keychain call.
    private let lock = NSLock()
    /// Serializes `issueToken`/`revokeToken` across their Keychain I/O: without this, two
    /// concurrent calls for the same client id could leave Keychain and the dictionaries
    /// disagreeing about which token is current (dev-2/dev-3 review). Held for the whole write,
    /// `lock` only for the brief dictionary update inside it — never the other way around, so a
    /// reader can never be stuck behind a Keychain prompt in `issueToken`/`revokeToken`.
    private let writeLock = NSLock()
    private var cache: [String: String] = [:]          // clientId -> token
    private var reverseCache: [String: String] = [:]   // token -> clientId
    /// The roles the old Keychain roles item granted (#1066), normalised, kept only to be copied into the
    /// access-profile store (#1088 S0). They grant nothing: `guestRoles` reads the store alone.
    private var roleCache: [String: Set<String>] = [:]
    /// The roles item couldn't be read at load, so `migrateRolesToAccessStore` must not delete it: what it
    /// holds was never copied.
    private var rolesLoadFailed = false

    /// Set when the Keychain load in `init` failed (locked item, a Deny, a damaged item). The
    /// cache then starts empty — fail-closed: nothing resolves until a client re-registers via
    /// `issueToken`. There is no automatic reload of a failed load; this property only lets a
    /// caller notice the failure happened, it does not retry it.
    private(set) var keychainLoadError: Error?

    /// A conservative allowlist, not a denylist of specific look-alikes: lowercase ASCII
    /// alphanumerics plus `.`, `_`, `-`, starting with an alphanumeric, 1-64 characters. This is
    /// what actually closes the spoofing class dev-2/dev-3 found — fullwidth "ｉｒｉｓ", Cyrillic
    /// "іris", a zero-width-joined "ir\u{200B}is", and Turkish "İris" all fail this character
    /// class, where a normalize-then-compare-to-"iris" check (this file's earlier fix) let every
    /// one of them through. The exact lowercase spelling "iris" still passes this allowlist on
    /// its own, since it is itself a valid identifier shape — `isReservedSpelling` below is the
    /// second, explicit guard that rejects that one specific case.
    static func isValidClientIdShape(_ clientId: String) -> Bool {
        guard clientId.count <= 64, let first = clientId.unicodeScalars.first else { return false }
        guard first.isASCII, CharacterSet.lowercaseASCIILetters.contains(first) || CharacterSet.asciiDigits.contains(first) else {
            return false
        }
        return clientId.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && (CharacterSet.lowercaseASCIILetters.contains(scalar) || CharacterSet.asciiDigits.contains(scalar)
                || scalar == "." || scalar == "_" || scalar == "-")
        }
    }

    static func isReservedSpelling(_ clientId: String) -> Bool { clientId == reservedClientId }

    /// Where a guest's roles live besides the Keychain (#974 Task 16 S3); nil keeps the registry
    /// Keychain-only, which is how a test of the registry alone builds it.
    private let accessStore: AccessProfileStore?
    private let accessWriter: AccessProfileWriter?

    init(keychain: KeychainManager = .shared, accessPaths: IrisPaths? = nil) {
        self.keychain = keychain
        self.accessStore = accessPaths.map { AccessProfileStore(paths: $0) }
        self.accessWriter = accessPaths.map { AccessProfileWriter(paths: $0) }
        var cache: [String: String] = [:]
        var reverseCache: [String: String] = [:]
        do {
            let loaded = try keychain.secretsOrThrow(service: KeychainManager.mcpProviderService)
            for (clientId, token) in loaded
            where Self.isValidClientIdShape(clientId) && !Self.isReservedSpelling(clientId) {
                // Two client ids sharing one stored token (only reachable through a write outside
                // issueToken) would otherwise make reverseCache resolve to whichever wins the
                // loop; skip every duplicate so a token resolves to at most one client id.
                guard reverseCache[token] == nil else { continue }
                cache[clientId] = token
                reverseCache[token] = clientId
            }
        } catch {
            keychainLoadError = error
        }
        self.cache = cache
        self.reverseCache = reverseCache
        // The old roles item, read only to be copied into the store: an unreadable one copies nothing
        // (and is never deleted), and an entry that is malformed, for an unusable client id, or for a
        // role name that does not normalise is dropped rather than copied.
        var roleCache: [String: Set<String>] = [:]
        do {
            let loaded = try keychain.secretsOrThrow(service: KeychainManager.mcpProviderRolesService)
            for (clientId, json) in loaded
            where Self.isValidClientIdShape(clientId) && !Self.isReservedSpelling(clientId) && cache[clientId] != nil {
                guard let data = json.data(using: .utf8), let names = try? JSONDecoder().decode([String].self, from: data)
                else { continue }
                let roles = Set(names.compactMap { SessionRoles.normalizedName($0) })
                if !roles.isEmpty { roleCache[clientId] = roles }
            }
        } catch {
            keychainLoadError = keychainLoadError ?? error
            rolesLoadFailed = true
        }
        self.roleCache = roleCache
    }

    func issueToken(forClientId clientId: String) throws -> String {
        guard Self.isValidClientIdShape(clientId) else { throw RegistryError.invalidClientId }
        guard !Self.isReservedSpelling(clientId) else { throw RegistryError.reservedClientId }
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed with status \(status)")
        let token = Data(bytes).base64EncodedString()
        return try writeLock.withLock {
            // A first registration starts with no roles: a grant left in the Keychain by an earlier
            // registration of this id (a revoke whose roles write failed) is cleared, not inherited.
            if !isRegistered(clientId: clientId) {
                try keychain.updateSecretsOrThrow(service: KeychainManager.mcpProviderRolesService) { dict in
                    dict[clientId] = nil
                }
                if let accessStore, let accessWriter { try ProviderGuestGrants.clear(clientId: clientId, store: accessStore, writer: accessWriter) }
            }
            try keychain.updateSecretsOrThrow(service: KeychainManager.mcpProviderService) { dict in
                dict[clientId] = token
            }
            lock.withLock {
                // Re-issuing for an already-registered client id must invalidate its old token,
                // or the old one keeps resolving through clientId(forToken:) after Keychain no
                // longer holds it.
                if let oldToken = cache[clientId] { reverseCache[oldToken] = nil }
                cache[clientId] = token
                reverseCache[token] = clientId
            }
            return token
        }
    }

    func revokeToken(forClientId clientId: String) throws {
        try writeLock.withLock {
            // The in-memory cache — the hot path every admission decision actually reads — is
            // cleared FIRST, before the Keychain write is even attempted. A revoke that fails to
            // persist is a recoverable problem the caller can retry (and, until it does, the
            // revoked token would resurrect on the next process launch that reloads from
            // Keychain — Task 8's revoke path must surface this throw, not swallow it); a revoke
            // that still resolves through clientId(forToken:) because the cache kept the old
            // token in THIS process is the actual security bug this fixes (dev-2 review on
            // #1069): it fails open exactly when it matters least to.
            lock.withLock {
                if let token = cache.removeValue(forKey: clientId) {
                    reverseCache[token] = nil
                }
            }
            // The grant goes first for the same reason: a revoked client must not keep reaching
            // roles in this process because a Keychain write failed.
            lock.withLock { roleCache[clientId] = nil }
            if let accessStore, let accessWriter { try ProviderGuestGrants.clear(clientId: clientId, store: accessStore, writer: accessWriter) }
            // The token item first: the retired roles item grants nothing (#1088 S0), so a failure on it
            // must not leave a token to come back at the next launch. An entry left there is cleared when
            // the id is next registered, before anything could copy it.
            try keychain.updateSecretsOrThrow(service: KeychainManager.mcpProviderService) { dict in
                dict[clientId] = nil
            }
            try keychain.updateSecretsOrThrow(service: KeychainManager.mcpProviderRolesService) { dict in
                dict[clientId] = nil
            }
        }
    }

    /// What `clientId` may address as a guest: the access-profile store's answer, and nothing for a guest it
    /// has no mapping for (#1088 S0 retired the Keychain fallback). Read on every call, so a narrowed or removed
    /// mapping reaches a live guest's next send. A registry with no store (a test of the registry alone)
    /// grants nothing.
    func guestRoles(forClientId clientId: String) -> Set<String> {
        guard let accessStore else { return [] }
        return ProviderGuestGrants.allowedRoles(clientId: clientId, registry: self, store: accessStore)
    }

    /// Copies the old Keychain roles of every registered guest into the store (see `ProviderGuestGrants.migrate`),
    /// then deletes the roles item once nothing was skipped, so the copy happens once. A guest it skipped has no
    /// roles until the store is fixed: the item stays, and the next start copies it again. Returns the skipped ids.
    @discardableResult
    func migrateRolesToAccessStore() -> [String] {
        guard let accessStore, let accessWriter else { return [] }
        let skipped = ProviderGuestGrants.migrate(registry: self, store: accessStore, writer: accessWriter)
        // Nothing was copied from a registry whose tokens didn't load, so the item is kept then too.
        guard skipped.isEmpty, !rolesLoadFailed, keychainLoadError == nil else { return skipped }
        writeLock.withLock {
            keychain.deleteSecrets(service: KeychainManager.mcpProviderRolesService)
            lock.withLock { roleCache = [:] }
        }
        return skipped
    }

    /// The old roles item's grant for `clientId` (#1066), read only by the one-time copy into the store.
    func legacyRoles(forClientId clientId: String) -> Set<String> {
        lock.withLock { cache[clientId] == nil ? [] : (roleCache[clientId] ?? []) }
    }

    /// Replaces `clientId`'s grant in the access-profile store (#1088 S0): the roles it may steer and the Iris
    /// accounts they may spend for it. Every role goes through `SessionRoles.normalizedName` (one rejected name
    /// fails the whole call and changes nothing), and a client id that cannot be registered cannot hold a grant.
    /// An empty grant clears it. A guest mapped to a profile the registry didn't write is refused, never changed.
    func setGrant(_ grant: ProviderGuestGrants.Grant, forClientId clientId: String) throws {
        guard Self.isValidClientIdShape(clientId) else { throw RegistryError.invalidClientId }
        guard !Self.isReservedSpelling(clientId) else { throw RegistryError.reservedClientId }
        var normalised = grant
        normalised.roles = []
        for role in grant.roles {
            guard let name = SessionRoles.normalizedName(role) else { throw RegistryError.invalidRole }
            normalised.roles.insert(name)
        }
        guard let accessStore, let accessWriter else { throw RegistryError.accessStoreUnreadable }
        try writeLock.withLock {
            guard isRegistered(clientId: clientId) else { throw RegistryError.notRegistered }
            switch try ProviderGuestGrants.grant(normalised, clientId: clientId, store: accessStore, writer: accessWriter) {
            case .unreadable: throw RegistryError.accessStoreUnreadable
            case .operatorOwned: throw RegistryError.storeOwnsGrant
            case .written: break
            }
        }
    }

    func clientId(forToken token: String) -> String? {
        lock.withLock { reverseCache[token] }
    }

    func allClientIds() -> [String] {
        lock.withLock { Array(cache.keys) }
    }

    func isRegistered(clientId: String) -> Bool {
        lock.withLock { cache[clientId] != nil }
    }
}

private extension CharacterSet {
    static let lowercaseASCIILetters = CharacterSet(charactersIn: "a"..."z")
    static let asciiDigits = CharacterSet(charactersIn: "0"..."9")
}
