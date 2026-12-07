import Foundation
import Observation

/// The logic behind Settings → Integrations → Guest access (#1088 S0, F5): the two switches that turn the
/// loopback MCP provider and its guest sessions on, and one row per guest with a named token, the roles it
/// may steer and the Iris accounts those roles may spend for it. Grants go to the access-profile store
/// through the runtime's own token registry, so a running provider sees them at once.
@MainActor
@Observable
final class GuestAccessModel {
    struct Guest: Identifiable, Equatable {
        let clientId: String
        let holder: ProviderGuestGrants.Holder
        var id: String { clientId }
    }

    enum EditState: Equatable {
        case editable
        case disabled(String)
    }

    /// The token just issued for a guest, shown once: Iris keeps it only in the Keychain and never shows it again.
    struct IssuedToken: Equatable {
        let clientId: String
        let token: String
    }

    @ObservationIgnored private let config: ConfigManager
    @ObservationIgnored private let runtime: MCPProviderRuntime
    @ObservationIgnored private let store: AccessProfileStore
    @ObservationIgnored private let heldRoles: @MainActor () -> Set<String>
    private(set) var guests: [Guest] = []
    private(set) var issued: IssuedToken?
    private(set) var message: String?

    /// `heldRoles` is every role a session holds now; Settings passes its own state's.
    init(config: ConfigManager = .shared, runtime: MCPProviderRuntime = .shared, paths: IrisPaths = .default,
         heldRoles: @escaping @MainActor () -> Set<String>) {
        self.config = config
        self.runtime = runtime
        self.store = AccessProfileStore(paths: paths)
        self.heldRoles = heldRoles
        reload()
    }

    /// Changed only over a guarded item that read normally, as every protected setting is.
    var editState: EditState {
        if config.guardedState != .normal {
            return .disabled(GuardedSettings.settingsBanner(for: config.guardedState)
                ?? "Iris's protected settings are not available yet, so they cannot be changed here.")
        }
        if config.guardedKeychain?.areWritesBlocked == true {
            return .disabled("Iris's Keychain item could not be read at launch, so nothing can be saved to it.")
        }
        return .editable
    }

    var providerEnabled: Bool { config.mcpProviderEnabled }
    var guestSessionsEnabled: Bool { config.mcpGuestSessionsEnabled }
    var status: MCPProviderRuntime.Status { runtime.status }
    var unmigratedGuests: [String] { runtime.unmigratedGuests }
    /// The token store couldn't be read: no guest can be added or changed until a start reads it.
    var tokenStoreUnreadable: Bool { runtime.registry().keychainLoadError != nil }
    /// Iris's own GitHub account can be ticked only once its token is configured (#966).
    var githubAccountAvailable: Bool { config.hasGitHubToken }

    /// The roles a guest's row offers: every role a session holds now, and any the grant already names.
    func roleChoices(for guest: Guest) -> [String] {
        var roles = heldRoles()
        if case .registry(let grant) = guest.holder { roles.formUnion(grant.roles) }
        return roles.sorted()
    }

    func reload() {
        let registry = runtime.registry()
        guests = registry.allClientIds().sorted().map { Guest(clientId: $0, holder: ProviderGuestGrants.holder(clientId: $0, store: store)) }
    }

    // MARK: switches

    /// On starts the provider now; off stops it (no listener, so no token works) and ends every guest session.
    func setProviderEnabled(_ on: Bool) async {
        guard editState == .editable else { return }
        config.mcpProviderEnabled = on
        await runtime.apply()
        reload()
    }

    /// Off ends every guest session now; a guest's next send is refused while it stays off.
    func setGuestSessionsEnabled(_ on: Bool) async {
        guard editState == .editable else { return }
        config.mcpGuestSessionsEnabled = on
        await runtime.apply()
    }

    // MARK: guests

    /// Issues a token for a new guest by name. The name is its client id: lowercase letters, digits, '.', '_'
    /// and '-', up to 64 characters, and not "iris".
    func addGuest(_ raw: String) {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard editState == .editable else { return }
        guard !tokenStoreUnreadable else {
            message = "The guest token store couldn't be read. Turn Accept guests off and on to try again."
            return
        }
        guard ProviderTokenRegistry.isValidClientIdShape(name), !ProviderTokenRegistry.isReservedSpelling(name) else {
            message = "A guest's name is lowercase letters, digits, '.', '_' and '-', up to 64 characters, and not \"iris\"."
            return
        }
        guard !runtime.registry().isRegistered(clientId: name) else {
            message = "\(name) already has a token. Reissue it to replace it."
            return
        }
        issue(name)
    }

    /// Replaces the guest's token: the old one stops working at once. Its grant stays.
    func reissue(_ clientId: String) {
        guard editState == .editable, runtime.registry().isRegistered(clientId: clientId) else { return }
        issue(clientId)
    }

    private func issue(_ clientId: String) {
        do {
            issued = IssuedToken(clientId: clientId, token: try runtime.registry().issueToken(forClientId: clientId))
            message = nil
        } catch {
            message = "The token for \(clientId) could not be saved (\(MCPProviderRuntime.summary(of: error)))."
        }
        reload()
    }

    func dismissIssuedToken() { issued = nil }

    /// Revokes the guest's token, ends its session and removes the grant Iris wrote for it.
    func revoke(_ clientId: String) async {
        guard editState == .editable else { return }
        do {
            try await runtime.revoke(clientId: clientId)
            if issued?.clientId == clientId { issued = nil }
            message = nil
        } catch {
            message = "\(clientId)'s token could not be removed (\(MCPProviderRuntime.summary(of: error))). It no longer works in this run; try again."
        }
        reload()
    }

    func setRole(_ role: String, _ on: Bool, for clientId: String) {
        update(clientId) { grant in if on { grant.roles.insert(role) } else { grant.roles.remove(role) } }
    }

    func setGitHubAccount(_ on: Bool, for clientId: String) {
        update(clientId) { grant in if on { grant.accounts.insert(.irisGitHub) } else { grant.accounts.remove(.irisGitHub) } }
    }

    private func update(_ clientId: String, _ change: (inout ProviderGuestGrants.Grant) -> Void) {
        guard editState == .editable, let guest = guests.first(where: { $0.clientId == clientId }) else { return }
        var grant: ProviderGuestGrants.Grant
        switch guest.holder {
        case .registry(let current): grant = current
        case .none: grant = ProviderGuestGrants.Grant()
        case .operatorOwned, .unreadable: return
        }
        change(&grant)
        do {
            try runtime.registry().setGrant(grant, forClientId: clientId)
            message = nil
        } catch {
            message = "\(clientId)'s access could not be saved (\(Self.describe(error)))."
        }
        reload()
    }

    static func describe(_ error: Error) -> String {
        switch error as? ProviderTokenRegistry.RegistryError {
        case .accessStoreUnreadable: "the access-profile store can't be read"
        case .storeOwnsGrant: "it is mapped to a profile Iris didn't write"
        case .notRegistered: "it has no token"
        case .invalidRole: "a role name isn't valid"
        default: MCPProviderRuntime.summary(of: error)
        }
    }
}
