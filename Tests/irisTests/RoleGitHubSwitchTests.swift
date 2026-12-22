import Foundation
import Testing
@testable import IrisKit

/// #1837: an agent profile's network switch (`network: on`) and GitHub switch (`github: on`, the network with Iris's GitHub
/// token): how they read and write, who they apply to, and what they add to a role command's sandbox and environment. Nothing here runs `sandbox-exec` (`RoleSandboxTests` and
/// `JudgedSandboxTests` measure the box itself) or reads the Keychain: the token is a fake.
@Suite("An agent profile's GitHub and network switch (#1837)", .timeLimit(.minutes(1)))
struct RoleGitHubSwitchTests {
    private func profileText(_ github: String?, network: String? = nil) -> Data {
        let switches: String = (github.map { "github: \($0)\n" } ?? "") + (network.map { "network: \($0)\n" } ?? "")
        return Data(("---\nname: reviewer\nrole: reviewer\n" + switches + "---\nReview PRs.\n").utf8)
    }

    @Test("github: on, true or yes turns it on; off, false or no, or no key, leaves it off; anything else doesn't read")
    func parse() throws {
        for raw in ["on", "true", "yes", "On"] {
            #expect(try AgentProfileStore.parse(name: "reviewer", data: profileText(raw)).get().github, "\(raw)")
        }
        for raw in ["off", "false", "no"] {
            #expect(try !AgentProfileStore.parse(name: "reviewer", data: profileText(raw)).get().github, "\(raw)")
        }
        #expect(try !AgentProfileStore.parse(name: "reviewer", data: profileText(nil)).get().github)
        guard case .failure(let why) = AgentProfileStore.parse(name: "reviewer", data: profileText("always")) else {
            Issue.record("github: always read"); return
        }
        #expect(why.message == "github must be on or off, not always")
    }

    @Test("network: on reads like github:, and github: on turns the network on whatever network: says")
    func parseNetwork() throws {
        func mode(_ github: String?, _ network: String?) throws -> AgentProfile.RoleNetwork {
            try AgentProfileStore.parse(name: "reviewer", data: profileText(github, network: network)).get().roleNetwork
        }
        #expect(try mode(nil, nil) == .off)
        #expect(try mode(nil, "on") == .network && mode("off", "yes") == .network)
        #expect(try mode("on", nil) == .github && mode("on", "off") == .github && mode("on", "on") == .github)
        guard case .failure(let why) = AgentProfileStore.parse(name: "reviewer", data: profileText(nil, network: "lan")) else {
            Issue.record("network: lan read"); return
        }
        #expect(why.message == "network must be on or off, not lan")
    }

    @Test("the snapshot keeps both, and one saved before either switch existed reads as off (Invariant 1)")
    func snapshot() throws {
        let on = try AgentProfileStore.parse(name: "reviewer", data: profileText("on")).get().snapshot
        let round = try JSONDecoder().decode(AgentProfileSnapshot.self, from: try JSONEncoder().encode(on))
        #expect(round.github && round.profile.github)
        let net = try AgentProfileStore.parse(name: "reviewer", data: profileText(nil, network: "on")).get().snapshot
        let netRound = try JSONDecoder().decode(AgentProfileSnapshot.self, from: try JSONEncoder().encode(net))
        #expect(netRound.roleNetwork == .network && netRound.profile.roleNetwork == .network)
        let old = try JSONDecoder().decode(AgentProfileSnapshot.self,
                                           from: Data(#"{"name":"reviewer","prompt":"Review PRs.","contentHash":"h"}"#.utf8))
        #expect(old.roleNetwork == .off)
    }

    @Test("the editor's edit writes github: on, and turning it off removes the key")
    func rewrite() throws {
        let text = String(decoding: profileText(nil), as: UTF8.self)
        let on = try AgentProfileStore.rewriting(text, with: ProfileEdit(github: true)).get()
        #expect(on.contains("github: on\n"))
        #expect(try AgentProfileStore.parse(name: "reviewer", data: Data(on.utf8)).get().github)
        let off = try AgentProfileStore.rewriting(on, with: ProfileEdit(github: false)).get()
        #expect(!off.contains("github"))
        #expect(off == text, "off leaves the file as it was")
        let net = try AgentProfileStore.rewriting(text, with: ProfileEdit(network: true)).get()
        #expect(net.contains("network: on\n") && !net.contains("github"))
        #expect(try AgentProfileStore.parse(name: "reviewer", data: Data(net.utf8)).get().roleNetwork == .network)
        #expect(try AgentProfileStore.rewriting(net, with: ProfileEdit(network: false)).get() == text)
    }

    @Test("only an owner turn no guest or peer steered gets it, and only with the switch on")
    func whoGetsIt() {
        #expect(ToolExecutor.roleGitHubOpens(switchOn: true, ownerTurn: true, guestOrigin: false))
        for (on, owner, guest) in [(false, true, false), (true, false, false), (true, true, true), (true, false, true)] {
            #expect(!ToolExecutor.roleGitHubOpens(switchOn: on, ownerTurn: owner, guestOrigin: guest), "\(on) \(owner) \(guest)")
        }
    }

    @Test("the sandbox profile opens outbound network and the name-lookup socket only with the switch, and keeps the rest")
    func profileText() {
        let off = JudgedSandbox.profile(), on = JudgedSandbox.profile(network: true)
        let outbound = #"(allow network-outbound (remote ip "*:*"))"#
        let lookup = #"(remote unix-socket (path-literal "/private/var/run/mDNSResponder"))"#
        #expect(!off.contains(outbound) && !off.contains(lookup))
        #expect(on.contains(outbound) && on.contains(lookup))
        // Everything else is the same text: loopback-only inbound, the writes, the FINAL credential deny-list.
        #expect(on.replacingOccurrences(of: outbound + "\n", with: "")
                    .replacingOccurrences(of: "(allow network-outbound \(lookup))\n", with: "") == off)
        // Every run is denied the checkouts tree (dev-2's review); only a switch-open one gets its own folder back,
        // after that deny and before the FINAL credential deny-list.
        let deny = #"(deny file-write* (subpath (string-append (param "TMP") "/iris-checkouts")))"#
        let own = #"(allow file-write* (subpath (param "CHECKOUTS")))"#
        #expect(off.contains(deny) && !off.contains(own))
        let opened = JudgedSandbox.profile(network: true, checkouts: true)
        guard let denied = opened.range(of: deny)?.lowerBound, let allowed = opened.range(of: own)?.lowerBound,
              let final = opened.range(of: "(deny file-read* file-write*")?.lowerBound else {
            Issue.record("a rule is missing: \(opened)"); return
        }
        #expect(denied < allowed && allowed < final, "\(opened)")
    }

    @Test("the token comes out of a result in its place; a short token or a result without it is left alone")
    func scrub() {
        let token = "ghp_abcdefgh12345678"
        #expect(ToolExecutor.scrubbingRoleToken("a \(token) b \(token)", token: token)
                    == "a \(ToolExecutor.roleTokenPlaceholder) b \(ToolExecutor.roleTokenPlaceholder)")
        #expect(ToolExecutor.scrubbingRoleToken("nothing here", token: token) == "nothing here")
        #expect(ToolExecutor.scrubbingRoleToken("x abc x", token: "abc") == "x abc x", "too short to scrub without mangling output")
    }

    @Test("with the switch, the shell reads no startup file: zsh -f, and no ZDOTDIR; without it, roleBox leaves both alone")
    func noStartupFiles() throws {
        func boxed(_ github: ToolExecutor.RoleGitHub?) throws -> JudgedSandbox.Spawn {
            let ws = try workspace()
            defer { try? FileManager.default.removeItem(at: ws) }
            let shims = FileManager.default.temporaryDirectory.appendingPathComponent("iris-1837-shims-\(UUID().uuidString)")
            let spawned = (executable: "/bin/zsh", arguments: ["-c", "true"], environment: ["PATH": "/usr/bin:/bin", "ZDOTDIR": "/Users/x",
                                                                          "BASH_ENV": "/Users/x/.bashrc", "ENV": "/Users/x/.shrc"])
            guard case .boxed(let spawn, let run) = ToolExecutor.roleBox(spawned, workspace: ws.path, routingPath: nil, shims: shims,
                                                                          github: github) else { throw CancellationError() }
            try? FileManager.default.removeItem(at: run)
            return spawn
        }
        let on = try boxed(.init(token: "ghp_fake")), off = try boxed(nil)
        #expect(on.arguments.suffix(3) == ["-f", "-c", "true"], "\(on.arguments)")
        for key in ["ZDOTDIR", "BASH_ENV", "ENV"] { #expect(on.environment[key] == nil, "\(key) with the switch on") }
        #expect(off.arguments.suffix(2) == ["-c", "true"] && !off.arguments.contains("-f") && off.environment["ZDOTDIR"] == "/Users/x")
        #expect(off.environment["BASH_ENV"] == "/Users/x/.bashrc" && off.environment["ENV"] == "/Users/x/.shrc")
    }

    @Test("the engine's executor reads the switches from the conversation's own profile snapshot, off without one")
    @MainActor
    func engineWiresTheSwitch() async throws {
        let state = AppState(store: try ConversationStore.inMemory(), tier2Provisioning: .provisioned, tier3Provisioning: .provisioned,
                             createIfEmpty: false, emitLaunchNotices: false)
        let on = state.createNewConversation(isBackground: false, select: false)
        let net = state.createNewConversation(isBackground: false, select: false)
        let off = state.createNewConversation(isBackground: false, select: false)
        let bare = state.createNewConversation(isBackground: false, select: false)
        state.conversations[state.conversations.firstIndex { $0.id == on }!].agentProfileSnapshot =
            try AgentProfileStore.parse(name: "reviewer", data: profileText("on")).get().snapshot
        state.conversations[state.conversations.firstIndex { $0.id == net }!].agentProfileSnapshot =
            try AgentProfileStore.parse(name: "reviewer", data: profileText(nil, network: "on")).get().snapshot
        state.conversations[state.conversations.firstIndex { $0.id == off }!].agentProfileSnapshot =
            try AgentProfileStore.parse(name: "reviewer", data: profileText(nil)).get().snapshot
        let engine = IrisEngine(state: state, tier: .medium, client: FakeLLMClient(responses: []), retryDelays: [], protectionEnabled: false)
        let seam = try #require(await engine.executor.roleNetworkSwitch)
        #expect(await seam(on) == .github)
        #expect(await seam(net) == .network, "the network switch alone")
        #expect(await seam(off) == .off, "a profile without either switch")
        #expect(await seam(bare) == .off, "no profile at all")
        #expect(await seam(UUID()) == .off, "a conversation that doesn't exist")
        // A subagent with no profile of its own takes the wider switch of the conversation it was delegated from.
        let child = UUID()
        state.linkDelegate(child, of: net)
        #expect(await seam(child) == .network, "the delegating conversation's switch")
    }

    @Test("without a GitHub token the switch's text promises the network alone")
    func switchTextWithoutToken() {
        #expect(AgentProfileEditorSheet.githubSwitchText(hasToken: true).contains("GitHub account"))
        let none = AgentProfileEditorSheet.githubSwitchText(hasToken: false)
        #expect(none.contains("no GitHub token") && none.contains("Settings → GitHub") && !none.contains("Iris's GitHub account"))
        #expect(AgentProfileEditorSheet.networkSwitchText.contains("no GitHub account"), "the network switch promises no token")
        #expect(!AgentProfileEditorSheet.networkSwitchRisk.contains("token"))
    }

    @Test("gh's update check, cache and state stay in the run's folder")
    func ghStateInRun() throws {
        let ws = try workspace()
        defer { try? FileManager.default.removeItem(at: ws) }
        let shims = FileManager.default.temporaryDirectory.appendingPathComponent("iris-1837-shims-\(UUID().uuidString)")
        let spawned = (executable: "/bin/zsh", arguments: ["-c", "true"], environment: ["PATH": "/usr/bin:/bin"])
        guard case .boxed(let spawn, let run) = ToolExecutor.roleBox(spawned, workspace: ws.path, routingPath: nil, shims: shims,
                                                                      github: .init(token: nil)) else { throw CancellationError() }
        defer { try? FileManager.default.removeItem(at: run) }
        #expect(spawn.environment["GH_NO_UPDATE_NOTIFIER"] == "1")
        for key in ["XDG_CACHE_HOME", "XDG_STATE_HOME"] { #expect(spawn.environment[key]?.hasPrefix(run.path) == true, "\(key)") }
    }

    @Test("a checkout folder, or the folder above it, that's a link is refused, and nothing is made where it points (dev-2)")
    func checkoutsLinkRefused() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("iris-1837-links-\(UUID().uuidString)")
        let elsewhere = root.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // The folder above planted as a link (the user temp dir's iris-checkouts, here under a test root).
        let parentLink = root.appendingPathComponent("parent/iris-checkouts")
        try FileManager.default.createDirectory(at: parentLink.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: parentLink, withDestinationURL: elsewhere)
        #expect(throws: ToolExecutor.CheckoutsNotOurs.self) {
            try ToolExecutor.makeCheckoutsDirectory(parentLink.appendingPathComponent("conv").path)
        }
        #expect(!FileManager.default.fileExists(atPath: elsewhere.appendingPathComponent("conv").path), "made where the link points")
        // The session's own folder planted as a link.
        let realParent = root.appendingPathComponent("real/iris-checkouts")
        try FileManager.default.createDirectory(at: realParent, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: realParent.appendingPathComponent("conv"), withDestinationURL: elsewhere)
        #expect(throws: ToolExecutor.CheckoutsNotOurs.self) {
            try ToolExecutor.makeCheckoutsDirectory(realParent.appendingPathComponent("conv").path)
        }
        // A plain one is made and passes.
        let plain = root.appendingPathComponent("plain/iris-checkouts/conv").path
        try ToolExecutor.makeCheckoutsDirectory(plain)
        #expect(FileManager.default.fileExists(atPath: plain))
    }

    private func workspace() throws -> URL {
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("iris-1837-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        return URL(fileURLWithPath: IrisPaths.realPath(made.path))
    }

    private func boxed(_ github: ToolExecutor.RoleGitHub?) throws -> (JudgedSandbox.Spawn, URL) {
        let ws = try workspace()
        defer { try? FileManager.default.removeItem(at: ws) }
        let shims = FileManager.default.temporaryDirectory.appendingPathComponent("iris-1837-shims-\(UUID().uuidString)")
        // As an app started from a terminal would have it: someone's own token, and gh's own config folder.
        let spawned = (executable: "/bin/zsh", arguments: ["-f", "-c", "true"],
                       environment: HostVCSCommands.withoutCredentials(["PATH": "/usr/bin:/bin", "GH_TOKEN": "inherited",
                                                                        "GITHUB_TOKEN": "inherited", "GH_CONFIG_DIR": "/Users/x/.config/gh"]))
        guard case .boxed(let spawn, let run) = ToolExecutor.roleBox(spawned, workspace: ws.path, routingPath: nil, shims: shims,
                                                                      github: github) else {
            throw CancellationError()
        }
        return (spawn, run)
    }

    @Test("roleBox gives the token, gh's config folder in the run's own, and the github.com helper after the emptied list")
    func environmentWithToken() throws {
        let (spawn, run) = try boxed(.init(token: "ghp_fake"))
        defer { try? FileManager.default.removeItem(at: run) }
        #expect(spawn.environment["GH_TOKEN"] == "ghp_fake" && spawn.environment["GITHUB_TOKEN"] == nil)
        #expect(spawn.environment["GH_CONFIG_DIR"] == run.appendingPathComponent("gh").path)
        let count = Int(spawn.environment["GIT_CONFIG_COUNT"] ?? "") ?? 0
        #expect(spawn.environment["GIT_CONFIG_KEY_\(count - 1)"] == "credential.https://github.com.helper", "the helper is last")
        let emptied = (0..<count).first { spawn.environment["GIT_CONFIG_KEY_\($0)"] == "credential.helper" }
        #expect(emptied.map { $0 < count - 1 } == true, "after the emptied helper list")
        #expect(spawn.arguments.contains { $0.contains(#"(remote ip "*:*")"#) }, "the box has the network")
    }

    @Test("with no token set the switch gives the network alone; with it off, roleBox adds nothing")
    func environmentWithoutToken() throws {
        let (noToken, run) = try boxed(.init(token: nil))
        defer { try? FileManager.default.removeItem(at: run) }
        #expect(noToken.environment["GH_TOKEN"] == nil && noToken.environment["GITHUB_TOKEN"] == nil, "not the inherited one")
        #expect(!(0..<(Int(noToken.environment["GIT_CONFIG_COUNT"] ?? "") ?? 0))
                    .contains { noToken.environment["GIT_CONFIG_KEY_\($0)"] == "credential.https://github.com.helper" })
        #expect(noToken.arguments.contains { $0.contains(#"(remote ip "*:*")"#) })

        let (off, offRun) = try boxed(nil)
        defer { try? FileManager.default.removeItem(at: offRun) }
        #expect(off.environment["GH_TOKEN"] == nil && off.environment["GH_CONFIG_DIR"] == nil
                && off.environment["GITHUB_TOKEN"] == nil, "nothing inherited reaches a role command")
        #expect(!off.arguments.contains { $0.contains(#"(remote ip "*:*")"#) })
    }
}
