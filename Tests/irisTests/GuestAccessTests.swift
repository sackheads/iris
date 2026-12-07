import Testing
import Foundation
@testable import IrisKit

/// #1088 S0: Settings → Guest access. The two switches take effect at once (on starts the provider, off
/// stops it and ends every guest session), only Settings can change them, and a guest's grant (roles and
/// Iris accounts) goes to the access-profile store through the runtime's one token registry.
@MainActor
@Suite("Settings → Guest access (#1088 S0)", .serialized, .timeLimit(.minutes(1)))
struct GuestAccessTests {
    private struct Rig {
        let suite: String
        let config: ConfigManager
        let paths: IrisPaths
        let runtime: MCPProviderRuntime
        let guests: GuestSessionRegistry
        var registryBuilds: () -> Int
        func tearDown() {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            IrisDefaults.removeSuiteFile(named: suite, in: IrisDefaults.preferencesDirectory)
            try? FileManager.default.removeItem(at: paths.root)
        }
    }

    private final class Count { var value = 0 }

    private func rig() throws -> Rig {
        let suite = "iris-guest-access-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let config = ConfigManager(store: defaults, guardedSecrets: KeychainManager(serviceSuffix: ".test-\(UUID().uuidString)", inMemory: true))
        let paths = IrisPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent("iris-guest-access-\(UUID().uuidString)"))
        let tokens = KeychainManager(serviceSuffix: ".test-\(UUID().uuidString)", inMemory: true)
        let app = AppState(store: try ConversationStore.inMemory(), createIfEmpty: false, emitLaunchNotices: false)
        let guests = GuestSessionRegistry(state: app) { s, c in IrisEngine.makeGuestEngine(state: s, clientId: c, protectionEnabled: false) }
        let builds = Count()
        let runtime = MCPProviderRuntime(isEnabled: { config.mcpProviderEnabled },
                                         guestSessionsEnabled: { config.mcpGuestSessionsEnabled },
                                         makeRegistry: { builds.value += 1; return ProviderTokenRegistry(keychain: tokens, accessPaths: paths) },
                                         configuredPort: { 0 },
                                         artifactRoot: paths.root.appendingPathComponent("artifacts"),
                                         report: { _ in }, makeGuestRegistry: { guests })
        return Rig(suite: suite, config: config, paths: paths, runtime: runtime, guests: guests, registryBuilds: { builds.value })
    }

    private func model(_ r: Rig, held: Set<String> = ["reviewer", "builder"]) -> GuestAccessModel {
        GuestAccessModel(config: r.config, runtime: r.runtime, paths: r.paths, heldRoles: { held })
    }

    /// Whether anything accepts a connection on `port` at 127.0.0.1.
    private func listening(_ port: UInt16) async -> Bool {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/mcp")!, timeoutInterval: 3)
        request.httpMethod = "POST"
        request.setValue("Bearer nothing", forHTTPHeaderField: "Authorization")
        return (try? await URLSession.shared.data(for: request)) != nil
    }

    // MARK: the switches

    @Test("both switches are off on a fresh install, and only Settings' guarded write turns them on: a defaults value written behind its back does not")
    func switchesAreGuarded() {
        #expect(GuardedKey.mcpProviderEnabled.protective == "false" && GuardedKey.mcpGuestSessionsEnabled.protective == "false")
        // After the upgrade (marker set), the guarded item is the only source: an agent's `defaults write` of "true" is ignored.
        let load = GuardedSettings.load(item: .read([GuardedKey.mcpProviderEnabled.rawValue: "false", GuardedKey.mcpGuestSessionsEnabled.rawValue: "false"]),
                                        defaults: ["MCP_PROVIDER_ENABLED": "true", "MCP_GUEST_SESSIONS_ENABLED": "true"], defaultsMarker: true)
        #expect(load.values[.mcpProviderEnabled] == "false")
        #expect(load.values[.mcpGuestSessionsEnabled] == "false")
    }

    @Test("the section changes nothing while the guarded settings can't be written")
    func lockedWhenGuardedItemIsBlocked() async throws {
        let r = try rig(); defer { r.tearDown() }
        r.config.guardedState = .unreadable(errSecIO)
        let m = model(r)
        #expect(m.editState != .editable)
        await m.setProviderEnabled(true)
        await m.setGuestSessionsEnabled(true)
        #expect(!r.config.mcpProviderEnabled && !r.config.mcpGuestSessionsEnabled)
        m.addGuest("dev-1")
        #expect(m.guests.isEmpty && m.issued == nil)
        #expect(r.runtime.status == .off)
    }

    @Test("turning the provider on starts it with no restart, through the one registry Settings also uses")
    func onStartsNow() async throws {
        let r = try rig(); defer { r.tearDown() }
        let m = model(r)
        m.addGuest("dev-1")
        #expect(m.issued?.clientId == "dev-1")
        await r.runtime.start()
        #expect(r.runtime.status == .off, "off: launch starts nothing")
        await m.setProviderEnabled(true)
        guard case .running(let port) = r.runtime.status else { Issue.record("not running: \(r.runtime.status)"); return }
        #expect(await listening(port))
        #expect(r.registryBuilds() == 1, "the server and Settings share one registry")
        m.addGuest("dev-2")
        #expect(r.runtime.registry().isRegistered(clientId: "dev-2"), "a token issued while running is in the server's registry at once")
        await r.runtime.stop()
    }

    @Test("turning the provider off stops it at once and ends an open guest session; nothing listens, so no token works")
    func offCutsAnOpenSession() async throws {
        let r = try rig(); defer { r.tearDown() }
        let m = model(r)
        m.addGuest("dev-1")
        await m.setProviderEnabled(true)
        guard case .running(let port) = r.runtime.status else { Issue.record("not running: \(r.runtime.status)"); return }
        _ = try r.guests.session(for: "dev-1")
        #expect(r.guests.liveCount == 1)
        await m.setProviderEnabled(false)
        #expect(r.guests.liveCount == 0, "the open session ended")
        #expect(r.runtime.status == .off)
        #expect(r.runtime.guestSessions == nil)
        #expect(!(await listening(port)), "nothing listens")
        await m.setProviderEnabled(true)
        guard case .running = r.runtime.status else { Issue.record("on again did not start: \(r.runtime.status)"); return }
        await r.runtime.stop()
    }

    @Test("turning guest sessions off ends the open ones at once, while the provider keeps running")
    func guestSessionsOffEndsSessions() async throws {
        let r = try rig(); defer { r.tearDown() }
        let m = model(r)
        await m.setGuestSessionsEnabled(true)
        await m.setProviderEnabled(true)
        _ = try r.guests.session(for: "dev-1")
        await m.setGuestSessionsEnabled(false)
        #expect(r.guests.liveCount == 0)
        guard case .running = r.runtime.status else { Issue.record("the provider stopped: \(r.runtime.status)"); return }
        await r.runtime.stop()
    }

    /// A loopback port nothing listens on right now.
    private func freePort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0); defer { close(fd) }
        var addr = sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET), sin_port: 0,
                               sin_addr: in_addr(s_addr: inet_addr("127.0.0.1")), sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) == 0 && getsockname(fd, $0, &len) == 0 } }
        try #require(bound)
        return UInt16(bigEndian: addr.sin_port)
    }

    @Test("a switch turned off while the provider binds never serves: no server is kept and the port is closed (dev-1's review)")
    func offDuringBindNeverServes() async throws {
        let calls = Count()
        let port = try freePort()
        let tokens = KeychainManager(serviceSuffix: ".test-\(UUID().uuidString)", inMemory: true)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("iris-guest-access-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        // On for start()'s first check, off by the time the bind returns.
        let runtime = MCPProviderRuntime(isEnabled: { calls.value += 1; return calls.value == 1 }, guestSessionsEnabled: { false },
                                         makeRegistry: { ProviderTokenRegistry(keychain: tokens, accessPaths: IrisPaths(root: root)) },
                                         configuredPort: { port }, artifactRoot: root.appendingPathComponent("a"),
                                         report: { _ in }, makeGuestRegistry: { nil })
        await runtime.start()
        #expect(calls.value >= 2, "the switch was read again after the bind")
        #expect(runtime.status == .off)
        #expect(runtime.serverGuestDriver == nil && runtime.guestSessions == nil, "no server is kept")
        #expect(!(await listening(port)), "the bound port was closed")
    }

    @Test("a registry whose Keychain load failed is rebuilt by a start, never by a Settings read (dev-1's review)")
    func registryRetriesOnlyOnStart() async throws {
        let builds = Count()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("iris-guest-access-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = MCPProviderRuntime(isEnabled: { true }, guestSessionsEnabled: { false },
                                         makeRegistry: {
                                             builds.value += 1
                                             let keychain = KeychainManager(serviceSuffix: ".test-\(UUID().uuidString)", inMemory: true)
                                             if builds.value == 1 { keychain.simulateReadFailure(errSecInteractionNotAllowed) }
                                             return ProviderTokenRegistry(keychain: keychain, accessPaths: IrisPaths(root: root))
                                         },
                                         configuredPort: { 0 }, artifactRoot: root.appendingPathComponent("a"),
                                         report: { _ in }, makeGuestRegistry: { nil })
        #expect(runtime.registry().keychainLoadError != nil)
        _ = runtime.registry(); _ = runtime.registry()
        #expect(builds.value == 1, "a read after a failed load doesn't ask the Keychain again")
        await runtime.start()
        #expect(builds.value == 2, "a start retries it")
        guard case .running = runtime.status else { Issue.record("not running: \(runtime.status)"); return }
        #expect(runtime.registry().keychainLoadError == nil)
        await runtime.stop()
    }

    // MARK: guests and their grants

    @Test("adding a guest issues a token shown once; a bad or taken name is refused; reissue replaces the token")
    func addAndReissue() throws {
        let r = try rig(); defer { r.tearDown() }
        let m = model(r)
        m.addGuest("Dev 1")
        #expect(m.message != nil && m.guests.isEmpty)
        m.addGuest("iris")
        #expect(m.message != nil && m.guests.isEmpty)
        m.addGuest(" dev-1 ")
        let first = try #require(m.issued)
        #expect(first.clientId == "dev-1")
        #expect(r.runtime.registry().clientId(forToken: first.token) == "dev-1")
        #expect(m.guests.map(\.clientId) == ["dev-1"])
        m.addGuest("dev-1")
        #expect(m.message?.contains("already has a token") == true)
        m.dismissIssuedToken()
        #expect(m.issued == nil)
        m.reissue("dev-1")
        let second = try #require(m.issued)
        #expect(second.token != first.token)
        #expect(r.runtime.registry().clientId(forToken: first.token) == nil, "the old token stops working")
    }

    @Test("ticking roles and Iris's GitHub account writes the guest's grant to the store; unticking narrows it")
    func grantsGoToTheStore() throws {
        let r = try rig(); defer { r.tearDown() }
        let m = model(r)
        m.addGuest("dev-1")
        let guest = try #require(m.guests.first)
        #expect(guest.holder == .none)
        #expect(m.roleChoices(for: guest) == ["builder", "reviewer"])
        m.setRole("reviewer", true, for: "dev-1")
        m.setGitHubAccount(true, for: "dev-1")
        let store = AccessProfileStore(paths: r.paths)
        let identity = try #require(IdentityKey.providerGuest(clientId: "dev-1"))
        guard case .found(let profile) = store.lookupMappedProfile(for: identity) else { Issue.record("nothing stored"); return }
        #expect(profile == AccessProfile(credentials: [.irisGitHub], peerRoles: ["reviewer"]), "roles and the account, and nothing else")
        #expect(r.runtime.registry().guestRoles(forClientId: "dev-1") == ["reviewer"])
        m.setRole("reviewer", false, for: "dev-1")
        m.setGitHubAccount(false, for: "dev-1")
        #expect(r.runtime.registry().guestRoles(forClientId: "dev-1").isEmpty)
        if case .found = store.lookupMapping(for: identity) { Issue.record("an empty grant left a mapping") }
    }

    @Test("a role the grant names stays offered after its session gives it up, so it can be unticked")
    func grantedRoleStaysOffered() throws {
        let r = try rig(); defer { r.tearDown() }
        let m = model(r, held: ["reviewer"])
        m.addGuest("dev-1")
        m.setRole("reviewer", true, for: "dev-1")
        let later = model(r, held: [])
        #expect(later.roleChoices(for: try #require(later.guests.first)) == ["reviewer"])
    }

    @Test("a guest mapped to a profile Iris didn't write is shown, never changed")
    func operatorMappingIsReadOnly() throws {
        let r = try rig(); defer { r.tearDown() }
        let m = model(r)
        m.addGuest("dev-1")
        let writer = AccessProfileWriter(paths: r.paths)
        try writer.writeProfile(id: "ops", AccessProfile(peerRoles: ["auditor"]), replacing: true)
        try writer.setMapping(try #require(IdentityKey.providerGuest(clientId: "dev-1")), profileId: "ops", replacing: true)
        m.reload()
        let guest = try #require(m.guests.first)
        #expect(guest.holder == .operatorOwned(profileId: "ops", ProviderGuestGrants.Grant(roles: ["auditor"])))
        let bytes = try Data(contentsOf: r.paths.profilesDir.appendingPathComponent("ops.json"))
        m.setRole("reviewer", true, for: "dev-1")
        m.setGitHubAccount(true, for: "dev-1")
        #expect(try Data(contentsOf: r.paths.profilesDir.appendingPathComponent("ops.json")) == bytes)
        #expect(m.message == nil, "the row offers no change, so the model attempts none (the registry would refuse it too)")
        #expect(r.runtime.registry().guestRoles(forClientId: "dev-1") == ["auditor"])
    }

    @Test("revoking a guest removes its token and the grant Iris wrote, and ends its session when the provider runs")
    func revokeRemovesEverything() async throws {
        let r = try rig(); defer { r.tearDown() }
        let m = model(r)
        m.addGuest("dev-1")
        let token = try #require(m.issued?.token)
        m.setRole("reviewer", true, for: "dev-1")
        await m.setProviderEnabled(true)
        _ = try r.guests.session(for: "dev-1")
        await m.revoke("dev-1")
        #expect(r.guests.liveCount == 0)
        #expect(m.guests.isEmpty && m.issued == nil)
        #expect(r.runtime.registry().clientId(forToken: token) == nil)
        let identity = try #require(IdentityKey.providerGuest(clientId: "dev-1"))
        if case .found = AccessProfileStore(paths: r.paths).lookupMapping(for: identity) { Issue.record("the grant outlived the revoke") }
        await r.runtime.stop()
        // With the provider off, revoke goes through the registry alone.
        m.addGuest("dev-2")
        await m.revoke("dev-2")
        #expect(!r.runtime.registry().isRegistered(clientId: "dev-2"))
    }
}
