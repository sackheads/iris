import Testing
import Foundation
@testable import IrisKit

/// #1429 slice 2: a `.main` turn whose agent profile names a model runs on it, by the subagent route checks, and nothing
/// else inherits it. Config is an isolated `ConfigManager(store:)` with an in-memory Keychain (Invariant 7); the routed
/// client is the engine's injected factory, so every call says which client it went to.
@MainActor
@Suite("A profile's model routes its conversation's turns, and nothing else (#1429 slice 2)", .timeLimit(.minutes(1)))
struct ProfileTurnRouteTests {
    struct Rig {
        let app: AppState
        let id: UUID
        let config: ConfigManager
        let primary: CapturingLLMClient
        let routed: RoutedClients
        let suite: String
        let root: URL
        func tearDown() {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            IrisDefaults.removeSuiteFile(named: suite, in: IrisDefaults.preferencesDirectory)
            try? FileManager.default.removeItem(at: root)
        }
    }

    /// A routed client that, like `LLMClient(route:)`, says it is the route's provider (#1455's tag).
    final class RoutedClient: LLMClientProtocol, @unchecked Sendable {
        let inner = CapturingLLMClient(reply: "routed")
        let producerId: String?
        init(_ route: ProviderRoute) { producerId = route.providerId }
        func generateContent(request: GeminiRequest, tier: ModelTier) async throws -> GeminiResponse {
            var response = try await inner.generateContent(request: request, tier: tier)
            // Some usage, so a routed round's cost is recorded (#1429 slice 3).
            response.usageMetadata = UsageMetadata(promptTokenCount: 1_000, candidatesTokenCount: 100, totalTokenCount: 1_100)
            return response
        }
    }

    /// Every client the routed factory made, with the route it was made for.
    final class RoutedClients: @unchecked Sendable {
        private let lock = NSLock()
        private var made: [(route: ProviderRoute, client: RoutedClient)] = []
        var all: [(route: ProviderRoute, client: RoutedClient)] { lock.withLock { made } }
        var calls: Int { all.reduce(0) { $0 + $1.client.inner.requests.count } }
        func make(_ route: ProviderRoute) -> any LLMClientProtocol {
            let client = RoutedClient(route)
            lock.withLock { made.append((route, client)) }
            return client
        }
    }

    private func rig(profileModel: String = "local-ollama/gemma4:12b") throws -> Rig {
        let suite = "iris-1429s2-\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suite)!
        store.removePersistentDomain(forName: suite)
        let config = ConfigManager(store: store, guardedSecrets: KeychainManager(serviceSuffix: ".test-\(UUID().uuidString)", inMemory: true))
        config.primaryProvider = LLMProvider.gemini.rawValue
        config.geminiAuthMode = GeminiAuthMode.adc.rawValue
        try config.saveSubagentEndpoint(ProviderEndpoint(id: "local-ollama", name: "Ollama", baseURL: "http://localhost:11434/v1",
                                                         models: ["gemma4:12b"], needsKey: false), key: "")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("iris-1429s2-\(UUID().uuidString)")
        let profiles = AgentProfileStore(paths: IrisPaths(root: root))
        try FileManager.default.createDirectory(at: profiles.directory, withIntermediateDirectories: true)
        try Data("---\nmodel: \(profileModel)\n---\nReview carefully.\n".utf8).write(to: profiles.directory.appendingPathComponent("reviewer.md"))
        let app = AppState(store: try ConversationStore.inMemory(), tier2Provisioning: .provisioned, tier3Provisioning: .provisioned,
                           createIfEmpty: false, emitLaunchNotices: false)
        app.agentProfiles = profiles
        let id = app.createNewConversation(isBackground: false, select: true)
        app.applyAgentProfile("reviewer", toExisting: id)
        let routed = RoutedClients()
        let primary = CapturingLLMClient(reply: "primary")
        let engine = IrisEngine(state: app, tier: .medium, client: primary, retryDelays: [], protectionEnabled: false,
                                sessionPeerCount: 0, subagentConfig: config, routedClient: { routed.make($0) })
        app.installEngine(engine)
        return Rig(app: app, id: id, config: config, primary: primary, routed: routed, suite: suite, root: root)
    }

    private func messages(_ r: Rig) -> String {
        (r.app.conversations.first { $0.id == r.id }?.messages ?? []).map(\.content).joined(separator: "\n")
    }

    @Test("a profiled turn calls its route's client with the route's model; the primary isn't called",
          arguments: ["UI", IrisEngine.peerSource, IrisEngine.loopSource])
    func routes(source: String) async throws {
        let r = try rig(); defer { r.tearDown() }
        let engine: IrisEngine = r.app.engine
        await engine.processInput("hi", source: source, conversationId: r.id)
        #expect(r.routed.calls >= 1, "\(source): the routed client answered")
        #expect(r.routed.all.allSatisfy { $0.route.providerId == "local-ollama" && $0.route.model == "gemma4:12b" })
        #expect(r.primary.requests.isEmpty, "\(source): the primary was never called")
        // #1455: the reply is tagged with the provider that wrote it.
        let reply = r.app.conversations.first { $0.id == r.id }?.history.last { $0.role == "model" }
        #expect(reply?.producedBy == "local-ollama")
    }

    @Test("the PRI light and /model name the profile's model while it decides, and the tier's once /model is set")
    func shownModel() throws {
        let r = try rig(); defer { r.tearDown() }
        #expect(r.app.profileModel(for: r.id)?.model.text == "local-ollama/gemma4:12b")
        let facts = ModelLEDBar(config: r.config, conversationTier: r.app.effectiveTier(for: r.id),
                                conversationModel: r.app.profileModel(for: r.id)).primaryModelFacts()
        #expect(facts.contains { $0.label == "This conversation" && $0.value == "local-ollama/gemma4:12b (from agent profile `reviewer`)" })
        let idx = try #require(r.app.conversations.firstIndex { $0.id == r.id })
        r.app.conversations[idx].modelTier = .hard
        #expect(r.app.profileModel(for: r.id) == nil, "Fork A: /model decides")
    }

    /// #1429 slice 3: the routed turn's usage is recorded under the route, at its rate; this rig's route is a local
    /// server with no price family, so free, and the toolbar names the profile's model.
    @Test("a routed turn's cost is the route's: its bucket, its rate, and the toolbar's model")
    func routedCost() async throws {
        let r = try rig(); defer { r.tearDown() }
        r.app.priceBook = .snapshotOnly
        await r.app.engine!.processInput("hi", source: "UI", conversationId: r.id)
        let bucket = try #require(r.app.conversations.first { $0.id == r.id }?.tokenUsage.byModel.first)
        #expect(bucket.provider == "local-ollama" && bucket.model == "gemma4:12b")
        #expect(bucket.rateSource == .loopback)
        let cost = try #require(r.app.conversationCost(for: r.id, config: r.config))
        #expect(cost.model == "local-ollama/gemma4:12b" && cost.rate.source == .loopback)
    }

    /// #1429 slice 4 (b): a rename turn is the conversation's own `.main` turn, so it runs on the profile's model too.
    @Test("a rename turn in a profiled conversation runs on the profile's route")
    func renameTurnRoutes() async throws {
        let r = try rig(); defer { r.tearDown() }
        await r.app.engine!.processInput(IrisEngine.renameTriggerPrefix + " name this conversation", source: "System", conversationId: r.id)
        #expect(r.routed.calls >= 1 && r.primary.requests.isEmpty)
    }

    @Test("the conversation's own /model beats the profile's model: (Fork A)")
    func conversationTierWins() async throws {
        let r = try rig(); defer { r.tearDown() }
        let idx = try #require(r.app.conversations.firstIndex { $0.id == r.id })
        r.app.conversations[idx].modelTier = .hard
        await r.app.engine!.processInput("hi", source: "UI", conversationId: r.id)
        #expect(r.routed.calls == 0 && !r.primary.requests.isEmpty)
    }

    @Test("compaction sizes a routed turn's budget by the smaller of its model's window and the primary's, which summarises")
    func compactionWindow() {
        let gemini = LLMProvider.gemini.rawValue, anthropic = LLMProvider.anthropic.rawValue
        // A 1M-window route over a 200k primary: the primary must still be able to read what it summarises.
        #expect(IrisEngine.compactionWindow(routed: true, provider: gemini, model: "gemini-4-hydrogen",
                                            primaryProvider: anthropic, summaryModel: "claude-haiku-5-5") == 200_000)
        #expect(IrisEngine.compactionWindow(routed: true, provider: anthropic, model: "claude-sonnet-5-5",
                                            primaryProvider: gemini, summaryModel: "gemini-4-flash") == 200_000)
        // An unrouted turn is unchanged: its own model's window.
        #expect(IrisEngine.compactionWindow(routed: false, provider: gemini, model: "gemini-4-hydrogen",
                                            primaryProvider: anthropic, summaryModel: "claude-haiku-5-5") == 1_000_000)
    }

    @Test("a model that can't be used refuses the turn: no client is called, and the chat says why")
    func refusal() async throws {
        let r = try rig(profileModel: "deepseek/deepseek-v4-pro"); defer { r.tearDown() }
        await r.app.engine!.processInput("hi", source: "UI", conversationId: r.id)
        #expect(r.routed.calls == 0 && r.primary.requests.isEmpty, "never a fallback to another model")
        #expect(messages(r).contains("runs on `deepseek/deepseek-v4-pro`, which can't be used: No provider `deepseek`"))
    }

    @Test("a refused loop tick pauses the loop and raises one Inbox notice per loop")
    func refusedTickPauses() async throws {
        let r = try rig(profileModel: "deepseek/deepseek-v4-pro"); defer { r.tearDown() }
        r.app.startLoop(ConversationLoop(prompt: "p", intervalSeconds: 3600, cap: 5), in: r.id)
        await r.app.engine!.processInput("tick", source: IrisEngine.loopSource, conversationId: r.id)
        #expect(r.app.conversations.first { $0.id == r.id }?.loop?.paused == true)
        let open = try r.app.store.inbox.openItems()
        #expect(open.count == 1 && open.first?.title == "Loop paused: its model deepseek/deepseek-v4-pro isn't available")
        #expect(open.first?.responseMode == .notification)
        r.app.resumeLoop(for: r.id)
        await r.app.engine!.processInput("tick", source: IrisEngine.loopSource, conversationId: r.id)
        #expect(try r.app.store.inbox.openItems().count == 1, "the same loop says so once")
        #expect(r.routed.calls == 0 && r.primary.requests.isEmpty)
    }

    // MARK: leaks (the planner's row per principal and spawn path)

    private func route(_ r: Rig) throws -> ProviderRoute {
        try r.config.route(for: ModelRef(providerId: "local-ollama", model: "gemma4:12b")).get()
    }

    @Test("a turn of any other principal, started inside a routed one, runs on its own client",
          arguments: [Principal.subagent, .evaluator, .mcpGuest])
    func otherPrincipalsDontInherit(principal: Principal) async throws {
        let r = try rig(); defer { r.tearDown() }
        let other = r.app.createNewConversation(isBackground: true, select: false)
        let own = CapturingLLMClient(reply: "own")
        let engine = IrisEngine(state: r.app, tier: .medium, principal: principal, client: own, retryDelays: [],
                                protectionEnabled: false, sessionPeerCount: 0, subagentConfig: r.config,
                                routedClient: { r.routed.make($0) })
        let route = try route(r)
        await IrisEngine.$turnRoute.withValue(route) {
            await engine.processInput("go", source: "UI", conversationId: other)
        }
        #expect(r.routed.calls == 0, "\(principal): never the outer turn's route")
        // A bare guest engine runs no turn in a host conversation at all; the others run theirs on their own client.
        if principal != .mcpGuest { #expect(!own.requests.isEmpty, "\(principal) ran on its own client") }
    }

    @Test("background work a routed turn spawns with Task {} doesn't carry the route into another principal's turn")
    func unstructuredTaskDoesntLeak() async throws {
        let r = try rig(); defer { r.tearDown() }
        let other = r.app.createNewConversation(isBackground: true, select: false)
        let own = CapturingLLMClient(reply: "own")
        let engine = IrisEngine(state: r.app, tier: .medium, principal: .subagent, client: own, retryDelays: [],
                                protectionEnabled: false, sessionPeerCount: 0, subagentConfig: r.config,
                                routedClient: { r.routed.make($0) })
        let route = try route(r)
        let task = IrisEngine.$turnRoute.withValue(route) {
            Task { await engine.processInput("go", source: "UI", conversationId: other) }   // inherits the task-local
        }
        try await value(of: task, within: 20)
        #expect(!own.requests.isEmpty && r.routed.calls == 0)
    }

    @Test("a subagent with no provider gets its parent's route (Fork B); one with a provider gets that one")
    func subagentRoutes() async throws {
        let r = try rig(); defer { r.tearDown() }
        let engine: IrisEngine = r.app.engine
        let route = try route(r)
        let inherited = await IrisEngine.$turnRoute.withValue(route) {
            await engine.resolveSubagentRoute([:], effort: "medium", conversationId: r.id)
        }
        guard case .route(let got) = inherited else { Issue.record("must route"); return }
        #expect(got == route)
        let outside = await engine.resolveSubagentRoute([:], effort: "medium", conversationId: r.id)
        guard case .route(nil) = outside else { Issue.record("no route outside a routed turn"); return }
        let explicit = await IrisEngine.$turnRoute.withValue(route) {
            await engine.resolveSubagentRoute(["provider": .string("gemini")], effort: "medium", conversationId: r.id)
        }
        // Gemini is the primary here, always usable: the explicit provider routes there, never to the parent's route.
        guard case .route(let own) = explicit else { Issue.record("an explicit provider is its own decision"); return }
        #expect(own?.providerId == "gemini")
    }

    @Test("a job's transcript conversation never carries an agent profile, so a job turn is never routed (until one does)")
    func jobsCarryNoProfile() throws {
        let dir = PerfPaths.repoRoot().appendingPathComponent("Sources/IrisKit")
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { ($0.hasPrefix("Job") || $0.hasPrefix("RunJob")) && $0.hasSuffix(".swift") }
        #expect(!files.isEmpty)
        for f in files {
            let text = try String(contentsOf: dir.appendingPathComponent(f), encoding: .utf8)
            #expect(!text.contains("agentProfile"), "\(f) sets a profile: wire run.provider/run.model to its route first (#1429)")
        }
    }
}
