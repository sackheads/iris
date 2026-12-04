import Testing
import Foundation
@testable import IrisKit

/// #931 B2a: a pinned peer's access is an `AccessProfile` the registry generated for it, mapped from its
/// `IdentityKey.a2aPeer`. Unlinked is deny-all, the tool list is fixed, and a root the role box would refuse is refused.
@Suite("A2A peer access profiles (#931 B2a)", .timeLimit(.minutes(1)))
struct A2APeerGrantsTests {
    private struct Rig {
        let root: URL
        let paths: IrisPaths
        let home: String
        var store: AccessProfileStore { AccessProfileStore(paths: paths) }
        var writer: AccessProfileWriter { AccessProfileWriter(paths: paths) }
        func refusal(_ path: String, _ readOnly: Bool) -> String? {
            A2APeerGrants.rootRefusal(path, readOnly: readOnly, home: home, paths: paths, release: nil, devHome: nil, loginPath: ["\(home)/tools/bin"])
        }
        func folder(_ relative: String) throws -> String {
            let url = URL(fileURLWithPath: home).appendingPathComponent(relative)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return IrisPaths.canonicalPath(url.path)
        }
        func done() { try? FileManager.default.removeItem(at: root) }
    }

    private func rig() -> Rig {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("iris-b2a-\(UUID().uuidString)")
        let home = root.appendingPathComponent("home")
        try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return Rig(root: root, paths: IrisPaths(root: home.appendingPathComponent(".iris-dev")), home: IrisPaths.canonicalPath(home.path))
    }

    @Test("the tools a peer can be given are exactly these, and none is main-only or owner-only")
    func eligibleToolsPinned() {
        // A new tool joins only by an edit to `A2APeerGrants.eligibleTools` and to this line (the planner's condition 2).
        #expect(A2APeerGrants.eligibleTools == ["read_file", "write_file"])
        // run_command stays out until a peer's box limits reads too: the judged sandbox only limits writes (#1570).
        #expect(!A2APeerGrants.eligibleTools.contains("run_command"))
        #expect(A2APeerGrants.eligibleTools.isDisjoint(with: IrisEngine.mainOnlyDeclared))
        #expect(!A2APeerGrants.eligibleTools.contains(where: ToolClassTable.isOwnerOnly))
    }

    @Test("a peer's identity is Iris's own registry's, never the provider's, and only for a name it could pin")
    func identityKey() {
        let key = IdentityKey.a2aPeer(principal: "rune")
        #expect(key == IdentityKey(transport: "a2a", issuer: "iris-peer-keys", id: "rune"))
        #expect(key != IdentityKey.providerGuest(clientId: "rune"))
        #expect(IdentityKey.a2aPeer(principal: "../rune") == nil)
        #expect(IdentityKey.a2aPeer(principal: "Rune") == nil)
        #expect(A2APeerGrants.generatedProfileId(principal: "rune") == "a2a-rune")
    }

    @Test("a peer starts unlinked: no mapping, so nothing resolves for it")
    func unlinkedByDefault() {
        let r = rig(); defer { r.done() }
        #expect(A2APeerGrants.state(principal: "rune", store: r.store) == .unlinked)
        guard case .absent = r.store.lookupMappedProfile(for: IdentityKey.a2aPeer(principal: "rune")!) else {
            Issue.record("an unlinked peer has a mapping"); return
        }
    }

    @Test("a grant writes the peer's profile with only tools and roots, every other axis at deny-all, and an empty one unlinks")
    func grantAndUnlink() throws {
        let r = rig(); defer { r.done() }
        let project = try r.folder("proj")
        let grant = A2APeerGrants.Grant(tools: ["read_file"], roots: [.init(path: project, readOnly: true)])
        try A2APeerGrants.set(grant, principal: "rune", store: r.store, writer: r.writer, rootRefusal: r.refusal).get()
        #expect(A2APeerGrants.state(principal: "rune", store: r.store) == .linked(grant))
        guard case .found(let profile) = r.store.lookupMappedProfile(for: IdentityKey.a2aPeer(principal: "rune")!) else {
            Issue.record("the grant isn't mapped"); return
        }
        #expect(profile == AccessProfile(fsRoots: [project + ":ro"], tools: .set(["read_file"])))
        #expect(profile.credentials.isEmpty && profile.transports.isEmpty && profile.memoryRead == .none && profile.memoryWrite == .none)
        #expect(FilesystemPolicy.grant(fromFsRoots: profile.fsRoots).mounts == [ContainerMount(source: project, readOnly: true)],
                "the root survives the check every call makes")

        try A2APeerGrants.set(.init(), principal: "rune", store: r.store, writer: r.writer, rootRefusal: r.refusal).get()
        #expect(A2APeerGrants.state(principal: "rune", store: r.store) == .unlinked)
        guard case .absent = r.store.lookupProfile(id: "a2a-rune") else { Issue.record("the profile outlived the unlink"); return }
    }

    @Test("an ineligible tool is refused and nothing is written")
    func ineligibleToolRefused() {
        let r = rig(); defer { r.done() }
        for tool in ["run_command", "search_web", "schedule_job", "create_skill", "send_to_session"] {
            let result = A2APeerGrants.set(.init(tools: ["read_file", tool]), principal: "rune", store: r.store, writer: r.writer, rootRefusal: r.refusal)
            #expect(result.failed == .ineligibleTool(tool))
        }
        #expect(A2APeerGrants.state(principal: "rune", store: r.store) == .unlinked)
    }

    @Test("a root the role box refuses is refused in either mode, one row per reason")
    func rootRefusals() throws {
        let r = rig(); defer { r.done() }
        let refused: [(String, String)] = [
            ("home", r.home),
            ("above home", "/"),
            ("LaunchAgents", try r.folder("Library/LaunchAgents")),
            ("a folder holding ~/.config", try { _ = try r.folder(".config/x"); return r.home + "/.config" }()),
            ("~/bin", try r.folder("bin")),
            ("a credential store", try r.folder(".ssh")),
            ("inside a credential store", try r.folder(".aws/sub")),
            ("a login-PATH folder", try r.folder("tools/bin")),
            ("Iris's settings", r.paths.configDir.path),
            ("Iris's memory", r.paths.memoryMd.deletingLastPathComponent().path),
            ("a relative path", "proj"),
            ("a colon", "/tmp/a:b"),
            ("a comma", "/tmp/a,b"),
        ]
        for (name, path) in refused {
            #expect(r.refusal(path, false) != nil, "read-write \(name)")
            #expect(r.refusal(path, true) != nil, "read-only \(name)")
        }
        let project = try r.folder("proj")
        #expect(r.refusal(project, false) == nil)
        #expect(r.refusal(project, true) == nil)
        let result = A2APeerGrants.set(.init(tools: ["read_file"], roots: [.init(path: project, readOnly: true), .init(path: r.home, readOnly: true)]),
                                       principal: "rune", store: r.store, writer: r.writer, rootRefusal: r.refusal)
        guard case .failure(.refusedRoot(let path, _)) = result else { Issue.record("home was granted"); return }
        #expect(path == r.home)
        #expect(A2APeerGrants.state(principal: "rune", store: r.store) == .unlinked, "nothing is written when one root fails")
    }

    @Test("a mapping the owner pointed at another profile is never changed or removed here")
    func ownerMappingLeftAlone() throws {
        let r = rig(); defer { r.done() }
        let identity = IdentityKey.a2aPeer(principal: "rune")!
        try r.writer.writeProfile(id: "builders", AccessProfile(tools: .set(["read_file"])), replacing: false)
        try r.writer.setMapping(identity, profileId: "builders", replacing: false)
        #expect(A2APeerGrants.state(principal: "rune", store: r.store) == .ownerMapped(profileId: "builders"))
        #expect(A2APeerGrants.set(.init(tools: ["write_file"]), principal: "rune", store: r.store, writer: r.writer, rootRefusal: r.refusal).failed
                == .ownerMapped(profileId: "builders"))
        try A2APeerGrants.unlink(principal: "rune", store: r.store, writer: r.writer).get()
        guard case .found("builders") = r.store.lookupMapping(for: identity) else { Issue.record("the owner's mapping was removed"); return }
    }

    @Test("a profile named a2a-<principal> that nothing maps the peer to is the owner's, never written over or deleted")
    func unmappedNameTaken() throws {
        let r = rig(); defer { r.done() }
        let mine = AccessProfile(tools: .set(["read_file"]))
        try r.writer.writeProfile(id: "a2a-rune", mine, replacing: false)
        #expect(A2APeerGrants.set(.init(tools: ["write_file"]), principal: "rune", store: r.store, writer: r.writer, rootRefusal: r.refusal).failed
                == .nameTaken(profileId: "a2a-rune"))
        try A2APeerGrants.unlink(principal: "rune", store: r.store, writer: r.writer).get()
        try A2APeerGrants.set(.init(), principal: "rune", store: r.store, writer: r.writer, rootRefusal: r.refusal).get()
        guard case .found(let kept) = r.store.lookupProfile(id: "a2a-rune") else { Issue.record("the owner's profile was deleted"); return }
        #expect(kept == mine)
    }

    @Test("a damaged profile of the peer's own is never written over, and clearing the peer's access removes it")
    func damagedOwnProfile() throws {
        let r = rig(); defer { r.done() }
        try A2APeerGrants.set(.init(tools: ["read_file"]), principal: "rune", store: r.store, writer: r.writer, rootRefusal: r.refusal).get()
        let file = r.paths.profilesDir.appendingPathComponent("a2a-rune.json")
        try Data("{broken".utf8).write(to: file)
        #expect(A2APeerGrants.state(principal: "rune", store: r.store) == .unreadable)
        #expect(A2APeerGrants.set(.init(tools: ["write_file"]), principal: "rune", store: r.store, writer: r.writer, rootRefusal: r.refusal).failed
                == .unreadable)
        #expect(try Data(contentsOf: file) == Data("{broken".utf8))
        try A2APeerGrants.set(.init(), principal: "rune", store: r.store, writer: r.writer, rootRefusal: r.refusal).get()
        #expect(A2APeerGrants.state(principal: "rune", store: r.store) == .unlinked)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test("an unreadable mappings file is never written over")
    func unreadableLeftAlone() throws {
        let r = rig(); defer { r.done() }
        try FileManager.default.createDirectory(at: r.paths.profilesDir, withIntermediateDirectories: true)
        let mappings = r.paths.profilesDir.appendingPathComponent("mappings.json")
        try Data("not json".utf8).write(to: mappings)
        #expect(A2APeerGrants.state(principal: "rune", store: r.store) == .unreadable)
        #expect(A2APeerGrants.set(.init(tools: ["read_file"]), principal: "rune", store: r.store, writer: r.writer, rootRefusal: r.refusal).failed
                == .unreadable)
        #expect(try Data(contentsOf: mappings) == Data("not json".utf8))
        #expect(A2APeerGrants.unlink(principal: "rune", store: r.store, writer: r.writer).failed == .unreadable,
                "an unlink that can't read the mappings doesn't say the peer's access is gone")
        let actions = PeerKeyOwnerActions(paths: r.paths)
        try actions.add(principal: "rune", keyId: nil, publicKey: IrisSigningKey().publicKeyWireString).get()
        guard case .failure = actions.remove(principal: "rune") else { Issue.record("remove reported its access cleared"); return }
        #expect(!actions.registry.principals().contains("rune"), "the keys still go first")
    }

    @Test("the owner's actions log an access change once, and removing the peer removes its access")
    func ownerActionsAccess() throws {
        let r = rig(); defer { r.done() }
        let actions = PeerKeyOwnerActions(paths: r.paths)
        try actions.add(principal: "rune", keyId: nil, publicKey: IrisSigningKey().publicKeyWireString).get()
        #expect(actions.access(principal: "rune") == .unlinked)
        let grant = A2APeerGrants.Grant(tools: ["write_file", "read_file"])
        try actions.setAccess(principal: "rune", grant, rootRefusal: r.refusal).get()
        try actions.setAccess(principal: "rune", grant, rootRefusal: r.refusal).get()
        let logged = actions.recentChanges().filter { $0.action == .access }
        #expect(logged.count == 1, "the same grant again changes nothing and logs nothing")
        #expect(logged.first?.detail == "read_file, write_file; no folders")
        #expect(A2APeersSection.describe(logged[0]).hasSuffix("rune may use read_file, write_file; no folders"))

        try actions.remove(principal: "rune").get()
        #expect(actions.access(principal: "rune") == .unlinked)
        guard case .absent = r.store.lookupProfile(id: "a2a-rune") else { Issue.record("the profile outlived the peer"); return }
        try actions.add(principal: "rune", keyId: nil, publicKey: IrisSigningKey().publicKeyWireString).get()
        #expect(actions.access(principal: "rune") == .unlinked, "a peer added back starts with nothing")
    }
}

private extension Result where Success == Void, Failure == A2APeerGrants.Failure {
    var failed: A2APeerGrants.Failure? { if case .failure(let f) = self { f } else { nil } }
}
