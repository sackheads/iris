import Testing
import Foundation
@testable import IrisKit

/// #1550: `vcs resolve` fills `.build/repositories` from Iris's own copy of each package main already pins, against a
/// local "GitHub" and a local dependency repository standing in for `https://github.com/acme/dep.git`.
@Suite("vcs resolve (#1550)", .timeLimit(.minutes(1)))
struct VCSResolveTests {
    static let depURL = "https://github.com/acme/dep.git"
    @discardableResult
    static func sh(_ args: [String], in dir: String? = nil) async throws -> String { try await VCSMirrorTests.sh(args, in: dir) }

    struct World {
        let root: URL
        var github: String { root.appendingPathComponent("github.git").path }
        var dep: String { root.appendingPathComponent("dep").path }
        var workspace: String { root.appendingPathComponent("ws").path }
        var mirrorRoot: URL { root.appendingPathComponent("iris/vcs") }
        var repositories: String { workspace + "/.build/repositories" }
        var destination: String { repositories + "/" + SwiftPMPins.mirrorFolderName(VCSResolveTests.depURL) }
        /// The tagged commit main pins, one on a branch main doesn't pin, and one on no branch or tag.
        var pinned = "", onBranch = "", dangling = ""
    }

    /// The URLs the mirror was asked to fetch, to show a new dependency's is never contacted.
    final class Contacted: @unchecked Sendable {
        private let lock = NSLock()
        private var _urls: [String] = []
        var urls: [String] { lock.withLock { _urls } }
        func add(_ url: String) { lock.withLock { _urls.append(url) } }
    }

    static func resolved(_ pins: [(url: String, revision: String)]) -> String {
        let list = pins.map { ["identity": "x", "kind": "remoteSourceControl", "location": $0.url, "state": ["revision": $0.revision]] as [String: Any] }
        let data = try! JSONSerialization.data(withJSONObject: ["version": 2, "pins": list], options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    static let unreachableURL = "https://github.com/acme/gone.git"

    func world(mainAlsoPins extra: [(url: String, revision: String)] = []) async throws -> World {
        var w = World(root: FileManager.default.temporaryDirectory.appendingPathComponent("iris-resolve-\(UUID().uuidString)"))
        try FileManager.default.createDirectory(at: w.root, withIntermediateDirectories: true)
        try await Self.sh(["init", "-q", "-b", "main", w.dep])
        try "dep\n".write(toFile: w.dep + "/Dep.swift", atomically: true, encoding: .utf8)
        try await Self.sh(["add", "."], in: w.dep)
        try await Self.sh(["commit", "-q", "-m", "one"], in: w.dep)
        try await Self.sh(["tag", "1.0.0"], in: w.dep)
        w.pinned = try await Self.sh(["rev-parse", "HEAD"], in: w.dep)
        try await Self.sh(["checkout", "-q", "-b", "next"], in: w.dep)
        try await Self.sh(["commit", "-q", "--allow-empty", "-m", "two"], in: w.dep)
        w.onBranch = try await Self.sh(["rev-parse", "HEAD"], in: w.dep)
        w.dangling = try await Self.sh(["commit-tree", "HEAD^{tree}", "-m", "loose"], in: w.dep)

        try await Self.sh(["init", "-q", "--bare", "-b", "main", w.github])
        try await Self.sh(["init", "-q", "-b", "main", w.workspace])
        try Self.resolved([(Self.depURL, w.pinned)] + extra).write(toFile: w.workspace + "/Package.resolved", atomically: true, encoding: .utf8)
        try await Self.sh(["add", "."], in: w.workspace)
        try await Self.sh(["commit", "-q", "-m", "app"], in: w.workspace)
        try await Self.sh(["push", "-q", w.github, "main:main"], in: w.workspace)
        return w
    }

    func mirror(_ w: World, contacted: Contacted = Contacted()) -> VCSMirror {
        let github = w.github, dep = w.dep
        return VCSMirror(root: w.mirrorRoot, remoteURL: { _ in github }, credentialConfig: [], git: VCSMirrorTests.git,
                         packageURL: { url in contacted.add(url); return url == VCSResolveTests.depURL ? dep : "/nonexistent" })
    }

    func workspacePins(_ w: World, _ pins: [(url: String, revision: String)]) throws {
        try Self.resolved(pins).write(toFile: w.workspace + "/Package.resolved", atomically: true, encoding: .utf8)
    }

    @Test("a pin main already has lands in .build/repositories under SwiftPM's name, pointing at the pin's URL, and doesn't taint")
    func resolveDelivers() async throws {
        let w = try await world()
        let result = await mirror(w).resolve(repo: "acme/app", workspace: w.workspace)
        #expect(result.result.hasPrefix("Resolved \(SwiftPMPins.mirrorFolderName(Self.depURL)) at \(w.pinned.prefix(7))"), "\(result.result)")
        #expect(!result.outsideCode)
        try await Self.sh(["--git-dir=\(w.destination)", "cat-file", "-e", "\(w.pinned)^{commit}"])
        #expect(try await Self.sh(["--git-dir=\(w.destination)", "config", "remote.origin.url"]) == Self.depURL)
        #expect(try await Self.sh(["--git-dir=\(w.destination)", "rev-parse", "1.0.0^{commit}"]) == w.pinned, "tags come too")
    }

    @Test("a NEW dependency refuses the whole call, and its URL is never contacted")
    func newDependencyRefused() async throws {
        let w = try await world()
        let evil = "https://github.com/evil/data-in-the-path.git"
        try workspacePins(w, [(Self.depURL, w.pinned), (evil, w.pinned)])
        let contacted = Contacted()
        let result = await mirror(w, contacted: contacted).resolve(repo: "acme/app", workspace: w.workspace)
        #expect(result.result.hasPrefix(VCSMirror.newDependencyPrefix) && result.result.contains(evil), "\(result.result)")
        #expect(contacted.urls.isEmpty, "nothing is fetched when any pin is new")
        #expect(!FileManager.default.fileExists(atPath: w.workspace + "/.build"))
    }

    @Test("a URL main pins under another spelling is fetched by main's spelling, into the folder SwiftPM names from the workspace's")
    func fetchesMainsSpelling() async throws {
        let w = try await world()
        let spelled = "https://GITHUB.com/Acme/Dep"
        try workspacePins(w, [(spelled, w.pinned)])
        let contacted = Contacted()
        let result = await mirror(w, contacted: contacted).resolve(repo: "acme/app", workspace: w.workspace)
        #expect(result.result.hasPrefix("Resolved"), "\(result.result)")
        #expect(contacted.urls == [Self.depURL])
        let folder = w.repositories + "/" + SwiftPMPins.mirrorFolderName(spelled)
        #expect(SwiftPMPins.mirrorFolderName(spelled).hasPrefix("Dep-"), "the name keeps the workspace's case")
        #expect(try await Self.sh(["--git-dir=\(folder)", "config", "remote.origin.url"]) == spelled)
    }

    @Test("a known package at a commit main doesn't pin resolves, and says it brought outside code")
    func movedRevisionTaints() async throws {
        let w = try await world()
        try workspacePins(w, [(Self.depURL, w.onBranch)])
        let result = await mirror(w).resolve(repo: "acme/app", workspace: w.workspace)
        #expect(result.result.hasPrefix("Resolved") && result.outsideCode, "\(result.result)")
    }

    @Test("a commit on no branch or tag is refused: the request never names it, so it can't be fetched")
    func danglingRevisionRefused() async throws {
        let w = try await world()
        try workspacePins(w, [(Self.depURL, w.dangling)])
        let result = await mirror(w).resolve(repo: "acme/app", workspace: w.workspace)
        #expect(result.result.hasPrefix("Refused:") && result.result.contains("has no commit"), "\(result.result)")
    }

    @Test("a config planted in the workspace's old mirror is gone: the mirror is a fresh clone")
    func plantedConfigReplaced() async throws {
        let w = try await world()
        try FileManager.default.createDirectory(atPath: w.destination, withIntermediateDirectories: true)
        try await Self.sh(["init", "-q", "--bare", w.destination])
        try await Self.sh(["--git-dir=\(w.destination)", "config", "remote.origin.uploadpack", "touch \(w.root.path)/PWNED; git-upload-pack"])
        let result = await mirror(w).resolve(repo: "acme/app", workspace: w.workspace)
        #expect(result.result.hasPrefix("Resolved"), "\(result.result)")
        #expect((try? await Self.sh(["--git-dir=\(w.destination)", "config", "remote.origin.uploadpack"])) == nil)
        #expect(!FileManager.default.fileExists(atPath: w.root.path + "/PWNED"))
    }

    @Test("a .build or repositories that is a symbolic link is refused, and nothing is written through it")
    func symlinkRefused() async throws {
        for linked in [".build", ".build/repositories"] {
            let w = try await world()
            let outside = w.root.appendingPathComponent("outside").path
            try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
            if linked == ".build/repositories" { try FileManager.default.createDirectory(atPath: w.workspace + "/.build", withIntermediateDirectories: true) }
            try FileManager.default.createSymbolicLink(atPath: w.workspace + "/" + linked, withDestinationPath: outside)
            let result = await mirror(w).resolve(repo: "acme/app", workspace: w.workspace)
            #expect(result.result.contains("symbolic link"), "\(linked): \(result.result)")
            #expect(try FileManager.default.contentsOfDirectory(atPath: outside).isEmpty, "\(linked)")
        }
    }

    @Test("through the tool: a pin main doesn't pin marks the call's probe as outside code, which the engine taints on; main's doesn't")
    func toolMarksOutsideCode() async throws {
        let w = try await world()
        let client = GitHubProxyClient(keychain: KeychainManager(serviceSuffix: ".test-\(UUID().uuidString)"), isRepoAllowed: { _ in true })
        for (revision, outside) in [(w.pinned, false), (w.onBranch, true)] {
            try workspacePins(w, [(Self.depURL, revision)])
            let probe = VCSTool.FleetProbe()
            let result = await VCSTool.$caller.withValue(.role("pilot")) {
                await VCSTool.$fleetProbe.withValue(probe) {
                    await VCSTool.execute(args: ["action": .string("resolve"), "repo": .string("acme/app")],
                                          client: client, workspace: w.workspace, mirror: mirror(w))
                }
            }
            #expect(result.hasPrefix("Resolved"), "\(result)")
            #expect(probe.outsideCode == outside, "\(revision)")
        }
    }

    @Test("a resolve for a repository off the allowlist sends nothing")
    func offAllowlistSendsNothing() async throws {
        let w = try await world()
        let client = GitHubProxyClient(keychain: KeychainManager(serviceSuffix: ".test-\(UUID().uuidString)"), isRepoAllowed: { _ in false })
        let contacted = Contacted()
        let result = await VCSTool.$caller.withValue(.role("pilot")) {
            await VCSTool.execute(args: ["action": .string("resolve"), "repo": .string("acme/app")],
                                  client: client, workspace: w.workspace, mirror: mirror(w, contacted: contacted))
        }
        #expect(result.contains("not allowed"), "\(result)")
        #expect(contacted.urls.isEmpty && !FileManager.default.fileExists(atPath: w.mirrorRoot.path))
    }

    @Test("a link swapped into .build after the check can't redirect a delete: the same-named folder it points at survives")
    func swappedLinkCantRedirect() async throws {
        let w = try await world()
        let outside = w.root.appendingPathComponent("outside").path
        let victim = outside + "/repositories/" + SwiftPMPins.mirrorFolderName(Self.depURL)
        try FileManager.default.createDirectory(atPath: victim, withIntermediateDirectories: true)
        try "keep\n".write(toFile: victim + "/MARKER", atomically: true, encoding: .utf8)
        let workspace = w.workspace
        let github = w.github, dep = w.dep
        let mirror = VCSMirror(root: w.mirrorRoot, remoteURL: { _ in github }, credentialConfig: [], git: VCSMirrorTests.git,
                               packageURL: { $0 == VCSResolveTests.depURL ? dep : "/nonexistent" }, beforeResolveWrite: {
            try? FileManager.default.moveItem(atPath: workspace + "/.build", toPath: workspace + "/.build-real")
            try? FileManager.default.createSymbolicLink(atPath: workspace + "/.build", withDestinationPath: outside)
        })
        let result = await mirror.resolve(repo: "acme/app", workspace: w.workspace)
        #expect(result.result.hasPrefix("Refused:"), "\(result.result)")
        #expect(FileManager.default.fileExists(atPath: victim + "/MARKER"), "the folder outside the workspace is untouched")
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside + "/repositories") == [SwiftPMPins.mirrorFolderName(Self.depURL)],
                "nothing is left behind outside")
    }

    @Test("no Package.resolved, or one that is a link, is refused")
    func needsARealPackageResolved() async throws {
        let w = try await world()
        try FileManager.default.removeItem(atPath: w.workspace + "/Package.resolved")
        #expect(await mirror(w).resolve(repo: "acme/app", workspace: w.workspace).result.contains("no Package.resolved"))
        try FileManager.default.createSymbolicLink(atPath: w.workspace + "/Package.resolved", withDestinationPath: "/etc/hosts")
        #expect(await mirror(w).resolve(repo: "acme/app", workspace: w.workspace).result.contains("isn't a regular file"))
    }
}

/// #1550, dev-2's review: the engine taints on what `resolve` put in the workspace, not on how its result reads, so a
/// moved pin installed before a later pin refused still taints.
@MainActor
@Suite("vcs resolve's taint, through the engine (#1550)", .serialized, .timeLimit(.minutes(1)))
struct VCSResolveEngineTests {
    @Test("a moved pin installed before another pin refuses the call still taints the conversation; a clean resolve doesn't")
    func partialResolveTaints() async throws {
        let rows: [(moved: Bool, failing: Bool, taints: Bool)] = [(true, true, true), (false, false, false)]
        for row in rows {
            let fixture = VCSResolveTests()
            let w = try await fixture.world(mainAlsoPins: [(VCSResolveTests.unreachableURL, String(repeating: "b", count: 40))])
            var pins = [(url: VCSResolveTests.depURL, revision: row.moved ? w.onBranch : w.pinned)]
            if row.failing { pins.append((VCSResolveTests.unreachableURL, String(repeating: "b", count: 40))) }
            try fixture.workspacePins(w, pins)

            let state = AppState(store: try ConversationStore.inMemory(), tier2Provisioning: .provisioned, tier3Provisioning: .provisioned,
                                 createIfEmpty: false, emitLaunchNotices: false)
            state.autoApproveTools = false
            state.vibecopEnabledOverride = false
            let id = state.createNewConversation(isBackground: false, select: false)
            let idx = state.conversations.firstIndex { $0.id == id }!
            state.conversations[idx].role = "dev-a"
            state.conversations[idx].workspacePath = w.workspace

            let client = GitHubProxyClient(keychain: KeychainManager(serviceSuffix: ".test-\(UUID().uuidString)"), isRepoAllowed: { $0 == "acme/app" })
            let call = Part(text: nil, functionCall: FunctionCall(name: VCSTool.name, args: ["action": .string("resolve"), "repo": .string("acme/app")]),
                            functionResponse: nil, thought_signature: nil, thoughtSignature: nil)
            func reply(_ parts: [Part]) -> GeminiResponse {
                GeminiResponse(candidates: [Candidate(content: Content(role: "model", parts: parts))], usageMetadata: nil)
            }
            let engine = IrisEngine(state: state, tier: .medium, principal: .main,
                                    client: FakeLLMClient(responses: [reply([call]), reply([Part(text: "done")])]),
                                    retryDelays: [], protectionEnabled: false, sessionPeerCount: 0, githubToolsEnabled: true)
            try await VCSTool.$scoped.withValue(VCSTool.Scoped(client: client, mirror: fixture.mirror(w))) {
                let turn = Task { await engine.processInput("resolve the packages", source: "UI", conversationId: id) }
                try await value(of: turn)
            }
            let conversation = state.conversations.first { $0.id == id }!
            let result = conversation.history.flatMap(\.parts).compactMap(\.functionResponse)
                .compactMap { $0.response["result"]?.stringValue }.joined(separator: "\n")
            #expect(result.contains(row.failing ? "Refused:" : "Resolved "), "\(row): \(result)")
            #expect(conversation.hasUntrustedToolOutput == row.taints, "\(row): \(result)")
        }
    }
}
