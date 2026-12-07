import Foundation
import CryptoKit

/// #974 Task 16 S3: what a provider guest may address lives in ONE place, `AccessProfileStore`
/// (`AccessProfile.peerRoles`, keyed by the guest's `IdentityKey.providerGuest`). Since #1088 S0 it is the
/// only place: the Keychain roles item `ProviderTokenRegistry` used to hold is read once, to be copied in
/// (`migrate`), and a guest the store has no mapping for has no roles. An unreadable store answers "no roles".
/// The guest's grant also names the Iris accounts a role it steers may spend (`AccessProfile.credentials`,
/// #1088 F1), which nothing reads until S2.
///
/// The registry only ever creates, replaces or deletes the profile and mapping it generated itself
/// (`generatedProfileId`). A mapping an operator wrote to some other profile is never touched here: the
/// store wins, and the registry's own grants stay out of its way.
enum ProviderGuestGrants {
    /// `guest-<clientId with '.' as '_'>-<12 hex of sha256(clientId)>`: a client id may contain '.', which a
    /// profile id may not, and the digest keeps `a.b` and `a_b` apart.
    static func generatedProfileId(forClientId clientId: String) -> String? {
        guard ProviderTokenRegistry.isValidClientIdShape(clientId), !ProviderTokenRegistry.isReservedSpelling(clientId) else { return nil }
        let digest = SHA256.hash(data: Data(clientId.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
        let id = "guest-" + clientId.replacingOccurrences(of: ".", with: "_") + "-" + digest
        return AccessProfileStore.isValidProfileId(id) ? id : nil
    }

    /// What Settings → Guest access grants one guest (#1088 S0): the roles it may steer and the Iris accounts
    /// they may spend for it.
    struct Grant: Equatable, Sendable {
        var roles: Set<String> = []
        var accounts: Set<AccountRef> = []
        var isEmpty: Bool { roles.isEmpty && accounts.isEmpty }
        var profile: AccessProfile { AccessProfile(credentials: accounts, peerRoles: roles) }
    }

    enum Outcome: Equatable {
        case written
        /// The guest is mapped to a profile this registry did not generate; left alone.
        case operatorOwned
        /// The mapping, or the profile it names, cannot be read; nothing was written.
        case unreadable
    }

    /// What `clientId` may address: its mapped profile's roles, and nothing when it has no mapping or the store
    /// cannot be read. A client with no registered token has no reach whatever the store says.
    static func allowedRoles(clientId: String, registry: ProviderTokenRegistry, store: AccessProfileStore) -> Set<String> {
        guard registry.isRegistered(clientId: clientId), let identity = IdentityKey.providerGuest(clientId: clientId) else { return [] }
        guard case .found(let profile) = store.lookupMappedProfile(for: identity) else { return [] }
        return profile.peerRoles
    }

    /// Who holds `clientId`'s grant, as Settings shows it: the registry's own generated profile (editable
    /// there), a profile someone else mapped it to (shown, never changed), none yet, or an unreadable store.
    enum Holder: Equatable {
        case registry(Grant)
        case operatorOwned(profileId: String, Grant?)
        case none
        case unreadable
    }

    static func holder(clientId: String, store: AccessProfileStore) -> Holder {
        guard let identity = IdentityKey.providerGuest(clientId: clientId), let ownId = generatedProfileId(forClientId: clientId) else {
            return .unreadable
        }
        func grant(_ profile: AccessProfile) -> Grant { Grant(roles: profile.peerRoles, accounts: profile.credentials) }
        switch store.lookupMapping(for: identity) {
        case .absent: return .none
        case .unreadable: return .unreadable
        case .found(let mapped) where mapped != ownId:
            if case .found(let profile) = store.lookupProfile(id: mapped) { return .operatorOwned(profileId: mapped, grant(profile)) }
            return .operatorOwned(profileId: mapped, nil)
        case .found:
            guard case .found(let profile) = store.lookupProfile(id: ownId) else { return .unreadable }
            return .registry(grant(profile))
        }
    }

    /// The registry's own generated profile's grant for `clientId` (empty if it has none, or the guest is
    /// mapped elsewhere): what `grant` restores after a failed call.
    static func registryGrant(clientId: String, store: AccessProfileStore) -> Grant {
        if case .registry(let grant) = holder(clientId: clientId, store: store) { return grant }
        return Grant()
    }

    /// Records `grant` for `clientId` in the store. An empty grant clears the registry's own profile.
    @discardableResult
    static func grant(_ grant: Grant, clientId: String, store: AccessProfileStore, writer: AccessProfileWriter) throws -> Outcome {
        guard let identity = IdentityKey.providerGuest(clientId: clientId), let ownId = generatedProfileId(forClientId: clientId) else {
            return .unreadable
        }
        switch store.lookupMapping(for: identity) {
        case .unreadable: return .unreadable
        case .found(let mapped) where mapped != ownId: return .operatorOwned
        case .found:
            if grant.isEmpty { try clear(clientId: clientId, store: store, writer: writer); return .written }
            try writer.writeProfile(id: ownId, grant.profile, replacing: true)
            return .written
        case .absent:
            if grant.isEmpty { return .written }
            try writer.writeProfile(id: ownId, grant.profile, replacing: true)
            try writer.setMapping(identity, profileId: ownId, replacing: false)
            return .written
        }
    }

    /// Removes the registry's own profile and mapping for `clientId`; an operator's mapping stays.
    static func clear(clientId: String, store: AccessProfileStore, writer: AccessProfileWriter) throws {
        guard let identity = IdentityKey.providerGuest(clientId: clientId), let ownId = generatedProfileId(forClientId: clientId) else { return }
        switch store.lookupMapping(for: identity) {
        case .found(let mapped) where mapped == ownId:
            try writer.removeMapping(identity)
            try writer.removeProfile(id: ownId)
        case .absent:
            try writer.removeProfile(id: ownId)
        case .found, .unreadable:
            return
        }
    }

    /// Copies each registered guest's Keychain roles into the store: a guest that already has a mapping is
    /// skipped (never overwritten), and so is one whose generated profile file exists with anything but exactly
    /// those roles. Returns the client ids it skipped for a reason other than "already mapped". It doesn't touch
    /// the Keychain item: `ProviderTokenRegistry.migrateRolesToAccessStore` deletes it once nothing was skipped.
    @discardableResult
    static func migrate(registry: ProviderTokenRegistry, store: AccessProfileStore, writer: AccessProfileWriter) -> [String] {
        var skipped: [String] = []
        for clientId in registry.allClientIds().sorted() {
            let roles = registry.legacyRoles(forClientId: clientId)
            guard !roles.isEmpty, let identity = IdentityKey.providerGuest(clientId: clientId),
                  let ownId = generatedProfileId(forClientId: clientId) else { continue }
            // One read: an unreadable mapping is a skip, so the item that holds the only copy is kept.
            switch store.lookupMapping(for: identity) {
            case .absent: break
            case .unreadable: skipped.append(clientId); continue
            case .found: continue
            }
            let expected = AccessProfile(peerRoles: roles)
            do {
                switch store.lookupProfile(id: ownId) {
                case .found(let existing) where existing == expected: break
                case .absent: try writer.writeProfile(id: ownId, expected, replacing: false)
                case .found, .unreadable: skipped.append(clientId); continue
                }
                try writer.setMapping(identity, profileId: ownId, replacing: false)
            } catch {
                skipped.append(clientId)
            }
        }
        return skipped
    }
}
