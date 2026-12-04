import Foundation

/// #931 B2a: what a pinned A2A peer's tasks may use, kept as an `AccessProfile` the registry generated for it
/// (`a2a-<principal>`) and mapped from `IdentityKey.a2aPeer`. A peer with no mapping is unlinked, which is deny-all:
/// B2's `BindingResolver` refuses a non-owner identity with no mapping. Like `ProviderGuestGrants`, this only ever
/// writes or removes the profile and mapping it generated; a mapping the owner pointed at another profile is left alone.
/// Only the peer-key owner actions call the writers here, and only Settings calls those (`PeerKeyOwnerOnlyTests`).
enum A2APeerGrants {
    /// The tools a peer's profile may grant, named here and nowhere else (the planner's condition 2). A new tool is
    /// never eligible until it's added to this list on purpose; `A2APeerGrantsTests` pins it. Everything a peer runs
    /// is judged first and sandboxed (B2b), and its file tools are confined to the roots below.
    static let eligibleTools: Set<String> = ["read_file", "write_file", "run_command"]

    /// `a2a-<principal>`. A principal is lowercase letters, digits and dashes, so this is always a valid profile id.
    static func generatedProfileId(principal: String) -> String? {
        guard PeerKeyRegistry.isValidPrincipal(principal) else { return nil }
        let id = "a2a-" + principal
        return AccessProfileStore.isValidProfileId(id) ? id : nil
    }

    /// One folder a peer's tasks may reach, stored as `ContainerMount`'s entry (`path` or `path:ro`).
    struct Root: Equatable, Hashable, Sendable {
        let path: String
        let readOnly: Bool
        var entry: String { readOnly ? path + ":ro" : path }

        init(path: String, readOnly: Bool) {
            self.path = path
            self.readOnly = readOnly
        }

        init?(entry: String) {
            guard let mount = try? ContainerMount(parsing: entry), mount.target == mount.source else { return nil }
            self.init(path: mount.source, readOnly: mount.readOnly)
        }
    }

    struct Grant: Equatable, Sendable {
        var tools: Set<String> = []
        var roots: [Root] = []
        var isEmpty: Bool { tools.isEmpty && roots.isEmpty }
    }

    enum State: Equatable {
        /// No mapping: the peer's tasks run nothing.
        case unlinked
        case linked(Grant)
        /// Mapped to a profile this registry didn't generate; it's edited there, not here.
        case ownerMapped(profileId: String)
        /// The mapping or the generated profile can't be read; nothing is written over it.
        case unreadable
    }

    enum Failure: Error, Equatable {
        case badPrincipal
        case ineligibleTool(String)
        case refusedRoot(path: String, reason: String)
        case ownerMapped(profileId: String)
        case unreadable
        case store(String)

        var message: String {
            switch self {
            case .badPrincipal: return "The principal must be lowercase letters, digits and dashes, at most 32 characters."
            case .ineligibleTool(let name): return "\(name) can't be granted to a peer."
            case .refusedRoot(let path, let reason): return "\(path) can't be given to a peer: \(reason)."
            case .ownerMapped(let id): return "This peer is linked to the profile \(id), which is changed there, not here."
            case .unreadable: return "The peer's access can't be read, so it wasn't changed."
            case .store(let why): return "The peer's access couldn't be changed: \(why)"
            }
        }
    }

    /// Why `path` can't be a peer's root, or nil. Every refusal the role box makes (`HomeMount.reason`: home or above,
    /// a startup folder, a credential store, a login-PATH folder, Iris's homes) applies whatever the mode, because a
    /// read-only root at `~` still hands a peer everything in it; then `JobGrant.resolve`'s own mount checks, which
    /// `FilesystemPolicy.grant(fromFsRoots:)` re-applies at every call.
    static func rootRefusal(_ path: String, readOnly: Bool, home: String = NSHomeDirectory(), paths: IrisPaths = .default,
                            release: IrisPaths? = BuildIdentity.current == .dev ? .release : nil,
                            devHome: IrisPaths? = IrisPaths.overriddenDevHome,
                            loginPath: [String] = BinaryResolver.defaultSearchDirs()) -> String? {
        guard path.hasPrefix("/") else { return "it isn't an absolute path" }
        // `:` separates a mount entry's fields and `,` its directives, so either would be read as something else.
        guard !path.contains(":"), !path.contains(",") else { return "its name holds a colon or a comma" }
        if let why = HomeMount.reason(for: path, home: home, paths: paths, release: release, devHome: devHome, loginPath: loginPath) {
            return why
        }
        let entry = Root(path: path, readOnly: readOnly).entry
        if case .failure(let why) = JobGrant.resolve(mounts: [entry], network: nil, profile: .mutating, paths: paths, home: home,
                                                    release: release ?? .release, devHome: devHome, loginPath: loginPath) {
            return why.text
        }
        return nil
    }

    static func state(principal: String, store: AccessProfileStore) -> State {
        guard let identity = IdentityKey.a2aPeer(principal: principal), let ownId = generatedProfileId(principal: principal) else {
            return .unlinked
        }
        switch store.lookupMapping(for: identity) {
        case .absent: return .unlinked
        case .unreadable: return .unreadable
        case .found(let mapped) where mapped != ownId: return .ownerMapped(profileId: mapped)
        case .found:
            guard case .found(let profile) = store.lookupProfile(id: ownId) else { return .unreadable }
            let tools: Set<String> = if case .set(let names) = profile.tools { names } else { [] }
            let roots = profile.fsRoots.compactMap(Root.init(entry:)).sorted { $0.path < $1.path }
            return .linked(Grant(tools: tools, roots: roots))
        }
    }

    /// Records `grant` as the peer's access. An empty grant unlinks the peer. Each tool and root is checked first, and
    /// nothing is written when one fails. The profile is written before the mapping, so a mapping never names a profile
    /// that isn't there yet.
    static func set(_ grant: Grant, principal: String, store: AccessProfileStore, writer: AccessProfileWriter,
                    rootRefusal: (String, Bool) -> String? = { rootRefusal($0, readOnly: $1) }) -> Result<Void, Failure> {
        guard let identity = IdentityKey.a2aPeer(principal: principal), let ownId = generatedProfileId(principal: principal) else {
            return .failure(.badPrincipal)
        }
        if let tool = grant.tools.subtracting(eligibleTools).sorted().first { return .failure(.ineligibleTool(tool)) }
        for root in grant.roots {
            if let why = rootRefusal(root.path, root.readOnly) { return .failure(.refusedRoot(path: root.path, reason: why)) }
        }
        let mapping = store.lookupMapping(for: identity)
        switch mapping {
        case .unreadable: return .failure(.unreadable)
        case .found(let mapped) where mapped != ownId: return .failure(.ownerMapped(profileId: mapped))
        case .found, .absent: break
        }
        if grant.isEmpty { return unlink(principal: principal, store: store, writer: writer) }
        let profile = AccessProfile(fsRoots: Set(grant.roots.map(\.entry)), tools: .set(grant.tools))
        do {
            try writer.writeProfile(id: ownId, profile, replacing: true)
            if case .absent = mapping { try writer.setMapping(identity, profileId: ownId, replacing: false) }
        } catch {
            return .failure(.store(String(describing: error)))
        }
        return .success(())
    }

    /// Removes the registry's own mapping and profile for the peer; a mapping the owner pointed elsewhere stays.
    static func unlink(principal: String, store: AccessProfileStore, writer: AccessProfileWriter) -> Result<Void, Failure> {
        guard let identity = IdentityKey.a2aPeer(principal: principal), let ownId = generatedProfileId(principal: principal) else {
            return .failure(.badPrincipal)
        }
        do {
            switch store.lookupMapping(for: identity) {
            case .found(let mapped) where mapped == ownId:
                try writer.removeMapping(identity)
                try writer.removeProfile(id: ownId)
            case .absent:
                try writer.removeProfile(id: ownId)
            case .found, .unreadable:
                break
            }
        } catch {
            return .failure(.store(String(describing: error)))
        }
        return .success(())
    }
}
