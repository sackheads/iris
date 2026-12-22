import Foundation
import Testing
@testable import IrisKit

/// #1847: an agent profile's named secrets (`env:`): which names read, how they're written and kept, what `roleBox` does
/// with them, and the scrub and note. Nothing here runs `sandbox-exec` (`RoleSandboxTests` does) or reads the Keychain.
@Suite("An agent profile's named secrets (#1847)", .timeLimit(.minutes(1)))
struct RoleEnvTests {
    private func profileText(_ env: String?) -> Data {
        Data(("---\nname: builder\nrole: builder\n" + (env.map { "env: \($0)\n" } ?? "") + "---\nBuild it.\n").utf8)
    }

    private func parse(_ env: String?) -> Result<AgentProfile, AgentProfileStore.ParseError> {
        AgentProfileStore.parse(name: "builder", data: profileText(env))
    }

    @Test("a strict name reads; a lowercase, spaced, digit-first or overlong one doesn't")
    func grammar() {
        for name in ["NPM_TOKEN", "A", "_X", "PYPI_PASSWORD_2", String(repeating: "A", count: 64)] {
            #expect(RoleEnv.refusal(name) == nil, "\(name)")
        }
        for name in ["npm_token", "NPM TOKEN", "1TOKEN", "", "NPM-TOKEN", "NPMÉ", String(repeating: "A", count: 65)] {
            #expect(RoleEnv.refusal(name)?.contains("isn't an environment variable name") == true, "\(name)")
        }
    }

    @Test("every name the box sets or removes is refused, GH_TOKEN and GH_CONFIG_DIR included, saying why")
    func boxNamesRefused() {
        for name in ["PATH", "HOME", "TMPDIR", "SHELL", "ZDOTDIR", "BASH_ENV", "ENV", "SSH_ASKPASS", "GH_TOKEN", "GH_CONFIG_DIR",
                     "GIT_CONFIG_COUNT", "GIT_CONFIG_KEY_0", "IRIS_SANDBOXED", "IRIS_CHECKOUTS", "XDG_CACHE_HOME",
                     "DYLD_INSERT_LIBRARIES", "LD_PRELOAD"] {
            #expect(RoleEnv.refusal(name) == "`\(name)` can't be passed: the role sandbox sets this", "\(name)")
        }
        // Code-loading variables run inside the same box and undo nothing, so they aren't refused (planner).
        for name in ["NODE_OPTIONS", "PYTHONSTARTUP", "NPM_TOKEN", "GITHUB_PAT", "ENVIRONMENT"] { #expect(RoleEnv.refusal(name) == nil, "\(name)") }
    }

    @Test("the refusal list covers every variable hostSpawn and roleBox set, change or remove, judged or not, every switch open")
    func refusalCoversWhatTheBoxSets() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("iris-1847-\(UUID().uuidString)")
        let ws = root.appendingPathComponent("ws")
        try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = IrisPaths.realPath(ws.path)
        let routing = root.appendingPathComponent("routing").path
        // As an app started from a terminal would have it, with every variable the spawn or the box might touch.
        let base = ["PATH": "/usr/bin:/bin", "HOME": "/Users/x", "SHELL": "/bin/zsh", "ZDOTDIR": "/Users/x", "BASH_ENV": "/x",
                    "ENV": "/x", "TMPDIR": "/var/folders/x/T/", "LANG": "en_US.UTF-8", "USER": "x"]
        var touchedAll: Set<String> = []
        let spawns = [
            ToolExecutor.hostSpawn("true", restrictedPath: nil, base: base),
            ToolExecutor.hostSpawn("true", restrictedPath: nil, base: base, gitIdentityRepos: ["o/r"], gitIdentityRoutingPath: routing),
            ToolExecutor.hostSpawn("true", restrictedPath: nil, base: base, gitIdentityRepos: ["o/r"], gitIdentityRoutingPath: routing,
                                   judged: .init(path: ["/usr/bin", "/bin"], workspace: workspace)),
        ]
        for (n, spawned) in spawns.enumerated() {
            guard case .boxed(let spawn, let run) = ToolExecutor.roleBox(
                spawned, workspace: workspace, routingPath: routing, shims: root.appendingPathComponent("shims-\(n)"),
                github: .init(token: "ghp_fake_1847_token", checkouts: root.appendingPathComponent("iris-checkouts/c\(n)").path)) else {
                Issue.record("spawn \(n) not boxed"); continue
            }
            defer { try? FileManager.default.removeItem(at: run) }
            let after = spawn.environment
            touchedAll.formUnion(after.keys.filter { after[$0] != base[$0] })
            touchedAll.formUnion(base.keys.filter { after[$0] == nil })
        }
        for name in ["GIT_CONFIG_COUNT", "IRIS_SANDBOXED", "ZDOTDIR", "SSH_ASKPASS", "GH_TOKEN"] {
            #expect(touchedAll.contains(name), "the probe saw \(name) set: \(touchedAll.sorted())")
        }
        for name in touchedAll { #expect(RoleEnv.refusal(name) != nil, "the spawn or the box sets \(name), and a profile could pass it") }
    }

    @Test("env: reads as a list of names, each once; a refused name, a scalar or too many names don't read")
    func parsing() throws {
        #expect(try parse(nil).get().env == [])
        #expect(try parse("[NPM_TOKEN, PYPI_TOKEN, NPM_TOKEN]").get().env == ["NPM_TOKEN", "PYPI_TOKEN"])
        guard case .failure(let refused) = parse("[NPM_TOKEN, GH_TOKEN]") else { Issue.record("GH_TOKEN read"); return }
        #expect(refused.message == "env: `GH_TOKEN` can't be passed: the role sandbox sets this")
        guard case .failure(let scalar) = parse("NPM_TOKEN") else { Issue.record("a scalar read"); return }
        #expect(scalar.message == "env must be a list of names")
        let many = "[" + (0...RoleEnv.maxNames).map { "S\($0)" }.joined(separator: ", ") + "]"
        guard case .failure(let tooMany) = parse(many) else { Issue.record("17 names read"); return }
        #expect(tooMany.message == "env names at most 16 secrets")
    }

    @Test("the snapshot keeps the names, and one saved before env existed reads as none (Invariant 1)")
    func snapshot() throws {
        let snap = try parse("[NPM_TOKEN]").get().snapshot
        let round = try JSONDecoder().decode(AgentProfileSnapshot.self, from: try JSONEncoder().encode(snap))
        #expect(round.env == ["NPM_TOKEN"] && round.profile.env == ["NPM_TOKEN"])
        let old = try JSONDecoder().decode(AgentProfileSnapshot.self,
                                           from: Data(#"{"name":"builder","prompt":"Build it.","contentHash":"h","github":true}"#.utf8))
        #expect(old.env == [] && old.github)
    }

    @Test("the editor's edit writes env: as a list, an empty one removes the key, and a refused name isn't saved")
    func rewrite() throws {
        let text = String(decoding: profileText(nil), as: UTF8.self)
        let on = try AgentProfileStore.rewriting(text, with: ProfileEdit(env: ["NPM_TOKEN", "PYPI_TOKEN"])).get()
        #expect(on.contains("env: [NPM_TOKEN, PYPI_TOKEN]\n"))
        #expect(try AgentProfileStore.parse(name: "builder", data: Data(on.utf8)).get().env == ["NPM_TOKEN", "PYPI_TOKEN"])
        #expect(try AgentProfileStore.rewriting(on, with: ProfileEdit(env: [])).get() == text)
        #expect(AgentProfileStore.validate(ProfileEdit(env: ["PATH"])) == "`PATH` can't be passed: the role sandbox sets this")
        #expect(AgentProfileStore.validate(ProfileEdit(env: ["NPM_TOKEN"])) == nil)
        #expect(AgentProfileEditorSheet.envNames(" NPM_TOKEN,PYPI_TOKEN  NPM_TOKEN ") == ["NPM_TOKEN", "PYPI_TOKEN"])
    }

    @Test("roleBox sets a passed name after the strip, never a refused one, and the withheld note doesn't name it")
    func roleBoxPassing() throws {
        let ws = FileManager.default.temporaryDirectory.appendingPathComponent("iris-1847-ws-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: ws) }
        let shims = FileManager.default.temporaryDirectory.appendingPathComponent("iris-1847-shims-\(UUID().uuidString)")
        // As an app started from a terminal would have it: its own copies of a token and of the passed name.
        let inherited = ["PATH": "/usr/bin:/bin", "NPM_TOKEN": "inherited", "OTHER_TOKEN": "inherited"]
        guard case .boxed(let spawn, let run) = ToolExecutor.roleBox(
            (executable: "/bin/zsh", arguments: ["-c", "true"], environment: inherited), workspace: IrisPaths.realPath(ws.path),
            routingPath: nil, shims: shims, passing: ["NPM_TOKEN": "npm_passed_value", "PATH": "/evil", "GIT_CONFIG_COUNT": "0"]) else {
            Issue.record("not boxed"); return
        }
        defer { try? FileManager.default.removeItem(at: run) }
        #expect(spawn.environment["NPM_TOKEN"] == "npm_passed_value", "the passed value, not the inherited one")
        #expect(spawn.environment["OTHER_TOKEN"] == nil, "an inherited secret is still stripped")
        #expect(spawn.environment["PATH"]?.contains("/evil") == false && spawn.environment["GIT_CONFIG_COUNT"] != "0")
        #expect(ToolExecutor.withheldNotice(inherited, supplied: spawn.environment)?.contains("NPM_TOKEN") == false)
        #expect(ToolExecutor.withheldNotice(inherited, supplied: spawn.environment)?.contains("OTHER_TOKEN") == true)
    }

    @Test("a value of 8 or more characters comes out of a result as its name, longest first; a shorter one is left")
    func scrub() {
        let values = ["NPM_TOKEN": "abcdefgh12345678", "INNER": "abcdefgh", "PIN": "1234"]
        #expect(RoleEnv.scrubbing("a abcdefgh12345678 b abcdefgh c 1234", values) == "a [secret NPM_TOKEN] b [secret INNER] c 1234")
        // As SecretScrub spells it: base64, hex and percent-encoded copies come out too (the planner's review).
        let value = "npm_s3cret/value+1847"
        let b64 = Data(value.utf8).base64EncodedString()
        let hex = value.utf8.map { String(format: "%02x", $0) }.joined()
        let pct = value.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
        let out = RoleEnv.scrubbing("\(b64) \(hex) \(pct)", ["NPM_TOKEN": value])
        #expect(out == "[secret NPM_TOKEN] [secret NPM_TOKEN] [secret NPM_TOKEN]", "\(out)")
    }

    @Test("names split into those with a value and those without; the missing note names them, the other names none")
    func splitAndNote() {
        let found = RoleEnv.split(["B_TOKEN", "A_TOKEN", "C_TOKEN", "PATH"], stored: ["A_TOKEN": "x", "C_TOKEN": ""])
        #expect(found.values == ["A_TOKEN": "x"] && found.missing == ["B_TOKEN", "C_TOKEN"], "an empty value is no value; PATH never")
        #expect(RoleEnv.missingNotice([]) == nil)
        #expect(RoleEnv.missingNotice(["B_TOKEN"])?.contains("B_TOKEN (no value set in Settings → Models → Secrets for agent profiles)") == true)
        #expect(!RoleEnv.notThisTurnNotice.contains("TOKEN"))
    }

    @Test("the engine's executor reads the names from the profile snapshot, with the delegating root's, none without")
    @MainActor
    func engineWiresTheNames() async throws {
        let state = AppState(store: try ConversationStore.inMemory(), tier2Provisioning: .provisioned, tier3Provisioning: .provisioned,
                             createIfEmpty: false, emitLaunchNotices: false)
        let with = state.createNewConversation(isBackground: false, select: false)
        let bare = state.createNewConversation(isBackground: false, select: false)
        state.conversations[state.conversations.firstIndex { $0.id == with }!].agentProfileSnapshot = try parse("[NPM_TOKEN]").get().snapshot
        let engine = IrisEngine(state: state, tier: .medium, client: FakeLLMClient(responses: []), retryDelays: [], protectionEnabled: false)
        let seam = try #require(await engine.executor.roleEnvNames)
        #expect(await seam(with) == ["NPM_TOKEN"])
        #expect(await seam(bare) == [])
        #expect(await seam(UUID()) == [])
        let child = UUID()
        state.linkDelegate(child, of: with)
        #expect(await seam(child) == ["NPM_TOKEN"], "a subagent gets its delegating conversation's names")
    }

    @Test("the editor and Settings say every session of the profile gets them, and that the scrub is a convenience")
    func wording() {
        #expect(AgentProfileEditorSheet.envRisk.contains("Every session using this profile gets them"))
        #expect(AgentProfileEditorSheet.envRisk.contains("convenience, not a guarantee"))
        #expect(AgentProfileEditorSheet.envText.contains("your own turns") && AgentProfileEditorSheet.envText.contains("Network"))
        #expect(RoleEnvSecretsSection.caption.contains("Every session of a profile that names one gets it"))
    }

    @Test("a value already in the item at launch is known to the guest-bound scrub before any command reads it (the planner's review)")
    @MainActor
    func launchReadHoldsValues() {
        let keychain = KeychainManager(serviceSuffix: ".test-\(UUID().uuidString)", inMemory: true)
        keychain.updateSecrets(service: RoleEnv.keychainService) { $0["NPM_TOKEN"] = "npm_launch_value_1847" }
        keychain.forgetHeldSecretValuesForTesting()
        let suite = "iris-1847-\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suite)!
        defer {
            store.removePersistentDomain(forName: suite)
            IrisDefaults.removeSuiteFile(named: suite, in: IrisDefaults.preferencesDirectory)
        }
        let config = ConfigManager(store: store, guardedSecrets: keychain)
        #expect(config.knownSecretValues.contains("npm_launch_value_1847"))
    }

    @Test("the secrets section reads the Keychain and the profiles outside body, so typing a value reads neither (the minder)")
    func secretsSectionBodyReadsNothing() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/IrisKit/RoleEnvSecretsSection.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        let body = try #require(source.range(of: "var body: some View {").flatMap { start in
            source.range(of: "\n    }\n", range: start.upperBound..<source.endIndex).map { source[start.lowerBound..<$0.lowerBound] }
        })
        #expect(!body.contains("keychain.") && !body.contains("store.list"), "\(body)")
        #expect(source.contains(".onChange(of: profilesRevision)"), "a profile edit refreshes the names")
    }
}
