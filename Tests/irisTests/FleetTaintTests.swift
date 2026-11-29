import Testing
import Foundation
@testable import IrisKit

/// #1420 (Brian, planner): a reviewer that fetches another fleet role's work on a collaborators-only repository keeps
/// its saved build and test prefixes on an unattended loop turn. Every other consequence of taint stays.
@MainActor
@Suite("fleet-code taint (#1420)")
struct FleetTaintTests {
    // MARK: the repository's collaborators-only mark

    private func policy(_ until: String?, strangersCanWrite: Bool? = false, repo: String = "sackheads/iris") -> VCSPolicyStore.Policy {
        var p = VCSPolicyStore.Policy.defaults
        p.repos = [repo: .init(strangersCanWrite: strangersCanWrite, collaboratorsOnlyUntil: until)]
        return p
    }

    private func utc(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

    @Test("collaborators-only holds strictly before its date, from midnight UTC; a missing or bad date, or none marked, is open")
    func dates() {
        let p = policy("2027-04-28")
        #expect(p.collaboratorsOnly("sackheads/iris", now: utc("2027-04-27T23:59:59Z")))
        #expect(p.collaboratorsOnly("SACKHEADS/Iris", now: utc("2027-04-27T12:00:00Z")), "the repository compares ignoring case")
        #expect(!p.collaboratorsOnly("sackheads/iris", now: utc("2027-04-28T00:00:00Z")), "the day itself is already open")
        #expect(!p.collaboratorsOnly("sackheads/iris", now: utc("2027-05-01T00:00:00Z")))
        #expect(!policy(nil).collaboratorsOnly("sackheads/iris", now: utc("2026-01-01T00:00:00Z")), "no date")
        #expect(!policy("28/04/2027").collaboratorsOnly("sackheads/iris", now: utc("2026-01-01T00:00:00Z")), "a date that doesn't read")
        #expect(!policy("2099-01-01", strangersCanWrite: true).collaboratorsOnly("sackheads/iris", now: Date()))
        #expect(!policy("2099-01-01", strangersCanWrite: nil).collaboratorsOnly("sackheads/iris", now: Date()), "unmarked is open")
        #expect(!policy("2099-01-01").collaboratorsOnly("someone/else", now: Date()))
        #expect(!VCSPolicyStore.Policy.defaults.collaboratorsOnly("sackheads/iris", now: Date()))
        #expect(policy("2027-04-28").collaboratorsOnlyLapsed("sackheads/iris", now: utc("2027-04-28T00:00:00Z")))
        #expect(!policy("2027-04-28").collaboratorsOnlyLapsed("sackheads/iris", now: utc("2027-04-27T00:00:00Z")))
    }

    @Test("a policy file holding only the repos mark keeps the default protected paths (the planner's kit review)")
    func reposOnlyFileKeepsDefaults() throws {
        let file = #"{"repos": {"sackheads/iris": {"strangersCanWrite": false, "collaboratorsOnlyUntil": "2099-01-01"}}}"#
        let p = try JSONDecoder().decode(VCSPolicyStore.Policy.self, from: Data(file.utf8))
        #expect(p.protectedPaths == VCSPolicyStore.Policy.defaults.protectedPaths)
        #expect(p.collaboratorsOnly("sackheads/iris", now: Date()))
        let empty = try JSONDecoder().decode(VCSPolicyStore.Policy.self, from: Data(#"{"protectedPaths": []}"#.utf8))
        #expect(empty.protectedPaths.isEmpty, "an explicit empty list is the owner's choice and is kept")
    }

    @Test("a policy file from before #1420 decodes, with no repository marked")
    func oldPolicyDecodes() throws {
        let old = #"{"protectedPaths": [".github/workflows/"]}"#
        let p = try JSONDecoder().decode(VCSPolicyStore.Policy.self, from: Data(old.utf8))
        #expect(p.repos == nil && !p.collaboratorsOnly("sackheads/iris", now: Date()))
    }

    // MARK: the taint's kind

    @MainActor
    @Test("fleet code taints a clean conversation as fleet-only and keeps it so; any other outside text ends it for good")
    func kinds() {
        let state = AppState(createIfEmpty: false, emitLaunchNotices: false)
        func fresh() -> UUID { state.createNewConversation(isBackground: false, select: false) }
        func kind(_ id: UUID) -> (Bool, Bool) {
            let c = state.conversations.first { $0.id == id }!
            return (c.hasUntrustedToolOutput, c.taintIsFleetCodeOnly)
        }
        let a = fresh()
        state.markConversationReadUntrusted(a, source: .fleetCode)
        #expect(kind(a) == (true, true))
        state.markConversationReadUntrusted(a, source: .fleetCode)
        #expect(kind(a) == (true, true), "more fleet code keeps it")
        state.markConversationReadUntrusted(a)
        #expect(kind(a) == (true, false), "other outside text ends it")
        state.markConversationReadUntrusted(a, source: .fleetCode)
        #expect(kind(a) == (true, false), "for good")
        let b = fresh()
        state.markConversationReadUntrusted(b)
        state.markConversationReadUntrusted(b, source: .fleetCode)
        #expect(kind(b) == (true, false), "fleet code after other text never relaxes")
    }

    @Test("a conversation stored before #1420 reads as full taint (Invariant 1)")
    func oldConversationDecodes() throws {
        let c = Conversation(title: "old")
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(c)) as! [String: Any]
        json["taintIsFleetCodeOnly"] = nil
        json["hasUntrustedToolOutput"] = true
        let decoded = try JSONDecoder().decode(Conversation.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(decoded.hasUntrustedToolOutput && !decoded.taintIsFleetCodeOnly)
    }

    @Test("the kind survives the store, and an older row (NULL) reads false")
    func storeRoundTrip() throws {
        let store = try ConversationStore.inMemory()
        let app = AppState(store: store)
        app.conversations.removeAll()
        let id = app.createNewConversation(select: false)
        app.markConversationReadUntrusted(id, source: .fleetCode)
        app.flushSave()
        #expect(try store.loadAll().conversations.first { $0.id == id }?.taintIsFleetCodeOnly == true)
        try store.rawWrite("UPDATE conversations SET taintIsFleetCodeOnly = NULL WHERE id = ?", arguments: [id.uuidString])
        let reloaded = try store.loadAll().conversations.first { $0.id == id }
        #expect(reloaded?.hasUntrustedToolOutput == true && reloaded?.taintIsFleetCodeOnly == false)
        // A taint value that doesn't read loads tainted, and fully, whatever the fleet column says (dev-2's review).
        try store.rawWrite("UPDATE conversations SET taintIsFleetCodeOnly = 1, hasUntrustedToolOutput = 'garbled' WHERE id = ?",
                           arguments: [id.uuidString])
        let garbled = try store.loadAll().conversations.first { $0.id == id }
        #expect(garbled?.hasUntrustedToolOutput == true && garbled?.taintIsFleetCodeOnly == false)
    }

    // MARK: what it relaxes

    private func setUp() throws -> (AppState, URL) {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("iris-1420-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let state = AppState(store: try ConversationStore.inMemory(), tier2Provisioning: .provisioned, tier3Provisioning: .provisioned,
                             createIfEmpty: false, emitLaunchNotices: false)
        state.permissions = PermissionManager(paths: IrisPaths(root: root.appendingPathComponent("iris-home")))
        state.autoApproveTools = false
        state.vibecopEnabledOverride = false
        state.permissions.allowGlobally([PermissionRule(toolName: "run_command", details: "swift test", match: .prefix),
                                         PermissionRule(toolName: "run_command", details: "swift build", match: .prefix),
                                         PermissionRule(toolName: "run_command", details: "git log", match: .prefix)])
        return (state, root)
    }

    @MainActor
    private func looping(_ state: AppState, fleetOnly: Bool?) -> UUID {
        let id = state.createNewConversation(isBackground: false, select: false)
        let idx = state.conversations.firstIndex { $0.id == id }!
        state.conversations[idx].loop = ConversationLoop(prompt: "review", intervalSeconds: 600, cap: 5, unattended: true)
        if let fleetOnly { state.markConversationReadUntrusted(id, source: fleetOnly ? .fleetCode : .outside) }
        return id
    }

    @MainActor
    private func allowed(_ state: AppState, _ id: UUID, _ command: String, root: URL, tick: Bool = true) async -> Bool {
        let source = await UnattendedLoop.$turn.withValue(tick) {
            await state.requestApprovalSource(toolName: "run_command", details: command, args: ["command": .string(command)],
                                              workspace: root.path, conversationId: id, isOwner: true)
        }
        if case .allowlist? = source { return true }
        return false
    }

    @MainActor
    @Test("fleet-only taint keeps the build and test prefixes, with any arguments, and no other prefix")
    func relaxesBuildAndTestOnly() async throws {
        let (state, root) = try setUp(); defer { try? FileManager.default.removeItem(at: root) }
        let fleet = looping(state, fleetOnly: true), full = looping(state, fleetOnly: false)
        #expect(await allowed(state, fleet, "swift test --no-parallel", root: root))
        #expect(await allowed(state, fleet, "swift build --target IrisKit", root: root))
        #expect(!(await allowed(state, fleet, "git log --oneline", root: root)), "another prefix still needs an exact rule")
        #expect(!(await allowed(state, full, "swift test --no-parallel", root: root)), "full taint: exact rules only, as before")
    }

    @MainActor
    @Test("a delegate's root counts: a fleet-only delegate of a fully tainted root gets exact rules only")
    func delegationRootCounts() async throws {
        let (state, root) = try setUp(); defer { try? FileManager.default.removeItem(at: root) }
        let parent = looping(state, fleetOnly: false)
        let child = state.createNewConversation(isSubagent: true, isBackground: false, select: false)
        state.linkDelegate(child, of: parent)
        state.markConversationReadUntrusted(child, source: .fleetCode)
        #expect(!(await allowed(state, child, "swift test", root: root)))
    }

    // MARK: what a vcs call finds

    final class PRRecorder: GitHubTransport, @unchecked Sendable {
        let headRef: String, headRepo: String, baseRepo: String, status: Int
        init(headRef: String = "agent/dev-b/fix-1", headRepo: String = "sackheads/iris", baseRepo: String = "sackheads/iris", status: Int = 200) {
            self.headRef = headRef; self.headRepo = headRepo; self.baseRepo = baseRepo; self.status = status
        }
        func send(_ request: URLRequest, bearer: String) async throws -> (Data, HTTPURLResponse) {
            let sha = String(repeating: "a", count: 40)
            let reply: [String: Any] = ["number": 5, "title": "t", "state": "open", "draft": true, "body": "b",
                                        "head": ["ref": headRef, "sha": sha, "repo": ["full_name": headRepo]],
                                        "base": ["ref": "main", "sha": sha, "repo": ["full_name": baseRepo]]]
            return (try JSONSerialization.data(withJSONObject: reply),
                    HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }

    private func client(_ transport: GitHubTransport) -> GitHubProxyClient {
        let keychain = KeychainManager(serviceSuffix: ".test-\(UUID().uuidString)")
        keychain.replaceSecrets(["token": "ghp_TestToken1234567890abcdef"], service: KeychainManager.githubService)
        return GitHubProxyClient(keychain: keychain, isRepoAllowed: { $0 == "sackheads/iris" }, transport: transport)
    }

    private func store(_ p: VCSPolicyStore.Policy?) throws -> VCSPolicyStore {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("iris-1420-policy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("vcs-policy.json")
        if let p { try JSONEncoder().encode(p).write(to: file) }
        return VCSPolicyStore(file: file)
    }

    private func probe(branch: String? = nil, pr: Int? = nil, caller: VCSTool.Caller = .role("dev-a"),
                       transport: GitHubTransport = PRRecorder(), policy p: VCSPolicyStore.Policy? = nil) async throws -> VCSTool.FleetProbe {
        let probe = VCSTool.FleetProbe()
        let policyStore = try store(p ?? policy("2099-01-01"))
        let c = client(transport)
        await VCSTool.$fleetProbe.withValue(probe) {
            await VCSTool.probeFleet(repo: "sackheads/iris", caller: caller, client: c, policy: policyStore, branch: branch, pr: pr)
        }
        return probe
    }

    @Test("another role's agent/ branch, or a same-repository PR from one, on a collaborators-only repository is fleet code")
    func fleetCode() async throws {
        #expect(try await probe(branch: "agent/dev-b/fix-1").fleetCode)
        #expect(try await probe(pr: 5).fleetCode)
    }

    @Test("a fork's PR, a non-agent head, one's own branch, the owner, an open repository, a lapsed mark and an API error are full taint")
    func fullTaint() async throws {
        #expect(!(try await probe(pr: 5, transport: PRRecorder(headRepo: "stranger/iris")).fleetCode), "a fork")
        #expect(!(try await probe(pr: 5, transport: PRRecorder(headRepo: "other/iris", baseRepo: "other/iris")).fleetCode),
                "GitHub answered for another repository (a rename's redirect): not this repository's PR")
        #expect(!(try await probe(pr: 5, transport: PRRecorder(headRef: "feature")).fleetCode), "not an agent's branch")
        #expect(!(try await probe(branch: "feature").fleetCode))
        #expect(!(try await probe(branch: "agent/dev-a/mine").fleetCode), "its own role's branch")
        #expect(!(try await probe(branch: "agent/dev-b/fix-1", caller: .owner).fleetCode), "the owner has no fleet role")
        #expect(!(try await probe(branch: "agent/dev-b/fix-1", policy: policy("2099-01-01", strangersCanWrite: true)).fleetCode))
        let lapsed = try await probe(branch: "agent/dev-b/fix-1", policy: policy("2020-01-01"))
        #expect(!lapsed.fleetCode && lapsed.lapsedRepo == "sackheads/iris", "a past date: full taint, and a notice")
        #expect(!(try await probe(pr: 5, transport: PRRecorder(status: 500)).fleetCode), "GitHub couldn't say")
    }

    @Test("pr_view of a fleet PR keeps fleet-only; on an open repository it's full taint")
    func prView() async throws {
        let fleetPolicy = try store(policy("2099-01-01")), openPolicy = try store(policy("2099-01-01", strangersCanWrite: true))
        for (store, expected) in [(fleetPolicy, true), (openPolicy, false)] {
            let probe = VCSTool.FleetProbe()
            let c = client(PRRecorder())
            _ = await VCSTool.$fleetProbe.withValue(probe) {
                await VCSTool.$caller.withValue(.role("dev-a")) {
                    await VCSTool.execute(args: ["action": .string("pr_view"), "repo": .string("sackheads/iris"), "pr": .int(5)],
                                          client: c, policy: store)
                }
            }
            #expect(probe.fleetCode == expected)
        }
    }

    @Test("through a real turn, a role's pr_view of a fleet PR leaves fleet-only taint; of a fork's PR, full")
    func prViewThroughATurn() async throws {
        for (headRepo, fleetOnly) in [("sackheads/iris", true), ("stranger/iris", false)] {
            let app = AppState()
            app.conversations.removeAll()
            let id = UUID()
            app.createNewConversation(id: id)
            let idx = try #require(app.conversations.firstIndex { $0.id == id })
            app.conversations[idx].role = "dev-a"
            let call = FunctionCall(name: VCSTool.name, args: ["action": .string("pr_view"), "repo": .string("sackheads/iris"), "pr": .int(5)])
            let part = Part(text: nil, functionCall: call, functionResponse: nil, thought_signature: nil, thoughtSignature: nil)
            let model = FakeLLMClient(responses: [
                GeminiResponse(candidates: [Candidate(content: Content(role: "model", parts: [part]))], usageMetadata: nil),
                GeminiResponse(candidates: [Candidate(content: Content(role: "model", parts: [Part(text: "ok")]))], usageMetadata: nil),
            ])
            let engine = IrisEngine(state: app, tier: .medium, principal: .main, client: model, retryDelays: [],
                                    protectionEnabled: false, sessionPeerCount: 0, githubToolsEnabled: true)
            let scoped = VCSTool.Scoped(client: client(PRRecorder(headRepo: headRepo)), mirror: .shared, policy: try store(policy("2099-01-01")))
            try await VCSTool.$scoped.withValue(scoped) {
                let turn = Task { await engine.processInput("go", source: "UI", conversationId: id) }
                try await value(of: turn)
            }
            let c = try #require(app.conversations.first { $0.id == id })
            #expect(c.hasUntrustedToolOutput && c.taintIsFleetCodeOnly == fleetOnly, "head in \(headRepo)")
        }
    }
}
