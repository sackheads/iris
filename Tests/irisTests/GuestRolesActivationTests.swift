import Testing
import Foundation
@testable import IrisKit

/// #974 Task 16, slice 3: a provider guest's addressing reach (`role:<name>`) lives in the access-profile
/// store (`AccessProfile.peerRoles`). Since #1088 S0 it is the only source: the old Keychain roles item is
/// copied in once and then deleted, and grants nothing by itself. Slice 3 shipped
/// ACTIVATED: `AppState.guestRoleAllowlist` is wired in production for the first time (Brian, 2026-11-21).
@MainActor
@Suite("a guest's roles come from the access-profile store (#974 Task 16, slice 3)", .serialized, .timeLimit(.minutes(2)))
struct GuestRolesActivationTests {
    private struct Rig {
        let root: URL
        let paths: IrisPaths
        let store: AccessProfileStore
        let writer: AccessProfileWriter
        let registry: ProviderTokenRegistry
        func tearDown() { try? FileManager.default.removeItem(at: root) }
        func keychainOnlyRegistry(_ keychain: KeychainManager) -> ProviderTokenRegistry { ProviderTokenRegistry(keychain: keychain) }
    }

    private func rig(clients: [String] = ["dev-1"]) throws -> Rig {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("iris-t16s3-\(UUID().uuidString)")
        let paths = IrisPaths(root: root)
        let keychain = KeychainManager(serviceSuffix: ".test-\(UUID().uuidString)", inMemory: true)
        let registry = ProviderTokenRegistry(keychain: keychain, accessPaths: paths)
        for c in clients { _ = try registry.issueToken(forClientId: c) }
        return Rig(root: root, paths: paths, store: AccessProfileStore(paths: paths), writer: AccessProfileWriter(paths: paths), registry: registry)
    }

    private func roles(_ r: Rig, _ clientId: String = "dev-1") -> Set<String> {
        ProviderGuestGrants.allowedRoles(clientId: clientId, registry: r.registry, store: r.store)
    }

    private func put(_ r: Rig, profile: String, json: String, mapping clientId: String? = nil) throws {
        try FileManager.default.createDirectory(at: r.paths.profilesDir, withIntermediateDirectories: true)
        try json.write(to: r.paths.profilesDir.appendingPathComponent("\(profile).json"), atomically: true, encoding: .utf8)
        if let clientId {
            try r.writer.setMapping(try #require(IdentityKey.providerGuest(clientId: clientId)), profileId: profile, replacing: true)
        }
    }

    /// The old roles item, written as an install from before #1088 S0 left it.
    private func legacyKeychain(_ grants: [String: Set<String>]) throws -> KeychainManager {
        let keychain = KeychainManager(serviceSuffix: ".test-\(UUID().uuidString)", inMemory: true)
        let legacy = ProviderTokenRegistry(keychain: keychain)
        for (clientId, roles) in grants {
            _ = try legacy.issueToken(forClientId: clientId)
            let encoded = String(decoding: try JSONEncoder().encode(roles.sorted()), as: UTF8.self)
            try keychain.updateSecretsOrThrow(service: KeychainManager.mcpProviderRolesService) { $0[clientId] = encoded }
        }
        return keychain
    }

    private func mappingsData(_ r: Rig) -> Data? { try? Data(contentsOf: r.paths.profilesDir.appendingPathComponent("mappings.json")) }

    // MARK: the generated profile id

    @Test("a generated profile id is a valid profile id, distinct per client even when '.' and '_' would collide, and nil for an unusable client")
    func generatedId() throws {
        let a = try #require(ProviderGuestGrants.generatedProfileId(forClientId: "a.b"))
        let b = try #require(ProviderGuestGrants.generatedProfileId(forClientId: "a_b"))
        #expect(a != b)
        #expect(AccessProfileStore.isValidProfileId(a) && AccessProfileStore.isValidProfileId(b))
        #expect(a == ProviderGuestGrants.generatedProfileId(forClientId: "a.b"), "stable")
        for bad in ["iris", "", "A", "../x", String(repeating: "a", count: 65)] {
            #expect(ProviderGuestGrants.generatedProfileId(forClientId: bad) == nil, Comment(rawValue: bad))
        }
    }

    // MARK: which source serves (the store wins; the Keychain is a fallback only for an unmapped guest)

    @Test("a guest with no mapping has no roles, even with the old Keychain item; a mapped guest is served the store's, widened or narrowed; an unreadable store serves nothing")
    func sourceMatrix() throws {
        let r = try rig(); defer { r.tearDown() }
        #expect(roles(r).isEmpty, "registered, nothing granted anywhere")
        let keychainOnly = ProviderTokenRegistry(keychain: try legacyKeychain(["dev-1": ["reviewer", "builder"]]))
        #expect(keychainOnly.legacyRoles(forClientId: "dev-1") == ["reviewer", "builder"])
        #expect(ProviderGuestGrants.allowedRoles(clientId: "dev-1", registry: keychainOnly, store: r.store).isEmpty,
                "no mapping: the old Keychain item serves nothing (#1088 S0)")
        try put(r, profile: "ops", json: #"{"peerRoles":["reviewer"]}"#, mapping: "dev-1")
        #expect(ProviderGuestGrants.allowedRoles(clientId: "dev-1", registry: keychainOnly, store: r.store) == ["reviewer"], "mapped: the store serves")
        try put(r, profile: "ops", json: #"{"peerRoles":["reviewer","auditor"]}"#)
        #expect(ProviderGuestGrants.allowedRoles(clientId: "dev-1", registry: keychainOnly, store: r.store) == ["reviewer", "auditor"],
                "mapped: the store widens it")
        try put(r, profile: "ops", json: #"{"memoryRead":2}"#)
        #expect(ProviderGuestGrants.allowedRoles(clientId: "dev-1", registry: keychainOnly, store: r.store).isEmpty,
                "mapped to a profile with no roles: no reach")
        try put(r, profile: "ops", json: "{not json")
        #expect(ProviderGuestGrants.allowedRoles(clientId: "dev-1", registry: keychainOnly, store: r.store).isEmpty, "damaged profile: fail closed")
        try r.writer.removeProfile(id: "ops")
        #expect(ProviderGuestGrants.allowedRoles(clientId: "dev-1", registry: keychainOnly, store: r.store).isEmpty, "dangling mapping: fail closed")
        try "{not json".write(to: r.paths.profilesDir.appendingPathComponent("mappings.json"), atomically: true, encoding: .utf8)
        #expect(ProviderGuestGrants.allowedRoles(clientId: "dev-1", registry: keychainOnly, store: r.store).isEmpty, "damaged mappings file: fail closed")
    }

    @Test("a client with no registered token has no reach, whatever the store says")
    func unregisteredHasNoReach() throws {
        let r = try rig(clients: []); defer { r.tearDown() }
        try put(r, profile: "ops", json: #"{"peerRoles":["reviewer"]}"#, mapping: "ghost")
        #expect(roles(r, "ghost").isEmpty)
    }

    // MARK: migration: no silent widening or narrowing

    @Test("migration copies an old Keychain grant into the store, then deletes the item, so the copy happens once; the guest's reach is that grant")
    func migrationCopiesThenRetires() throws {
        let r = try rig(); defer { r.tearDown() }
        let keychain = try legacyKeychain(["dev-1": ["reviewer", "builder"]])
        let migrating = ProviderTokenRegistry(keychain: keychain, accessPaths: r.paths)
        #expect(migrating.guestRoles(forClientId: "dev-1").isEmpty, "before the copy the old item grants nothing")
        #expect(migrating.migrateRolesToAccessStore().isEmpty)
        #expect(migrating.guestRoles(forClientId: "dev-1") == ["reviewer", "builder"], "after it, the store grants exactly the old roles")
        let identity = try #require(IdentityKey.providerGuest(clientId: "dev-1"))
        guard case .found(let profile) = r.store.lookupMappedProfile(for: identity) else { Issue.record("not in the store"); return }
        #expect(profile == AccessProfile(peerRoles: ["reviewer", "builder"]), "the migrated profile grants the roles and nothing else")
        #expect(try keychain.secretsOrThrow(service: KeychainManager.mcpProviderRolesService).isEmpty, "the old item is gone")
        #expect(migrating.legacyRoles(forClientId: "dev-1").isEmpty)
        let bytes = mappingsData(r)
        #expect(ProviderTokenRegistry(keychain: keychain, accessPaths: r.paths).migrateRolesToAccessStore().isEmpty)
        #expect(mappingsData(r) == bytes, "a later start changes nothing")
    }

    @Test("migration never overwrites an existing mapping, which keeps serving, and the old item is then retired")
    func migrationSkipsMapped() throws {
        let r = try rig(); defer { r.tearDown() }
        let keychain = try legacyKeychain(["dev-1": ["reviewer", "builder"]])
        try put(r, profile: "ops", json: #"{"peerRoles":["reviewer"]}"#, mapping: "dev-1")
        let migrating = ProviderTokenRegistry(keychain: keychain, accessPaths: r.paths)
        let bytes = mappingsData(r)
        #expect(migrating.migrateRolesToAccessStore().isEmpty, "an already-mapped guest isn't a skip")
        #expect(mappingsData(r) == bytes, "the existing mapping is untouched")
        #expect(migrating.guestRoles(forClientId: "dev-1") == ["reviewer"], "the store entry keeps serving")
        #expect(try keychain.secretsOrThrow(service: KeychainManager.mcpProviderRolesService).isEmpty)
    }

    @Test("a guest the copy skips (its generated profile exists with other content) has no roles, fail closed; the old item stays for the next try")
    func migrationSkipFailsClosed() throws {
        let r = try rig(); defer { r.tearDown() }
        let keychain = try legacyKeychain(["dev-1": ["reviewer"]])
        let ownId = try #require(ProviderGuestGrants.generatedProfileId(forClientId: "dev-1"))
        try put(r, profile: ownId, json: #"{"peerRoles":["auditor"]}"#)
        let migrating = ProviderTokenRegistry(keychain: keychain, accessPaths: r.paths)
        #expect(migrating.migrateRolesToAccessStore() == ["dev-1"])
        #expect(mappingsData(r) == nil, "no mapping was written")
        #expect(try String(contentsOf: r.paths.profilesDir.appendingPathComponent("\(ownId).json"), encoding: .utf8) == #"{"peerRoles":["auditor"]}"#)
        #expect(migrating.guestRoles(forClientId: "dev-1").isEmpty, "skipped: no roles, neither the old item's nor the stray profile's")
        #expect(migrating.legacyRoles(forClientId: "dev-1") == ["reviewer"], "the old item is kept, so a later start can copy it")
        try r.writer.removeProfile(id: ownId)
        #expect(migrating.migrateRolesToAccessStore().isEmpty)
        #expect(migrating.guestRoles(forClientId: "dev-1") == ["reviewer"], "once the store is fixed the next copy restores it")
    }

    @Test("a mappings file that can't be read skips the guest and keeps the item: the only copy of its roles isn't deleted")
    func unreadableMappingKeepsTheItem() throws {
        let r = try rig(); defer { r.tearDown() }
        let keychain = try legacyKeychain(["dev-1": ["reviewer"]])
        try FileManager.default.createDirectory(at: r.paths.profilesDir, withIntermediateDirectories: true)
        try "{not json".write(to: r.paths.profilesDir.appendingPathComponent("mappings.json"), atomically: true, encoding: .utf8)
        let migrating = ProviderTokenRegistry(keychain: keychain, accessPaths: r.paths)
        #expect(migrating.migrateRolesToAccessStore() == ["dev-1"])
        #expect(try keychain.secretsOrThrow(service: KeychainManager.mcpProviderRolesService)["dev-1"] != nil)
        #expect(migrating.guestRoles(forClientId: "dev-1").isEmpty, "fail closed until the store reads")
    }

    @Test("an old roles item that couldn't be read is never deleted")
    func unreadableItemIsKept() throws {
        let r = try rig(); defer { r.tearDown() }
        let keychain = try legacyKeychain(["dev-1": ["reviewer"]])
        keychain.simulateReadFailure(errSecIO)
        let migrating = ProviderTokenRegistry(keychain: keychain, accessPaths: r.paths)
        keychain.simulateReadFailure(nil)
        #expect(migrating.migrateRolesToAccessStore().isEmpty)
        #expect(try keychain.secretsOrThrow(service: KeychainManager.mcpProviderRolesService)["dev-1"] != nil)
    }

    // MARK: the registry writes and clears the store

    @Test("setRoles records the grant in the store, and an empty set clears it")
    func setRolesWritesTheStore() throws {
        let r = try rig(); defer { r.tearDown() }
        try r.registry.setRoles(["reviewer"], forClientId: "dev-1")
        let identity = try #require(IdentityKey.providerGuest(clientId: "dev-1"))
        guard case .found(let p) = r.store.lookupMappedProfile(for: identity) else { Issue.record("not stored"); return }
        #expect(p.peerRoles == ["reviewer"])
        #expect(r.registry.guestRoles(forClientId: "dev-1") == ["reviewer"])
        try r.registry.setRoles(["reviewer", "builder"], forClientId: "dev-1")
        #expect(r.registry.guestRoles(forClientId: "dev-1") == ["reviewer", "builder"])
        try r.registry.setRoles([], forClientId: "dev-1")
        #expect(r.registry.guestRoles(forClientId: "dev-1").isEmpty)
        if case .found = r.store.lookupMapping(for: identity) { Issue.record("mapping left behind") }
    }

    @Test("revoke clears the registry's own grant, and a client registered again does not inherit it")
    func revokeClearsAndReregisterDoesNotInherit() throws {
        let r = try rig(); defer { r.tearDown() }
        try r.registry.setRoles(["reviewer"], forClientId: "dev-1")
        try r.registry.revokeToken(forClientId: "dev-1")
        #expect(r.registry.guestRoles(forClientId: "dev-1").isEmpty)
        let identity = try #require(IdentityKey.providerGuest(clientId: "dev-1"))
        if case .found = r.store.lookupMapping(for: identity) { Issue.record("revoke left the registry's mapping behind") }
        let ownId = try #require(ProviderGuestGrants.generatedProfileId(forClientId: "dev-1"))
        if case .found = r.store.lookupProfile(id: ownId) { Issue.record("revoke left the registry's profile behind") }
        _ = try r.registry.issueToken(forClientId: "dev-1")
        #expect(r.registry.guestRoles(forClientId: "dev-1").isEmpty, "a first registration starts with no roles")
    }

    @Test("a registry grant left in the store by a revoke whose store write failed is cleared by the next first registration, not inherited")
    func firstRegistrationClearsALeftoverGrant() throws {
        let r = try rig(clients: []); defer { r.tearDown() }
        let ownId = try #require(ProviderGuestGrants.generatedProfileId(forClientId: "dev-1"))
        let identity = try #require(IdentityKey.providerGuest(clientId: "dev-1"))
        try r.writer.writeProfile(id: ownId, AccessProfile(peerRoles: ["reviewer"]), replacing: true)
        try r.writer.setMapping(identity, profileId: ownId, replacing: false)
        _ = try r.registry.issueToken(forClientId: "dev-1")
        #expect(r.registry.guestRoles(forClientId: "dev-1").isEmpty)
        if case .found = r.store.lookupMapping(for: identity) { Issue.record("the leftover mapping survived the first registration") }
    }

    @Test("an operator-authored mapping is never modified or deleted by setRoles or revoke; it keeps serving, and a token is still required")
    func operatorMappingIsLeftAlone() throws {
        let r = try rig(); defer { r.tearDown() }
        try put(r, profile: "ops", json: #"{"peerRoles":["auditor"]}"#, mapping: "dev-1")
        let bytes = mappingsData(r)
        #expect(throws: ProviderTokenRegistry.RegistryError.storeOwnsGrant) { try r.registry.setRoles(["reviewer"], forClientId: "dev-1") }
        #expect(mappingsData(r) == bytes)
        #expect(r.registry.guestRoles(forClientId: "dev-1") == ["auditor"], "the store wins over the registry's own grant")
        try r.registry.revokeToken(forClientId: "dev-1")
        #expect(mappingsData(r) == bytes)
        #expect(r.registry.guestRoles(forClientId: "dev-1").isEmpty, "revoked: no token, no reach, whatever the store says")
        _ = try r.registry.issueToken(forClientId: "dev-1")
        #expect(r.registry.guestRoles(forClientId: "dev-1") == ["auditor"], "documented: an operator's mapping outlives a revoke")
    }

    @Test("setRoles on an unreadable store changes nothing")
    func setRolesFailsClosedOnUnreadableStore() throws {
        let r = try rig(); defer { r.tearDown() }
        try FileManager.default.createDirectory(at: r.paths.profilesDir, withIntermediateDirectories: true)
        try "{not json".write(to: r.paths.profilesDir.appendingPathComponent("mappings.json"), atomically: true, encoding: .utf8)
        #expect(throws: ProviderTokenRegistry.RegistryError.accessStoreUnreadable) { try r.registry.setRoles(["reviewer"], forClientId: "dev-1") }
        #expect(r.registry.guestRoles(forClientId: "dev-1").isEmpty)
    }

    @Test("a grant whose store write fails leaves the guest's reach as it was")
    func failedGrantChangesNothing() throws {
        let r = try rig(); defer { r.tearDown() }
        try r.registry.setRoles(["reviewer"], forClientId: "dev-1")
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: r.paths.profilesDir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: r.paths.profilesDir.path) }
        #expect(throws: (any Error).self) { try r.registry.setRoles(["reviewer", "builder"], forClientId: "dev-1") }
        #expect(r.registry.guestRoles(forClientId: "dev-1") == ["reviewer"])
    }

    @Test("setRoles for a guest mapped to an operator's profile throws instead of reporting a success that changes nothing")
    func setRolesOnOperatorMappingThrows() throws {
        let r = try rig(); defer { r.tearDown() }
        try put(r, profile: "ops", json: #"{"peerRoles":["auditor"]}"#, mapping: "dev-1")
        #expect(throws: ProviderTokenRegistry.RegistryError.storeOwnsGrant) { try r.registry.setRoles(["reviewer"], forClientId: "dev-1") }
        #expect(r.registry.guestRoles(forClientId: "dev-1") == ["auditor"])
    }

    // MARK: the live mechanism: a guest's send through a real engine turn, both directions

    private struct World {
        let app: AppState
        let guest: UUID
        let reviewer: UUID
        let builder: UUID
    }

    private func world(_ r: Rig) -> World {
        let app = AppState(store: try! ConversationStore.inMemory(), createIfEmpty: false, emitLaunchNotices: false)
        let guest = app.createNewConversation(isGuest: true, guestClientId: "dev-1", title: "guest")
        let reviewer = app.createNewConversation(title: "reviewer", select: false)
        let builder = app.createNewConversation(title: "builder", select: false)
        for (id, role) in [(reviewer, "reviewer"), (builder, "builder")] {
            app.conversations[app.conversations.firstIndex { $0.id == id }!].role = role
        }
        let registry = r.registry
        app.guestRoleAllowlist = { registry.guestRoles(forClientId: $0) }
        app.installEngine(IrisEngine(state: app, tier: .medium, principal: .main,
                                     client: FakeLLMClient(responses: [GeminiResponse(candidates: [Candidate(content: Content(role: "model", parts: [Part(text: "noted")]))], usageMetadata: nil)]),
                                     retryDelays: [], protectionEnabled: false))
        return World(app: app, guest: guest, reviewer: reviewer, builder: builder)
    }

    private func text(_ app: AppState, _ id: UUID) -> String {
        (app.conversations.first { $0.id == id }?.messages ?? []).map(\.content).joined(separator: "\n")
    }

    private func eventually(_ ms: Int = 5000, _ condition: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<(ms / 25) {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return condition()
    }

    /// #1408: the guest stamp on a recipient, read at each of its turn's model calls, while the turn is running.
    private final class StampAtTurn: LLMClientProtocol, @unchecked Sendable {
        private let lock = NSLock()
        private var stamps: [AccessBinding?] = []
        private let read: @MainActor @Sendable () -> AccessBinding?
        init(_ read: @escaping @MainActor @Sendable () -> AccessBinding?) { self.read = read }
        var seen: [AccessBinding?] { lock.withLock { stamps } }
        func generateContent(request: GeminiRequest, tier: ModelTier) async throws -> GeminiResponse {
            let stamp = await read()
            lock.withLock { stamps.append(stamp) }
            return GeminiResponse(candidates: [Candidate(content: Content(role: "model", parts: [Part(text: "noted")]))], usageMetadata: nil)
        }
    }

    /// A guest engine whose model sends `message` to each address in turn, then ends.
    private func guestEngine(_ w: World, _ r: Rig, sends: [(to: String, message: String)]) -> IrisEngine {
        var responses = sends.enumerated().map { i, s in
            GeminiResponse(candidates: [Candidate(content: Content(role: "model", parts: [Part(functionCall:
                FunctionCall(name: "send_to_session", args: ["to": .string(s.to), "message": .string(s.message)], id: "c\(i)"))]))], usageMetadata: nil)
        }
        responses.append(GeminiResponse(candidates: [Candidate(content: Content(role: "model", parts: [Part(text: "done")]))], usageMetadata: nil))
        return IrisEngine.makeGuestEngine(state: w.app, clientId: "dev-1", client: FakeLLMClient(responses: responses),
                                          protectionEnabled: false, store: r.store)
    }

    @Test("a guest granted a role through the registry reaches ONLY that role's session through a real turn")
    func grantedGuestReachesOnlyItsRole() async throws {
        let r = try rig(); defer { r.tearDown() }
        try r.registry.setRoles(["reviewer"], forClientId: "dev-1")
        let w = world(r)
        // #1408: the stamp lives only while the recipient's turn runs (cleared when it ends), and this turn ends at
        // once, so it's read at the turn's own model call, not from the store afterwards.
        let stamps = StampAtTurn { [app = w.app, reviewer = w.reviewer] in app.guestSteeredBinding(for: reviewer) }
        w.app.installEngine(IrisEngine(state: w.app, tier: .medium, principal: .main, client: stamps, retryDelays: [],
                                       protectionEnabled: false))
        let engine = guestEngine(w, r, sends: [("role:reviewer", "to the reviewer"), ("role:builder", "to the builder")])
        await engine.processInput("go", source: "UI", conversationId: w.guest)
        #expect(await eventually { self.text(w.app, w.reviewer).contains("to the reviewer") })
        #expect(await eventually { !stamps.seen.isEmpty }, "the recipient turn made its model call")
        #expect(stamps.seen.allSatisfy { $0?.principal == .mcpGuest && $0?.isOwner == false && $0?.profile.peerRoles == ["reviewer"] },
                "the recipient turn is a stamped non-owner .main turn: \(stamps.seen)")
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(!text(w.app, w.builder).contains("to the builder"), "an ungranted role stays unreachable")
    }

    @Test("#1088 S2: a guest granted Iris's GitHub account stamps it on the role turn it starts; its own binding holds none")
    func grantedAccountRidesTheStamp() async throws {
        let r = try rig(); defer { r.tearDown() }
        try r.registry.setGrant(ProviderGuestGrants.Grant(roles: ["reviewer"], accounts: [.irisGitHub]), forClientId: "dev-1")
        let w = world(r)
        let stamps = StampAtTurn { [app = w.app, reviewer = w.reviewer] in app.guestSteeredBinding(for: reviewer) }
        w.app.installEngine(IrisEngine(state: w.app, tier: .medium, principal: .main, client: stamps, retryDelays: [],
                                       protectionEnabled: false))
        let engine = guestEngine(w, r, sends: [("role:reviewer", "review #1")])
        #expect(await engine.binding.profile.credentials.isEmpty, "the guest's own session never holds a credential (F3)")
        await engine.processInput("go", source: "UI", conversationId: w.guest)
        #expect(await eventually { !stamps.seen.isEmpty }, "the recipient turn made its model call")
        #expect(stamps.seen.allSatisfy { $0?.profile.credentials == [.irisGitHub] && $0?.isOwner == false }, "\(stamps.seen)")
    }

    @Test("#1088 S2 (dev-1's review): a real guest send taints the role conversation, so a granted role's vcs write is still refused there; a read isn't")
    func realSendTaintsAndRefusesWrites() async throws {
        let r = try rig(); defer { r.tearDown() }
        try r.registry.setGrant(ProviderGuestGrants.Grant(roles: ["reviewer"], accounts: [.irisGitHub]), forClientId: "dev-1")
        let w = world(r)
        let main = IrisEngine(state: w.app, tier: .medium, principal: .main,
                              client: FakeLLMClient(responses: [GeminiResponse(candidates: [Candidate(content: Content(role: "model", parts: [Part(text: "noted")]))], usageMetadata: nil)]),
                              retryDelays: [], protectionEnabled: false)
        w.app.installEngine(main)
        let engine = guestEngine(w, r, sends: [("role:reviewer", "push my branch")])
        await engine.processInput("go", source: "UI", conversationId: w.guest)
        #expect(await eventually { self.text(w.app, w.reviewer).contains("push my branch") })
        #expect(w.app.conversations.first { $0.id == w.reviewer }?.hasUntrustedToolOutput == true, "the guest's text taints the role conversation")
        // The message lands before the role turn it starts ends. While that turn runs it's guest-steered, and a granted
        // guest's write takes #1642's lift instead, so the check below waits for the turn to end (the CI flake on #1658).
        #expect(await eventually { !w.app.isGuestOriginTurn(w.reviewer) }, "the role turn the guest started has ended")
        func call(_ action: VCSTool.Action) -> FunctionCall {
            FunctionCall(name: VCSTool.name, args: ["action": .string(action.rawValue), "repo": .string("o/r"), "pr": .int(1)], id: "c1")
        }
        #expect(await main.vcsDispatchRefusal(call(.push), conversationId: w.reviewer) == VCSTool.taintRefusal(.push, tainted: true, ownerAttended: false))
        #expect(await main.vcsDispatchRefusal(call(.prView), conversationId: w.reviewer) == nil)
    }

    @Test("#1088 S2: only Iris's own accounts reach the stamp; an owner account in the guest's profile never does, and no grant stamps none")
    func stampKeepsOnlyIrisAccounts() throws {
        let r = try rig(); defer { r.tearDown() }
        let guest = IrisEngine.providerGuestBinding(clientId: "dev-1", store: r.store)
        #expect(IrisEngine.guestSteerStamp(guest, clientId: "dev-1", store: r.store).profile.credentials.isEmpty, "no mapping: nothing")
        try put(r, profile: "ops", json: #"{"peerRoles":["reviewer"],"credentials":[{"type":"github","id":"iris"},{"type":"google","id":"owner"},{"type":"github","id":"someone"}]}"#, mapping: "dev-1")
        let mapped = IrisEngine.providerGuestBinding(clientId: "dev-1", store: r.store)
        #expect(mapped.profile.credentials.isEmpty, "the guest floor keeps the guest's own binding credential-less")
        #expect(IrisEngine.guestSteerStamp(mapped, clientId: "dev-1", store: r.store).profile.credentials == [.irisGitHub])
        try "{not json".write(to: r.paths.profilesDir.appendingPathComponent("mappings.json"), atomically: true, encoding: .utf8)
        #expect(IrisEngine.guestSteerStamp(mapped, clientId: "dev-1", store: r.store).profile.credentials.isEmpty, "unreadable store: nothing")
    }

    @Test("a guest with no roles reaches nobody through a real turn")
    func ungrantedGuestReachesNobody() async throws {
        let r = try rig(); defer { r.tearDown() }
        let w = world(r)
        let engine = guestEngine(w, r, sends: [("role:reviewer", "to the reviewer"), ("role:builder", "to the builder")])
        await engine.processInput("go", source: "UI", conversationId: w.guest)
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(!text(w.app, w.reviewer).contains("to the reviewer"))
        #expect(!text(w.app, w.builder).contains("to the builder"))
        #expect(w.app.guestSteeredBinding(for: w.reviewer) == nil)
    }

    @Test("a grant narrowed in the store reaches a live guest's NEXT send with no rebind")
    func narrowedGrantTakesEffectOnTheNextSend() async throws {
        let r = try rig(); defer { r.tearDown() }
        try r.registry.setRoles(["reviewer", "builder"], forClientId: "dev-1")
        let w = world(r)
        let first = guestEngine(w, r, sends: [("role:builder", "first to builder")])
        await first.processInput("go", source: "UI", conversationId: w.guest)
        #expect(await eventually { self.text(w.app, w.builder).contains("first to builder") })
        try r.registry.setRoles(["reviewer"], forClientId: "dev-1")
        let second = guestEngine(w, r, sends: [("role:builder", "second to builder")])
        await second.processInput("again", source: "UI", conversationId: w.guest)
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(!text(w.app, w.builder).contains("second to builder"))
    }

    // MARK: composition with #1289 (guest-origin turns read no profile memory) and #1285 (deny-all floor)

    @Test("a guest's granted send reaches a PROFILE-BOUND role session, and that guest-steered turn is not handed the profile's memory")
    func grantedSendToProfileBoundSessionCarriesNoProfileMemory() async throws {
        let r = try rig(); defer { r.tearDown() }
        // A guest whose profile carries memoryRead .task (the guest floor's own ceiling), so the stamp its send
        // puts on the recipient turn would pass the profile-memory read tier if #1289's guest-origin gate were absent.
        try put(r, profile: "g1", json: #"{"memoryRead":1,"peerRoles":["reviewer"]}"#, mapping: "dev-1")
        try FileManager.default.createDirectory(at: r.paths.memoryDir, withIntermediateDirectories: true)
        for f in [r.paths.userMd, r.paths.soulMd, r.paths.memoryMd] { try "owner text".write(to: f, atomically: true, encoding: .utf8) }
        try put(r, profile: "p1", json: #"{"memoryRead":1}"#)
        let notes = try #require(ProfileMemoryStore(paths: r.paths, profileId: "p1"))
        #expect(notes.replace(content: "PROFILE-NOTE-SECRET") == "Profile memory updated.")
        let w = world(r)
        w.app.conversations[w.app.conversations.firstIndex { $0.id == w.reviewer }!].accessProfileId = "p1"
        let capture = CapturingLLMClient(reply: "noted")
        w.app.installEngine(IrisEngine(state: w.app, tier: .medium, principal: .main, client: capture, retryDelays: [],
                                       streamResponses: false, protectionEnabled: false, sessionPeerCount: 0,
                                       memory: MemoryManager(paths: r.paths), accessProfileStore: r.store))
        let engine = guestEngine(w, r, sends: [("role:reviewer", "hello reviewer")])
        await engine.processInput("go", source: "UI", conversationId: w.guest)
        #expect(await eventually { self.text(w.app, w.reviewer).contains("hello reviewer") }, "the granted send reached the profile-bound session")
        #expect(await eventually { !capture.requests.isEmpty })
        let system = capture.requests.first?.systemInstruction?.parts.compactMap(\.text).joined() ?? ""
        #expect(!system.contains("PROFILE-NOTE-SECRET"), "a turn a guest steered must not read the bound profile's memory back")
    }

    @Test("the owner engine asking about a provider guest's own conversation still gets the deny-all floor, with a role grant in place")
    func denyAllFloorHoldsWithAGrant() async throws {
        let r = try rig(); defer { r.tearDown() }
        try r.registry.setRoles(["reviewer"], forClientId: "dev-1")
        let w = world(r)
        let owner = IrisEngine(state: w.app, tier: .medium, principal: .main, client: FakeLLMClient(responses: []), retryDelays: [], protectionEnabled: false)
        let b = await owner.bindingForCall(conversationId: w.guest)
        #expect(!b.isOwner && b.principal == .mcpGuest && b.profile.peerRoles.isEmpty, "a foreign engine never gets the guest's roles or the owner's binding")
    }

    // MARK: an owner-bound session never consults peerRoles

    @Test("guestRoleAllowlist is read only by the guest paths: guestTarget and the guest's list_sessions")
    func ownerPathsNeverConsultPeerRoles() throws {
        let sources = PerfPaths.repoRoot().appendingPathComponent("Sources/IrisKit")
        var uses: [String: Int] = [:]
        let walk = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        while let url = walk.nextObject() as? URL {
            guard url.pathExtension == "swift" else { continue }
            let n = ((try? String(contentsOf: url, encoding: .utf8)) ?? "").components(separatedBy: "guestRoleAllowlist").count - 1
            if n > 0 { uses[url.lastPathComponent] = n }
        }
        // AppState: the declaration, guestTarget, and the comment above the declaration; iris.swift: the guest's list_sessions;
        // MCPProviderRuntime: the one production assignment.
        #expect(Set(uses.keys) == ["AppState.swift", "iris.swift", "MCPProviderRuntime.swift"], "\(uses)")
        #expect(uses["iris.swift"] == 1 && uses["MCPProviderRuntime.swift"] == 1, "\(uses)")
        let runtime = try String(contentsOf: sources.appendingPathComponent("MCPProvider/MCPProviderRuntime.swift"), encoding: .utf8)
        #expect(runtime.contains("guests?.state.guestRoleAllowlist = { tokenRegistry.guestRoles(forClientId: $0) }"), "production is wired to the registry's one-store answer")
    }
}

private extension ProviderTokenRegistry {
    /// A roles-only grant, as these rows were written before #1088 S0 added accounts.
    func setRoles(_ roles: Set<String>, forClientId clientId: String) throws {
        try setGrant(ProviderGuestGrants.Grant(roles: roles), forClientId: clientId)
    }
}
