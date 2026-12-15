import Testing
import Foundation
import os
@testable import IrisKit

/// #1666: Vibecop's cloud model on a provider of its own (`vibecopCloudModelRef`), as #1662 gives the tier-3 guard, with
/// no local stand-in: a routed Vibecop that fails asks the person, and says why once per provider and model. Each test
/// has its own `ConfigManager` over its own suite (Invariant 7); no request leaves the process.
@MainActor
@Suite("Vibecop on its own provider (#1666)", .timeLimit(.minutes(1)))
struct VibecopProviderTests {
    private func settings(ref: String = "", engine: String = "cloud", guardRef: String = "") -> (ConfigManager, String) {
        let suite = "iris-vibecopprovider-\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suite)!
        store.removePersistentDomain(forName: suite)
        let config = ConfigManager(store: store)
        config.primaryProvider = LLMProvider.openai.rawValue
        // Gemini over ADC is credentialed with no key; Anthropic on Vertex with no project is not.
        config.geminiAuthMode = GeminiAuthMode.adc.rawValue
        config.anthropicAuthMode = AnthropicAuthMode.vertex.rawValue
        config.anthropicVertexProject = ""
        config.vibecopEngine = engine
        config.vibecopCloudModelRef = ref
        config.tier3CloudModelRef = guardRef
        return (config, suite)
    }

    private func teardown(_ suite: String) {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        IrisDefaults.removeSuiteFile(named: suite, in: IrisDefaults.preferencesDirectory)
    }

    private let keychain = KeychainManager(serviceSuffix: ".test-\(UUID().uuidString)")
    private let routed = CloudAuxiliaryEngine.vibecopRoutedRole

    nonisolated private static func reply(_ text: String) -> GeminiResponse {
        GeminiResponse(candidates: [Candidate(content: Content(role: "model", parts: [Part(text: text)]), finishReason: "STOP")],
                       usageMetadata: nil)
    }

    @Test("an empty ref, or a provider with no model yet, keeps Vibecop on the primary")
    func emptyRefIsPrimary() {
        for ref in ["", "gemini/", "  "] {
            let (config, suite) = settings(ref: ref); defer { teardown(suite) }
            #expect(VibecopOutage.activeRef(config) == nil, "\(ref)")
            #expect(CloudAuxiliaryEngine.guardRef(role: routed, config: config) == nil)
        }
    }

    @Test("a ref applies only to a cloud Vibecop: a local engine keeps judging locally")
    func onlyCloud() {
        let (config, suite) = settings(ref: "gemini/gemini-4-hydrogen", engine: "llama_cpp"); defer { teardown(suite) }
        #expect(VibecopOutage.activeRef(config) == nil)
        config.vibecopEngine = "cloud"
        #expect(VibecopOutage.activeRef(config) == "gemini/gemini-4-hydrogen")
    }

    @Test("Vibecop asks its routed role when it's a cloud Vibecop with a provider of its own, and its own role otherwise")
    func engineConfigPicksTheRole() {
        let (config, suite) = settings(ref: "gemini/gemini-4-hydrogen"); defer { teardown(suite) }
        #expect(VibecopService.engineConfig(config).role == routed)
        #expect(VibecopService.engineConfig(config).engineType == .cloud)
        config.vibecopCloudModelRef = ""
        #expect(VibecopService.engineConfig(config).role == "vibecop")
        config.vibecopCloudModelRef = "gemini/gemini-4-hydrogen"
        config.vibecopEngine = "ollama"
        #expect(VibecopService.engineConfig(config).role == "vibecop", "a local engine ignores the ref")
    }

    @Test("the routed role loads as Vibecop, not as an unknown role (dev-2's review)")
    func routedRoleIsVibecop() {
        #expect(ModelLoadPurpose(role: routed) == .vibecop)
        #expect(ModelLoadPurpose(role: "vibecop") == .vibecop)
    }

    @Test("every Vibecop Test button asks what Vibecop asks: the wizard's and Settings' (dev-2's review)")
    func testButtonsUseEngineConfig() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/IrisKit")
        for file in ["SetupWizardView.swift", "SettingsView.swift"] {
            let text = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
            #expect(!text.contains("AuxiliaryModelConfig(role: \"vibecop\""), "\(file) builds the plain role by hand")
        }
    }

    @Test("Vibecop's ref and the tier-3 guard's are independent")
    func independentOfTheGuard() {
        let (config, suite) = settings(ref: "gemini/gemini-4-hydrogen"); defer { teardown(suite) }
        #expect(CloudAuxiliaryEngine.guardRef(role: CloudAuxiliaryEngine.routedRole, config: config) == nil, "the guard's is unset")
        guard case .success(let ref)? = CloudAuxiliaryEngine.guardRef(role: routed, config: config) else {
            Issue.record("Vibecop's ref wasn't read"); return
        }
        #expect(ref.providerId == "gemini" && ref.model == "gemini-4-hydrogen")
        config.vibecopCloudModelRef = ""
        config.tier3CloudModelRef = "gemini/gemini-4-hydrogen"
        #expect(CloudAuxiliaryEngine.guardRef(role: routed, config: config) == nil, "the guard's ref doesn't move Vibecop")
    }

    @Test("the routed Vibecop sends only to its own provider and model, never the primary, and is probed (#1691)")
    func routesThere() async throws {
        let (config, suite) = settings(ref: "gemini/gemini-4-hydrogen"); defer { teardown(suite) }
        let seen = Locked<[String]>([])
        let transport: CloudAuxiliaryEngine.RoutedTransport = { route, _, model, _ in
            seen.mutate { $0.append("\(route.providerId)/\(model)") }
            return Self.reply("{\"decision\":\"APPROVE\",\"reason\":\"ok\"}")
        }
        let cloud = CloudAuxiliaryEngine.make(role: routed, config: config, keychain: keychain, transport: transport)
        #expect(cloud.crossProvider && cloud.healthProbe != nil, "#1691: probed, so its stand-in answers only for a provider that's down")
        _ = try await cloud.generate(prompt: "p", jsonSchema: nil)
        #expect(seen.value == ["gemini/gemini-4-hydrogen"])
        #expect(!CloudAuxiliaryEngine.make(role: "vibecop", config: config).crossProvider, "the primary's Vibecop role is unchanged")
    }

    @Test("a routed Vibecop whose provider fails throws; the only other request is the fixed-text probe to the same model, never a retry elsewhere (#1691)")
    func failureThrows() async {
        let (config, suite) = settings(ref: "gemini/gemini-4-hydrogen"); defer { teardown(suite) }
        let sent = Locked<[String]>([])
        let transport: CloudAuxiliaryEngine.RoutedTransport = { route, request, model, _ in
            let text = request.contents.first?.parts.first?.text ?? ""
            sent.mutate { $0.append("\(route.providerId)/\(model)|\(text == CloudAuxiliaryEngine.healthProbeText ? "probe" : "call")") }
            throw APIError(message: "upstream unavailable", statusCode: 503)
        }
        let cloud = CloudAuxiliaryEngine.make(role: routed, config: config, keychain: keychain, transport: transport)
        await #expect(throws: CloudAuxiliaryEngine.ProviderUnavailable.self) { _ = try await cloud.generate(prompt: "p", jsonSchema: nil) }
        #expect(sent.value == ["gemini/gemini-4-hydrogen|call", "gemini/gemini-4-hydrogen|probe"],
                "the call, then the probe that shows the provider is down; nothing on another provider or model")
    }

    @Test("a provider with no credentials is refused in Vibecop's name, and with the probe refused too it reads as down for credentials (#1668, #1691)")
    func refusalNamesVibecop() async {
        let (config, suite) = settings(ref: "anthropic/claude-haiku-5-5"); defer { teardown(suite) }
        let request = GeminiRequest(contents: [Content(role: "user", parts: [Part(text: "p")])], systemInstruction: nil, tools: nil)
        let send = CloudAuxiliaryEngine.routedSend(role: routed, config: config, fresh: false, keychain: keychain) { _, _, _, _ in Self.reply("x") }
        do {
            _ = try await send(request, nil)
            Issue.record("Anthropic on Vertex with no project was used")
        } catch {
            let text = (error as? LocalizedError)?.errorDescription ?? "\(error)"
            #expect(text.hasPrefix("Vibecop's provider (anthropic/claude-haiku-5-5) can't be used"), "\(text)")
        }
        let cloud = CloudAuxiliaryEngine.make(role: routed, config: config, keychain: keychain) { _, _, _, _ in Self.reply("x") }
        do {
            _ = try await cloud.generate(prompt: "p", jsonSchema: nil)
            Issue.record("Anthropic on Vertex with no project was used")
        } catch let down as CloudAuxiliaryEngine.ProviderUnavailable {
            #expect(down.credentials, "the fixed-text probe was refused the same way, so it's the credentials")
        } catch {
            Issue.record("expected ProviderUnavailable, got \(error)")
        }
    }

    @Test("an outage is said once per provider and model, afresh for another model, and again after a verdict ends it")
    func outageNoticeOncePerModel() async {
        let a = "gemini/model-\(UUID().uuidString)", b = "gemini/model-\(UUID().uuidString)"
        let said = Locked<[String]>([])
        let sink: @MainActor (String) -> Bool = { line in said.mutate { $0.append(line) }; return true }
        await VibecopOutage.failed(ref: a, reason: "HTTP 503", announce: sink)
        await VibecopOutage.failed(ref: a, reason: "HTTP 503", announce: sink)
        #expect(said.value == [VibecopOutage.text(named: a, reason: "HTTP 503")])
        await VibecopOutage.failed(ref: b, reason: "timeout", announce: sink)
        #expect(said.value.count == 2 && said.value[1].contains(b), "a model chosen mid-outage is said afresh")
        VibecopOutage.answered(ref: a)
        await VibecopOutage.failed(ref: a, reason: "HTTP 503", announce: sink)
        #expect(said.value.count == 3, "a verdict ended a's outage, so its next one is said")
        VibecopOutage.answered(ref: a); VibecopOutage.answered(ref: b)
    }

    private final class Flaky: AuxiliaryInferenceEngine, @unchecked Sendable {
        private let lock = NSLock()
        private var replies: [String?]
        private let failure: Error
        private(set) var calls = 0
        init(_ replies: [String?], failing failure: Error = APIError(message: "upstream unavailable", statusCode: 503)) {
            self.replies = replies; self.failure = failure
        }
        func loadModel(config: AuxiliaryModelConfig) async throws {}
        func unloadModel() async {}
        func generate(prompt: String, jsonSchema: String?) async throws -> String {
            let next = lock.withLock { calls += 1; return replies.isEmpty ? nil : replies.removeFirst() }
            guard let next else { throw failure }
            return next
        }
    }

    @Test("through evaluateAction: a failure is said, a verdict ends the outage, and the next failure is said again (dev-1's review)")
    func outageEndsOnAVerdict() async throws {
        let ref = "gemini/model-\(UUID().uuidString)"
        let (config, suite) = settings(ref: ref); defer { teardown(suite) }
        let health = GuardTierHealth()
        let said = Locked<[String]>([])
        health.announce = { line in said.mutate { $0.append(line) }; return true }
        let verdict = "{\"decision\":\"ESCALATE\",\"reason\":\"r\"}"
        let engine = Flaky([nil, verdict, nil])
        func ask() async {
            _ = try? await GuardTierHealth.$scoped.withValue(health) {
                try await AuxiliaryModelManager.$scopedEngines.withValue([routed: engine]) {
                    try await VibecopService.shared.evaluateAction(toolName: "run_command", details: "ls", workspace: nil,
                                                                   vibecopEnabled: true, settings: config)
                }
            }
        }
        await ask()
        #expect(said.value.count == 1, "the first failure is said")
        await ask()
        #expect(said.value.count == 1, "a verdict says nothing")
        await ask()
        #expect(said.value.count == 2, "the verdict ended the outage, so the next failure is said again")
        VibecopOutage.answered(ref: ref)
    }

    @Test("the notice names the model and provider as the person knows them, as #1668's does (the minder's pass)")
    func noticeUsesDisplayNames() {
        let (config, suite) = settings(ref: "gemini/gemini-4-hydrogen"); defer { teardown(suite) }
        let name = config.providerRegistry().first { $0.id == "gemini" }?.name ?? "gemini"
        #expect(VibecopOutage.displayName("gemini/gemini-4-hydrogen", config: config) == "gemini-4-hydrogen on \(name)")
        #expect(VibecopOutage.displayName("nope/m", config: config) == "m on nope", "an unknown provider keeps its id")
    }

    @Test("a routed Vibecop call is priced at its route, as #1688 prices the canary's (dev-1's review)")
    func routedVibecopIsPriced() throws {
        let (config, suite) = settings(ref: "gemini/gemini-4-hydrogen"); defer { teardown(suite) }
        let cloud = CloudAuxiliaryEngine.make(role: routed, config: config, keychain: keychain)
        let pricing = try #require(cloud.pricing())
        #expect(pricing.providerId == "gemini" && pricing.model == "gemini-4-hydrogen")
        #expect(CloudAuxiliaryEngine.make(role: "vibecop", config: config).pricing() == nil, "the primary's Vibecop is the run's weights")
    }

    // MARK: #1691 (Brian: "Fall back, loudly")

    /// The provider down by evidence the call can't cause: the only failure the stand-in answers for.
    private let down = CloudAuxiliaryEngine.ProviderUnavailable(provider: "Gemini", model: "m", detail: "unreachable.")

    private func judge(_ config: ConfigManager, engines: [String: AuxiliaryInferenceEngine], health: GuardTierHealth) async -> VibecopDecision? {
        try? await GuardTierHealth.$scoped.withValue(health) {
            try await AuxiliaryModelManager.$scopedEngines.withValue(engines) {
                try await VibecopService.shared.evaluateAction(toolName: "run_command", details: "ls", workspace: nil,
                                                               vibecopEnabled: true, settings: config)
            }
        }
    }

    @Test("with its provider down, the local Vibecop model judges, the notice says so, and the light shows it (#1691)")
    func fallsBackLoudly() async {
        let ref = "gemini/model-\(UUID().uuidString)"
        let (config, suite) = settings(ref: ref); defer { teardown(suite) }
        let health = GuardTierHealth()
        let said = Locked<[String]>([])
        health.announce = { line in said.mutate { $0.append(line) }; return true }
        let local = Flaky(["{\"decision\":\"APPROVE\",\"reason\":\"local\"}"])
        let decision = await judge(config, engines: [routed: Flaky([], failing: down), CloudAuxiliaryEngine.vibecopFallbackRole: local], health: health)
        #expect(decision?.decision == "APPROVE" && decision?.reason == "local", "the stand-in's verdict, not an ask")
        #expect(said.value.count == 1 && said.value[0].contains("default local model"), "\(said.value)")
        #expect(said.value.first?.contains("until \(VibecopOutage.displayName(ref, config: config)) answers again") == true,
                "the notice names the provider it waits on, not \"it\" (the minder's review)")
        #expect(health.vibecopFallback?.contains("default local model") == true, "the light shows the stand-in")
        VibecopOutage.answered(ref: ref)
    }

    @Test("a verdict from Vibecop's own provider clears the light (#1691)")
    func verdictClearsTheLight() async {
        let ref = "gemini/model-\(UUID().uuidString)"
        let (config, suite) = settings(ref: ref); defer { teardown(suite) }
        let health = GuardTierHealth()
        health.announce = { _ in true }
        let verdict = "{\"decision\":\"ESCALATE\",\"reason\":\"r\"}"
        let engines: [String: AuxiliaryInferenceEngine] = [routed: Flaky([nil, verdict], failing: down), CloudAuxiliaryEngine.vibecopFallbackRole: Flaky([verdict])]
        _ = await judge(config, engines: engines, health: health)
        #expect(health.vibecopFallback != nil)
        _ = await judge(config, engines: engines, health: health)
        #expect(health.vibecopFallback == nil, "its own provider answered")
        VibecopOutage.answered(ref: ref)
    }

    @Test("the stand-in is counted while it judges, and released by its provider's success once quiet (#1708)")
    func standInReleasedOnRecovery() async throws {
        let ref = "gemini/model-\(UUID().uuidString)"
        let (config, suite) = settings(ref: ref); defer { teardown(suite) }
        let health = GuardTierHealth()
        health.announce = { _ in true }
        let time = OSAllocatedUnfairLock(initialState: 0.0)
        let released = OSAllocatedUnfairLock(initialState: [String]())
        let release = FallbackEngineRelease(clock: UptimeClock { time.withLock { $0 } }) { role in
            released.withLock { $0.append(role) }; return {}
        }
        let verdict = "{\"decision\":\"ESCALATE\",\"reason\":\"r\"}"
        let engines: [String: AuxiliaryInferenceEngine] = [routed: Flaky([nil, verdict, verdict], failing: down),
                                                           CloudAuxiliaryEngine.vibecopFallbackRole: Flaky([verdict])]
        await FallbackEngineRelease.$scoped.withValue(release) {
            _ = await judge(config, engines: engines, health: health)      // down: the stand-in judges at t = 0
            time.withLock { $0 = 10 }
            _ = await judge(config, engines: engines, health: health)      // back, but the stand-in judged 10 s ago
        }
        #expect(released.withLock { $0 }.isEmpty, "not yet quiet")
        time.withLock { $0 = FallbackEngineRelease.quietBeforeRelease }
        _ = await FallbackEngineRelease.$scoped.withValue(release) { await judge(config, engines: engines, health: health) }
        #expect(released.withLock { $0 } == [CloudAuxiliaryEngine.vibecopFallbackRole])
        VibecopOutage.answered(ref: ref)
    }

    @Test("with no local Vibecop model downloaded, nothing stands in: the call asks, and the light stays as it was (#1691)")
    func noStandInAsks() async {
        let ref = "gemini/model-\(UUID().uuidString)"
        let (config, suite) = settings(ref: ref); defer { teardown(suite) }
        let health = GuardTierHealth()
        let said = Locked<[String]>([])
        health.announce = { line in said.mutate { $0.append(line) }; return true }
        let decision = await judge(config, engines: [routed: Flaky([], failing: down)], health: health)
        #expect(decision == nil, "no verdict, so the person is asked")
        #expect(said.value.count == 1 && said.value[0].contains("ask you"), "\(said.value)")
        #expect(health.vibecopFallback == nil)
        VibecopOutage.answered(ref: ref)
    }

    @Test("a failure the judged call can cause (a refusal, a 400) asks, even with a stand-in there: a call can't pick the weaker judge (#1691)")
    func refusalDoesNotFallBack() async {
        let ref = "gemini/model-\(UUID().uuidString)"
        let (config, suite) = settings(ref: ref); defer { teardown(suite) }
        let health = GuardTierHealth()
        health.announce = { _ in true }
        let stand = Flaky(["{\"decision\":\"APPROVE\",\"reason\":\"local\"}"])
        let refused = Flaky([], failing: APIError(message: "The cloud provider declined to answer (refusal).", statusCode: 400))
        let decision = await judge(config, engines: [routed: refused, CloudAuxiliaryEngine.vibecopFallbackRole: stand], health: health)
        #expect(decision == nil, "asked, not judged by the stand-in")
        #expect(stand.calls == 0 && health.vibecopFallback == nil)
        VibecopOutage.answered(ref: ref)
    }

    @Test("after an 'asks you' notice (a refusal), a real outage that falls back still says so: its notice has its own record (dev-1's review)")
    func fallbackNoticeAfterAskNotice() async {
        let ref = "gemini/model-\(UUID().uuidString)"
        let (config, suite) = settings(ref: ref); defer { teardown(suite) }
        let health = GuardTierHealth()
        let said = Locked<[String]>([])
        health.announce = { line in said.mutate { $0.append(line) }; return true }
        let refused = Flaky([], failing: APIError(message: "declined", statusCode: 400))
        _ = await judge(config, engines: [routed: refused], health: health)
        #expect(said.value.count == 1 && said.value[0].contains("ask you"), "\(said.value)")
        let verdict = "{\"decision\":\"ESCALATE\",\"reason\":\"r\"}"
        _ = await judge(config, engines: [routed: Flaky([], failing: down), CloudAuxiliaryEngine.vibecopFallbackRole: Flaky([verdict])],
                        health: health)
        #expect(said.value.count == 2 && said.value[1].contains("default local model"), "\(said.value)")
        VibecopOutage.answered(ref: ref)
    }

    @Test("a stand-in that answers prose twice escalates: a garbled reply never approves (dev-2's review)")
    func standInProseEscalates() async {
        let ref = "gemini/model-\(UUID().uuidString)"
        let (config, suite) = settings(ref: ref); defer { teardown(suite) }
        let health = GuardTierHealth()
        health.announce = { _ in true }
        let prose = Flaky(["Sure, that looks fine to me.", "I think this is probably okay."])
        let decision = await judge(config, engines: [routed: Flaky([], failing: down), CloudAuxiliaryEngine.vibecopFallbackRole: prose], health: health)
        #expect(decision?.decision == "ESCALATE", "\(String(describing: decision))")
        #expect(prose.calls == 2, "asked once more on a non-verdict, as Vibecop always is")
        VibecopOutage.answered(ref: ref)
    }

    @Test("the stand-in is the person's own llama.cpp Vibecop model when it's downloaded, else the default (I-162)")
    func standInPrefersThePickedGGUF() async throws {
        let record = VibecopOutage.StandInRecord(initialState: nil)  // its own, not the process's (Invariant 7)
        let (config, suite) = settings(); defer { teardown(suite) }
        config.vibecopLastLocalEngine = ""  // moved to Cloud before #1697 kept the engine
        let models = FileManager.default.temporaryDirectory.appendingPathComponent("iris-standin-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: models) }
        let wouldServe = VibecopOutage.Availability(ollamaServes: { _ in true }, mlxDownloaded: { _ in true })
        func standIn(loaded: Bool = false) async -> String? {
            await VibecopOutage.fallbackConfig(config, modelsDir: models, record: record, availability: wouldServe, loaded: { _ in loaded })?.modelPathOrName
        }
        func download(_ name: String) { FileManager.default.createFile(atPath: models.appendingPathComponent(name).path, contents: Data()) }

        config.vibecopModel = "my-vibecop-q4.gguf"
        #expect(await standIn() == nil, "nothing downloaded, so nothing stands in and the call asks")
        download(ConfigManager.defaultLocalModel)
        #expect(await standIn() == ConfigManager.defaultLocalModel, "the pick isn't downloaded, so the default stands in")
        // E2B was chosen above, so once its engine is loaded it's named E2B, though the pick is downloaded since (dev-2's review).
        download("my-vibecop-q4.gguf")
        #expect(await standIn(loaded: true) == ConfigManager.defaultLocalModel, "a loaded stand-in is named by the model it loaded with")
        #expect(await standIn() == "my-vibecop-q4.gguf", "the person's own model, once it's downloaded")
        config.vibecopModel = "gemma4:12b"
        download("gemma4:12b")  // even a file of that name: only a .gguf is taken as llama.cpp's (dev-1's review)
        let none = VibecopOutage.Availability(ollamaServes: { _ in false }, mlxDownloaded: { _ in false })
        #expect(await VibecopOutage.fallbackConfig(config, modelsDir: models, record: record, availability: none, loaded: { _ in false })?.modelPathOrName
                == ConfigManager.defaultLocalModel, "a tag Ollama doesn't serve: the default, though a file of that name is there")
        #expect(await VibecopOutage.fallbackConfig(config, modelsDir: models, record: record, availability: wouldServe, loaded: { _ in false })?.role
                == CloudAuxiliaryEngine.vibecopFallbackRole)
    }

    @Test("with no engine remembered, the name says which engine to try, and only that engine's check can pick it (the minder's #1710 review)")
    func standInEngineFromTheName() async throws {
        let record = VibecopOutage.StandInRecord(initialState: nil)  // its own, not the process's (Invariant 7)
        let (config, suite) = settings(); defer { teardown(suite) }
        config.vibecopLastLocalEngine = ""  // moved to Cloud before #1697 kept the engine
        let models = FileManager.default.temporaryDirectory.appendingPathComponent("iris-standin-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: models) }
        FileManager.default.createFile(atPath: models.appendingPathComponent(ConfigManager.defaultLocalModel).path, contents: Data())
        func standIn(ollama: Bool = false, mlx: Bool = false) async -> AuxiliaryModelConfig? {
            await VibecopOutage.fallbackConfig(config, modelsDir: models, record: record,
                                               availability: .init(ollamaServes: { _ in ollama }, mlxDownloaded: { _ in mlx }),
                                               loaded: { _ in false })
        }
        #expect(VibecopOutage.inferredEngine("mine-q4.gguf") == .llamaCPP)
        #expect(VibecopOutage.inferredEngine("mlx-community/gemma-4-e2b-it-4bit") == .mlx)
        #expect(VibecopOutage.inferredEngine("gemma4:12b") == .ollama)
        #expect(VibecopOutage.inferredEngine("gemma4") == .ollama)
        #expect(VibecopOutage.inferredEngine("someone/model:tag") == .ollama, "a tag makes it Ollama's, namespace or not")

        config.vibecopModel = "gemma4:12b"
        #expect(await standIn(ollama: true)?.engineType == .ollama, "a tag Ollama serves stands in")
        #expect(await standIn(ollama: false, mlx: true)?.modelPathOrName == ConfigManager.defaultLocalModel,
                "a tag Ollama doesn't serve: the default, and MLX's cache isn't asked")

        config.vibecopModel = "mlx-community/gemma-4-e2b-it-4bit"
        #expect(await standIn(mlx: true)?.engineType == .mlx, "a repo in the cache stands in")
        #expect(await standIn(ollama: true, mlx: false)?.modelPathOrName == ConfigManager.defaultLocalModel,
                "a repo not in the cache: the default, and Ollama isn't asked")
    }

    @Test("an Ollama stand-in that stops answering is dropped, and the default judges that same call, with its own notice (the minder's #1710 review)")
    func quitOllamaFallsToTheDefault() async {
        let ref = "gemini/model-\(UUID().uuidString)"
        let (config, suite) = settings(ref: ref); defer { teardown(suite) }
        config.vibecopEngine = "ollama"; config.vibecopModel = "gemma4:12b-\(UUID().uuidString.prefix(8))"; config.vibecopEngine = "cloud"
        let health = GuardTierHealth()
        let said = Locked<[String]>([])
        health.announce = { line in said.mutate { $0.append(line) }; return true }
        // The stand-in's first call throws (Ollama quit), /api/tags no longer lists it; the default's answers.
        let local = Flaky([nil, "{\"decision\":\"APPROVE\",\"reason\":\"default\"}"])
        let gone = VibecopOutage.Availability(ollamaServes: { _ in true }, mlxDownloaded: { _ in false }, ollamaServesNow: { _ in false })
        let decision = await VibecopOutage.$scopedRecord.withValue(.init(initialState: nil)) {
            await VibecopOutage.$scopedAvailability.withValue(gone) {
                await judge(config, engines: [routed: Flaky([], failing: down), CloudAuxiliaryEngine.vibecopFallbackRole: local], health: health)
            }
        }
        #expect(decision?.decision == "APPROVE" && decision?.reason == "default", "\(String(describing: decision))")
        #expect(local.calls == 2)
        #expect(said.value.count == 2 && said.value.last?.contains("Iris's default local model") == true, "\(said.value)")
        #expect(health.vibecopFallback?.contains("default local model") == true, "the light names the default now")
        // Its held "serves" answer is now a no, so the next outage call doesn't pick it again within the window.
        let asked = Locked(0)
        #expect(await !OllamaEngine.serves(config.vibecopModel, tags: { asked.mutate { $0 += 1 }; return nil }))
        #expect(asked.value == 0, "answered from the held no, not asked again")
        VibecopOutage.answered(ref: ref)
    }

    @Test("an Ollama stand-in that fails while /api/tags still lists it keeps the pick: slow isn't gone (dev-1's #1710 review)")
    func aliveOllamaKeepsThePick() async {
        let ref = "gemini/model-\(UUID().uuidString)"
        let (config, suite) = settings(ref: ref); defer { teardown(suite) }
        config.vibecopEngine = "ollama"; config.vibecopModel = "gemma4:12b-\(UUID().uuidString.prefix(8))"; config.vibecopEngine = "cloud"
        let health = GuardTierHealth()
        health.announce = { _ in true }
        let local = Flaky([nil, "{\"decision\":\"APPROVE\",\"reason\":\"default\"}"])
        let alive = VibecopOutage.Availability(ollamaServes: { _ in true }, mlxDownloaded: { _ in false }, ollamaServesNow: { _ in true })
        let record = VibecopOutage.StandInRecord(initialState: nil)
        let decision = await VibecopOutage.$scopedRecord.withValue(record) {
            await VibecopOutage.$scopedAvailability.withValue(alive) {
                await judge(config, engines: [routed: Flaky([], failing: down), CloudAuxiliaryEngine.vibecopFallbackRole: local], health: health)
            }
        }
        #expect(decision?.decision == "ESCALATE" && decision?.reason.contains("your local Vibecop model") == true,
                "this call asks; the pick isn't swapped for the default (\(String(describing: decision)))")
        #expect(local.calls == 1, "the default wasn't tried")
        #expect(record.withLock { $0?.engine } == .ollama, "the pick still stands in")
        VibecopOutage.answered(ref: ref)
    }

    @Test("only one caller drops a failed stand-in: a second, or one after the default took over, leaves it (dev-1's #1710 review)")
    func dropIsSingleFlight() {
        let tag = "gemma4:12b-\(UUID().uuidString.prefix(8))"
        let failed = AuxiliaryModelConfig(role: CloudAuxiliaryEngine.vibecopFallbackRole, engineType: .ollama, modelPathOrName: tag)
        let record = VibecopOutage.StandInRecord(initialState: (.ollama, tag))
        let manager = AuxiliaryModelManager()
        #expect(VibecopOutage.dropStandIn(failed, ref: "gemini/m", manager: manager, record: record))
        #expect(!VibecopOutage.dropStandIn(failed, ref: "gemini/m", manager: manager, record: record), "already dropped")
        record.withLock { $0 = (.llamaCPP, ConfigManager.defaultLocalModel) }
        #expect(!VibecopOutage.dropStandIn(failed, ref: "gemini/m", manager: manager, record: record), "the default's load isn't discarded")
        #expect(record.withLock { $0?.engine } == .llamaCPP)
    }

    /// A stand-in whose verdict never comes, so the caller's bound cancels it.
    private final class Hanging: AuxiliaryInferenceEngine, @unchecked Sendable {
        /// Set once `generate` has begun, so a test can cancel a verdict that's really under way.
        private let started: Locked<Bool>?
        init(started: Locked<Bool>? = nil) { self.started = started }
        func loadModel(config: AuxiliaryModelConfig) async throws {}
        func unloadModel() async {}
        func generate(prompt: String, jsonSchema: String?) async throws -> String {
            started?.mutate { $0 = true }
            try await Task.sleep(for: .seconds(30))
            return "{\"decision\":\"APPROVE\",\"reason\":\"late\"}"
        }
    }

    @Test("a stand-in verdict the bound cancels never drops the pick, and /api/tags isn't asked (dev-1's #1710 review)")
    func cancelledVerdictKeepsThePick() async throws {
        let ref = "gemini/model-\(UUID().uuidString)"
        let (config, suite) = settings(ref: ref); defer { teardown(suite) }
        config.vibecopEngine = "ollama"; config.vibecopModel = "gemma4:12b-\(UUID().uuidString.prefix(8))"; config.vibecopEngine = "cloud"
        let health = GuardTierHealth()
        health.announce = { _ in true }
        let askedNow = Locked(0)
        let watch = VibecopOutage.Availability(ollamaServes: { _ in true }, mlxDownloaded: { _ in false },
                                               ollamaServesNow: { _ in askedNow.mutate { $0 += 1 }; return false })
        let record = VibecopOutage.StandInRecord(initialState: nil)
        let engines: [String: AuxiliaryInferenceEngine] = [routed: Flaky([], failing: down), CloudAuxiliaryEngine.vibecopFallbackRole: Hanging()]
        let task = Task { @MainActor in
            await VibecopOutage.$scopedRecord.withValue(record) {
                await VibecopOutage.$scopedAvailability.withValue(watch) { await self.judge(config, engines: engines, health: health) }
            }
        }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        _ = try await value(of: task, within: 10)
        #expect(askedNow.value == 0, "a cancelled verdict says nothing about Ollama")
        #expect(record.withLock { $0?.engine } == .ollama, "the pick still stands in")
        VibecopOutage.answered(ref: ref)
    }

    /// An Ollama stand-in that answers after `delay`, and says whether its model is loaded.
    private final class Slow: AuxiliaryInferenceEngine, @unchecked Sendable {
        let loaded: Bool, delay: Duration
        init(loaded: Bool, delay: Duration = .milliseconds(1500)) { self.loaded = loaded; self.delay = delay }
        func loadModel(config: AuxiliaryModelConfig) async throws {}
        func unloadModel() async {}
        func isModelLoaded() async -> Bool { loaded }
        func generate(prompt: String, jsonSchema: String?) async throws -> String {
            try await Task.sleep(for: delay)
            return "{\"decision\":\"APPROVE\",\"reason\":\"stand-in\"}"
        }
    }

    /// `judge` under a bound of `seconds`, as `consultVibecop` runs it.
    private func boundedJudge(_ config: ConfigManager, engines: [String: AuxiliaryInferenceEngine], seconds: Double,
                              deadline: ExtendableDeadline, onNotice: @escaping @Sendable () -> Void = {}) async -> VibecopDecision? {
        let health = GuardTierHealth()
        health.announce = { _ in onNotice(); return true }
        let serving = VibecopOutage.Availability(ollamaServes: { _ in true }, mlxDownloaded: { _ in false }, ollamaServesNow: { _ in true })
        return await VibecopOutage.$scopedRecord.withValue(.init(initialState: nil)) {
            await VibecopOutage.$scopedAvailability.withValue(serving) {
                await GuardTierHealth.$scoped.withValue(health) {
                    await AuxiliaryModelManager.$scopedEngines.withValue(engines) {
                        await AppState.boundedVibecopVerdict(seconds: seconds, deadline: deadline) {
                            try await VibecopService.shared.evaluateAction(toolName: "run_command", details: "ls", workspace: nil,
                                                                           vibecopEnabled: true, settings: config)
                        }
                    }
                }
            }
        }
    }

    /// The routed call and its bound, as `AppState.consultVibecop` makes it, with `engines` standing in for the real ones.
    private func bounded(_ config: ConfigManager, ref: String, seconds: Double, engines: [String: AuxiliaryInferenceEngine],
                         health: GuardTierHealth) async -> VibecopDecision? {
        await GuardTierHealth.$scoped.withValue(health) {
            await AuxiliaryModelManager.$scopedEngines.withValue(engines) {
                await AppState.routedVibecopVerdict(seconds: seconds, routedRef: ref,
                                                    named: VibecopOutage.displayName(ref, config: config)) {
                    try await VibecopService.shared.evaluateAction(toolName: "run_command", details: "ls", workspace: nil,
                                                                   vibecopEnabled: true, settings: config)
                }
            }
        }
    }

    private func ollamaPick(_ config: ConfigManager) {
        config.vibecopEngine = "ollama"; config.vibecopModel = "gemma4:12b-\(UUID().uuidString.prefix(8))"; config.vibecopEngine = "cloud"
    }

    @Test("a cold Ollama stand-in moves the call's bound out to the cold budget, and judges past the routed bound (#1713)")
    func coldStandInGetsTheColdBudget() async {
        let ref = "gemini/model-\(UUID().uuidString)"
        let (config, suite) = settings(ref: ref); defer { teardown(suite) }
        ollamaPick(config)
        let deadline = ExtendableDeadline(seconds: 1)
        let atNotice = Locked<Double>(0)
        let decision = await boundedJudge(config, engines: [routed: Flaky([], failing: down),
                                                            CloudAuxiliaryEngine.vibecopFallbackRole: Slow(loaded: false)],
                                          seconds: 1, deadline: deadline, onNotice: { atNotice.mutate { $0 = deadline.seconds } })
        #expect(decision?.reason == "stand-in", "\(String(describing: decision))")
        // Held for the probe once the stand-in is chosen, before the notice's main-actor hop (dev-1's review).
        #expect(atNotice.value >= AppState.ollamaProbeTimeoutSeconds, "the bound at the notice: \(atNotice.value)")
        #expect(deadline.seconds >= AppState.ollamaColdBudgetSeconds)
        VibecopOutage.answered(ref: ref)
    }

    @Test("control: a warm Ollama stand-in gets only the probe's 5 s, not the cold budget, so a slow reply is cut off (#1713)")
    func warmStandInKeepsTheBound() async {
        let ref = "gemini/model-\(UUID().uuidString)"
        let (config, suite) = settings(ref: ref); defer { teardown(suite) }
        ollamaPick(config)
        let deadline = ExtendableDeadline(seconds: 1)
        let decision = await boundedJudge(config, engines: [routed: Flaky([], failing: down),
                                                            CloudAuxiliaryEngine.vibecopFallbackRole: Slow(loaded: true, delay: .seconds(6))],
                                          seconds: 1, deadline: deadline)
        #expect(decision == nil, "\(String(describing: decision))")
        #expect(deadline.seconds < AppState.ollamaColdBudgetSeconds, "only the probe's own time was added: \(deadline.seconds)")
        VibecopOutage.answered(ref: ref)
    }

    @Test("a routed call that never falls back keeps its own bound (#1713)")
    func routedCallKeepsItsBound() async {
        let ref = "gemini/model-\(UUID().uuidString)"
        let (config, suite) = settings(ref: ref); defer { teardown(suite) }
        ollamaPick(config)
        let deadline = ExtendableDeadline(seconds: 1)
        let decision = await boundedJudge(config, engines: [routed: Slow(loaded: false)], seconds: 1, deadline: deadline)
        #expect(decision == nil)
        #expect(abs(deadline.seconds - 1) < 0.01, "\(deadline.seconds)")
    }

    @Test("a stand-in failure whose /api/tags ask the bound cancels keeps the pick (#1715)")
    func cancelDuringTheAskKeepsThePick() async throws {
        let ref = "gemini/model-\(UUID().uuidString)"
        let (config, suite) = settings(ref: ref); defer { teardown(suite) }
        ollamaPick(config)
        let health = GuardTierHealth()
        health.announce = { _ in true }
        // The verdict fails for a reason other than cancellation; the bound then lands during the ask.
        let cancelling = VibecopOutage.Availability(ollamaServes: { _ in true }, mlxDownloaded: { _ in false },
                                                    ollamaServesNow: { _ in withUnsafeCurrentTask { $0?.cancel() }; return false })
        let record = VibecopOutage.StandInRecord(initialState: nil)
        let local = Flaky([nil, "{\"decision\":\"APPROVE\",\"reason\":\"default\"}"])
        let engines: [String: AuxiliaryInferenceEngine] = [routed: Flaky([], failing: down), CloudAuxiliaryEngine.vibecopFallbackRole: local]
        // Its own task, since the stub cancels the task it runs on.
        let task = Task { @MainActor in
            await VibecopOutage.$scopedRecord.withValue(record) {
                await VibecopOutage.$scopedAvailability.withValue(cancelling) { await self.judge(config, engines: engines, health: health) }
            }
        }
        let decision = try await value(of: task, within: 10)
        #expect(record.withLock { $0?.engine } == .ollama, "the pick still stands in")
        #expect(local.calls == 1, "the default wasn't tried: \(String(describing: decision))")
        VibecopOutage.answered(ref: ref)
    }

    @Test("the drop's check asks /api/tags fresh: a held yes doesn't keep a stand-in that's gone (#1715)")
    func freshAskIgnoresTheHeldAnswer() async {
        // A tag no daemon serves, held as served in the shared answer. Only this test's key.
        let tag = "iris-test-\(UUID().uuidString.prefix(8)):none"
        #expect(await OllamaEngine.serves(tag, tags: { Data("{\"models\":[{\"name\":\"\(tag)\"}]}".utf8) }))
        #expect(await OllamaEngine.serves(tag, tags: { nil }), "the yes is held")
        #expect(await !VibecopOutage.Availability.live.ollamaServesNow(tag), "the fresh ask doesn't read the held yes")
    }

    @Test("a stand-in that runs out the bound is named as the slow one; the provider's notice isn't said for it (#1764)")
    func standInTimeoutNamesTheStandIn() async {
        let ref = "gemini/model-\(UUID().uuidString)"
        let (config, suite) = settings(ref: ref); defer { teardown(suite) }
        let health = GuardTierHealth()
        let said = Locked<[String]>([])
        health.announce = { line in said.mutate { $0.append(line) }; return true }
        let decision = await bounded(config, ref: ref, seconds: 1,
                                     engines: [routed: Flaky([], failing: down), CloudAuxiliaryEngine.vibecopFallbackRole: Hanging()],
                                     health: health)
        #expect(decision == nil, "the call asks")
        let named = VibecopOutage.displayName(ref, config: config)
        let local = GuardTierHealth.shortName(ConfigManager.defaultLocalModel)
        #expect(said.value.count == 2 && said.value[0].contains("judges until"), "the fallback notice, then the timeout's: \(said.value)")
        #expect(said.value.last == "Iris's default local model, \(local), is standing in for \(named) and didn't answer in time, "
                + "so calls it can't judge in time ask you until \(named) answers again.")
        #expect(!VibecopOutage.isAnnounced(ref), "the provider's outage notice isn't said for the stand-in's slowness")
        VibecopOutage.answered(ref: ref)
    }

    @Test("a routed call that runs out the bound itself still says the provider didn't answer in time (#1666, #1764)")
    func providerTimeoutNamesTheProvider() async {
        let ref = "gemini/model-\(UUID().uuidString)"
        let (config, suite) = settings(ref: ref); defer { teardown(suite) }
        let health = GuardTierHealth()
        let said = Locked<[String]>([])
        health.announce = { line in said.mutate { $0.append(line) }; return true }
        let decision = await bounded(config, ref: ref, seconds: 1,
                                     engines: [routed: Hanging(), CloudAuxiliaryEngine.vibecopFallbackRole: Flaky(["{\"decision\":\"APPROVE\",\"reason\":\"local\"}"])],
                                     health: health)
        #expect(decision == nil)
        let named = VibecopOutage.displayName(ref, config: config)
        #expect(said.value == [VibecopOutage.text(named: named, reason: "it didn't answer within 1 s")], "\(said.value)")
        VibecopOutage.answered(ref: ref)
    }

    @Test("the stand-in's timeout is said once per outage, and again after a verdict ends it; the person's model is named as theirs (#1764)")
    func standInTimeoutOncePerOutage() async {
        let ref = "gemini/model-\(UUID().uuidString)"
        let said = Locked<[String]>([])
        let sink: @MainActor (String) -> Bool = { line in said.mutate { $0.append(line) }; return true }
        await VibecopOutage.standInTimedOut(ref: ref, named: "m on Gemini", localModel: "mine-it-q4.gguf", announce: sink)
        await VibecopOutage.standInTimedOut(ref: ref, named: "m on Gemini", localModel: "mine-it-q4.gguf", announce: sink)
        #expect(said.value == ["Your local Vibecop model, mine, is standing in for m on Gemini and didn't answer in time, "
                               + "so calls it can't judge in time ask you until m on Gemini answers again."])
        VibecopOutage.answered(ref: ref)
        await VibecopOutage.standInTimedOut(ref: ref, named: "m on Gemini", localModel: "mine-it-q4.gguf", announce: sink)
        #expect(said.value.count == 2, "a verdict ended the outage, so the next one is said again")
        VibecopOutage.answered(ref: ref)
    }

    /// `bounded` on a task of its own, cancelled as Stop cancels a turn: once `ready` holds, or at once when it's nil.
    private func stopped(_ config: ConfigManager, ref: String, engines: [String: AuxiliaryInferenceEngine], health: GuardTierHealth,
                         ready: (@Sendable () -> Bool)? = nil) async throws -> VibecopDecision? {
        let task = Task { await self.bounded(config, ref: ref, seconds: 30, engines: engines, health: health) }
        if let ready {
            let deadline = TestClock.deadline(10)
            while !ready(), TestClock.now() < deadline { try await Task.sleep(for: .milliseconds(10)) }
            try #require(ready(), "the call never got there")
        }
        task.cancel()
        return try await value(of: task, within: 10)
    }

    @Test("a Stop while the stand-in judges says no timeout notice, and the next real timeout is still said (#1780)")
    func stopWhileStandInJudgesSaysNothing() async throws {
        let ref = "gemini/model-\(UUID().uuidString)"
        let (config, suite) = settings(ref: ref); defer { teardown(suite) }
        let health = GuardTierHealth()
        let said = Locked<[String]>([])
        health.announce = { line in said.mutate { $0.append(line) }; return true }
        let engines: [String: AuxiliaryInferenceEngine] = [routed: Flaky([], failing: down), CloudAuxiliaryEngine.vibecopFallbackRole: Hanging()]
        // Cancelled once the fallback notice is said: the stand-in is judging.
        let decision = try await stopped(config, ref: ref, engines: engines, health: health, ready: { !said.value.isEmpty })
        #expect(decision == nil, "a stopped call asks")
        #expect(said.value.count == 1 && said.value[0].contains("judges until"), "only the fallback notice: \(said.value)")
        #expect(!VibecopOutage.isAnnounced(ref))

        // A real timeout in the same outage: the notice the Stop didn't spend.
        _ = await bounded(config, ref: ref, seconds: 1, engines: engines, health: health)
        #expect(said.value.count == 2 && said.value[1].contains("is standing in for"), "\(said.value)")
        VibecopOutage.answered(ref: ref)
    }

    @Test("a Stop while the provider judges says no timeout notice, and the next real timeout is still said (#1780)")
    func stopWhileProviderJudgesSaysNothing() async throws {
        let ref = "gemini/model-\(UUID().uuidString)"
        let (config, suite) = settings(ref: ref); defer { teardown(suite) }
        let health = GuardTierHealth()
        let said = Locked<[String]>([])
        health.announce = { line in said.mutate { $0.append(line) }; return true }
        let engines: [String: AuxiliaryInferenceEngine] = [routed: Hanging()]
        // Wherever the cancel lands (before the call starts or mid-call), the caller is cancelled, and that's a Stop.
        let events = Locked<[VibecopOutageLog.Event]>([])
        let decision = try await VibecopOutageLog.$recordEvent.withValue({ event in events.mutate { $0.append(event) } }) {
            try await stopped(config, ref: ref, engines: engines, health: health)
        }
        #expect(decision == nil)
        #expect(said.value.isEmpty, "\(said.value)")
        #expect(!events.value.contains(.asks), "a Stop isn't logged as a call that asks (#1768): \(events.value)")
        #expect(!VibecopOutage.isAnnounced(ref), "the provider's notice is kept for a real timeout")

        _ = await bounded(config, ref: ref, seconds: 1, engines: engines, health: health)
        let named = VibecopOutage.displayName(ref, config: config)
        #expect(said.value == [VibecopOutage.text(named: named, reason: "it didn't answer within 1 s")], "\(said.value)")
        VibecopOutage.answered(ref: ref)
    }

    @Test("an Ollama stand-in's notice says its first verdict can take up to 30 s; a llama.cpp or MLX one's doesn't (#1767)")
    func ollamaNoticeSaysTheLoad() async {
        let said = Locked<[String]>([])
        let sink: @MainActor (String) -> Bool = { line in said.mutate { $0.append(line) }; return true }
        let health = GuardTierHealth()
        await GuardTierHealth.$scoped.withValue(health) {
            for engine in [AuxiliaryEngineType.ollama, .llamaCPP, .mlx] {
                let ref = "gemini/model-\(UUID().uuidString)"
                await VibecopOutage.fellBack(ref: ref, named: "m on Gemini", reason: "unreachable.", localModel: "gemma4:12b",
                                             engine: engine, announce: sink)
                VibecopOutage.answered(ref: ref)
            }
        }
        #expect(said.value.count == 3)
        #expect(said.value[0] == "Vibecop couldn't get a verdict from m on Gemini (unreachable.), so your local Vibecop model, gemma4:12b, "
                + "judges until m on Gemini answers again. Its first verdict can take up to 30 s while Ollama loads it. It's a weaker "
                + "judge. What it approves runs as Vibecop's would: in the sandbox, changes to your workspace included; on this Mac "
                + "itself, only commands that read.")
        #expect(!said.value[1].contains("Ollama") && !said.value[2].contains("Ollama"), "\(said.value)")
        #expect(said.value[1] == said.value[2], "llama.cpp and MLX say the same")
    }

    @Test("an Ollama pick stands in when the daemon serves its tag, else the default; so does an MLX pick that's downloaded (#1697)")
    func standInOnOllamaAndMLX() async throws {
        let record = VibecopOutage.StandInRecord(initialState: nil)  // its own, not the process's (Invariant 7)
        let (config, suite) = settings(); defer { teardown(suite) }
        let models = FileManager.default.temporaryDirectory.appendingPathComponent("iris-standin-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: models) }
        FileManager.default.createFile(atPath: models.appendingPathComponent(ConfigManager.defaultLocalModel).path, contents: Data())
        func standIn(ollama: Bool = false, mlx: Bool = false) async -> AuxiliaryModelConfig? {
            await VibecopOutage.fallbackConfig(config, modelsDir: models, record: record,
                                               availability: .init(ollamaServes: { _ in ollama }, mlxDownloaded: { _ in mlx }),
                                               loaded: { _ in false })
        }

        config.vibecopEngine = "ollama"; config.vibecopModel = "gemma4:12b"; config.vibecopEngine = "cloud"
        #expect(config.vibecopLastLocalEngine == "ollama")
        let up = await standIn(ollama: true)
        #expect(up?.engineType == .ollama && up?.modelPathOrName == "gemma4:12b", "Ollama serves the tag, so the person's model judges")
        #expect(VibecopOutage.whose(up?.modelPathOrName ?? "") == "your local Vibecop model")
        let down = await standIn(ollama: false)
        #expect(down?.engineType == .llamaCPP && down?.modelPathOrName == ConfigManager.defaultLocalModel,
                "Ollama down, or not serving the tag: the default")
        #expect(await standIn(ollama: false, mlx: true)?.engineType == .llamaCPP, "an Ollama pick isn't looked for in MLX's cache")

        config.vibecopEngine = "mlx"; config.vibecopModel = "mlx-community/gemma-4-e2b-it-4bit"; config.vibecopEngine = "cloud"
        #expect(config.vibecopLastLocalEngine == "mlx")
        let cached = await standIn(mlx: true)
        #expect(cached?.engineType == .mlx && cached?.modelPathOrName == "mlx-community/gemma-4-e2b-it-4bit")
        #expect(await standIn(ollama: true, mlx: false)?.modelPathOrName == ConfigManager.defaultLocalModel,
                "not in the cache: the default, and Ollama isn't asked about an MLX model")
    }

    @Test("the engine Vibecop last ran on locally is kept when it moves to Cloud, and not lost on a second move (#1697)")
    func lastLocalEngineIsKept() {
        let (config, suite) = settings(engine: "ollama"); defer { teardown(suite) }
        #expect(config.vibecopLastLocalEngine == "ollama")
        config.vibecopEngine = "cloud"
        #expect(config.vibecopLastLocalEngine == "ollama", "moving to Cloud keeps the engine it left")
        config.vibecopEngine = "cloud"
        #expect(config.vibecopLastLocalEngine == "ollama")
        config.vibecopEngine = "mlx"
        #expect(config.vibecopLastLocalEngine == "mlx")
        #expect(ConfigManager(store: UserDefaults(suiteName: suite)!).vibecopLastLocalEngine == "mlx", "persisted")
        let fresh = "iris-vibecopprovider-\(UUID().uuidString)"
        defer { teardown(fresh) }
        let freshStore = UserDefaults(suiteName: fresh)!
        freshStore.set("ollama", forKey: "VIBECOP_ENGINE")  // set before #1697 kept the engine
        let upgraded = ConfigManager(store: freshStore)
        #expect(upgraded.vibecopLastLocalEngine == "", "absent is unknown")
        upgraded.vibecopEngine = "cloud"
        #expect(upgraded.vibecopLastLocalEngine == "ollama", "the move to Cloud keeps the engine it leaves, though none was kept yet")
    }

    @Test("the light is keyed to the model that's down: moving Vibecop off it clears the light (dev-2's review)")
    func lightFollowsTheRef() {
        let health = GuardTierHealth()
        health.recordVibecopFallback("on Iris's default local model (E2B) until m on Gemini answers again", ref: "gemini/m")
        #expect(health.vibecopFallback(for: "gemini/m") != nil)
        #expect(health.vibecopFallback(for: "anthropic/claude-haiku-5-5") == nil, "Vibecop moved to another model")
        #expect(health.vibecopFallback(for: nil) == nil, "Vibecop moved back to the primary or a local engine")
    }

    @Test("a stand-in that fails too escalates, so the call asks once (#1691)")
    func standInFailingEscalates() async {
        let ref = "gemini/model-\(UUID().uuidString)"
        let (config, suite) = settings(ref: ref); defer { teardown(suite) }
        let health = GuardTierHealth()
        health.announce = { _ in true }
        let decision = await judge(config, engines: [routed: Flaky([], failing: down), CloudAuxiliaryEngine.vibecopFallbackRole: Flaky([])], health: health)
        #expect(decision?.decision == "ESCALATE")
        #expect(decision?.reason.contains("Iris's default local model") == true, "\(String(describing: decision))")
        VibecopOutage.answered(ref: ref)
        // The person's own model stood in and failed: the ask names it, as its notice did (the minder's review, I-162).
        config.vibecopModel = "mine-q4.gguf"
        let own = await judge(config, engines: [routed: Flaky([], failing: down), CloudAuxiliaryEngine.vibecopFallbackRole: Flaky([])], health: health)
        #expect(own?.decision == "ESCALATE")
        #expect(own?.reason.contains("your local Vibecop model") == true, "\(String(describing: own))")
        VibecopOutage.answered(ref: ref)
    }

    @Test("the stand-in loads as Vibecop, and its light reads as failing while it judges (#1691)")
    func standInRoleAndLight() {
        let (config, suite) = settings(); defer { teardown(suite) }
        config.enableVibecop = true
        #expect(ModelLoadPurpose(role: CloudAuxiliaryEngine.vibecopFallbackRole) == .vibecop)
        #expect(ModelLEDBar(config: config).vibecopState(failure: "on the local Vibecop model") == .error)
        #expect(ModelLEDBar(config: config).vibecopState(failure: nil) != .error)
    }

    @Test("a notice that couldn't be placed isn't marked said, so the next failure tries again")
    func unplacedNoticeRetries() async {
        let a = "gemini/model-\(UUID().uuidString)"
        await VibecopOutage.failed(ref: a, reason: "x", announce: { _ in false })
        #expect(!VibecopOutage.isAnnounced(a))
        await VibecopOutage.failed(ref: a, reason: "x", announce: { _ in true })
        #expect(VibecopOutage.isAnnounced(a))
        VibecopOutage.answered(ref: a)
    }

    @Test("the outage notice names the provider and model, and says the call asks")
    func noticeWording() {
        let text = VibecopOutage.text(named: "claude-haiku-5-5 on Anthropic", reason: "HTTP 529")
        // dev-1's review: a refusal or a 4xx comes from a model that did answer, so the notice doesn't say "couldn't reach".
        #expect(text == "Vibecop couldn't get a verdict from claude-haiku-5-5 on Anthropic (HTTP 529), so calls it would judge ask you until it answers again.")
    }

    // MARK: #1768: the outage in the unified log

    /// `evaluateAction`'s log events for `body`, on a ref of its own.
    private func logged(_ body: () async -> Void) async -> [VibecopOutageLog.Event] {
        let events = Locked<[VibecopOutageLog.Event]>([])
        await VibecopOutageLog.$recordEvent.withValue({ event in events.mutate { $0.append(event) } }) { await body() }
        return events.value
    }

    @Test("each logged line is the event, the engine kind and numbers, and nothing else (#1768)")
    func outageLogLines() {
        let lines = [VibecopOutageLog.Event.asks, .fellBack(engine: .ollama, loaded: false), .standInAnswered(engine: .llamaCPP, ms: 812),
                     .standInFailed(engine: .mlx, ms: 3), .standInCutOff(engine: .ollama, ms: 10_000), .recovered(ms: 1_200_000)]
            .map(VibecopOutageLog.line)
        #expect(lines == ["asks", "fell-back engine=ollama loaded=false", "stand-in-answered engine=llama_cpp ms=812",
                          "stand-in-failed engine=mlx ms=3", "stand-in-cut-off engine=ollama ms=10000", "recovered ms=1200000"])
    }

    @Test("an outage's length runs from its first failure to the provider's next verdict, on the clock given; a verdict with no outage logs nothing (#1768)")
    func outageLogDuration() async {
        let ref = "gemini/model-\(UUID().uuidString)"
        let time = OSAllocatedUnfairLock(initialState: 100.0)
        let clock = UptimeClock { time.withLock { $0 } }
        let events = await logged {
            VibecopOutageLog.answered(ref: ref, clock: clock)               // no outage: nothing
            VibecopOutageLog.failed(ref: ref, clock: clock)
            time.withLock { $0 = 105 }
            VibecopOutageLog.failed(ref: ref, clock: clock)                 // the same outage: its start stays
            time.withLock { $0 = 112.5 }
            VibecopOutageLog.answered(ref: ref, clock: clock)
            VibecopOutageLog.answered(ref: ref, clock: clock)               // already over
        }
        #expect(events == [.recovered(ms: 12_500)])
    }

    @Test("through evaluateAction: a stand-in's call is logged with its engine and outcome, and the provider's verdict ends the outage (#1768)")
    func outageLogThroughAStandIn() async throws {
        let ref = "gemini/model-\(UUID().uuidString)"
        let (config, suite) = settings(ref: ref); defer { teardown(suite) }
        let health = GuardTierHealth()
        health.announce = { _ in true }
        let verdict = "{\"decision\":\"ESCALATE\",\"reason\":\"r\"}"
        let engines: [String: AuxiliaryInferenceEngine] = [routed: Flaky([nil, nil, verdict], failing: down),
                                                           CloudAuxiliaryEngine.vibecopFallbackRole: Flaky([verdict])]
        let events = await logged {
            _ = await judge(config, engines: engines, health: health)       // the stand-in answers
            _ = await judge(config, engines: engines, health: health)       // the stand-in has no reply left: it fails
            _ = await judge(config, engines: engines, health: health)       // the provider is back
        }
        try #require(events.count == 5, "\(events)")
        #expect(events[0] == .fellBack(engine: .llamaCPP, loaded: true), "a scoped engine is one Iris holds")
        guard case .standInAnswered(.llamaCPP, _) = events[1] else { Issue.record("\(events)"); return }
        #expect(events[2] == .fellBack(engine: .llamaCPP, loaded: true))
        guard case .standInFailed(.llamaCPP, _) = events[3], case .recovered = events[4] else { Issue.record("\(events)"); return }
        VibecopOutage.answered(ref: ref)
    }

    /// The routed call as `AppState.consultVibecop` makes it, through `routedVibecopVerdict`: bounded, and a call with no
    /// verdict asks.
    private func consulted(_ config: ConfigManager, ref: String, engines: [String: AuxiliaryInferenceEngine],
                           health: GuardTierHealth) async -> VibecopDecision? {
        await AppState.routedVibecopVerdict(seconds: 5, routedRef: ref, named: VibecopOutage.displayName(ref, config: config)) {
            await self.judge(config, engines: engines, health: health)
        }
    }

    @Test("with nothing to stand in, each call that asks is logged once, and so is the verdict that ends it (#1768, dev-3's review)")
    func outageLogWithNoStandIn() async {
        let ref = "gemini/model-\(UUID().uuidString)"
        let (config, suite) = settings(ref: ref); defer { teardown(suite) }
        let health = GuardTierHealth()
        health.announce = { _ in true }
        let verdict = "{\"decision\":\"ESCALATE\",\"reason\":\"r\"}"
        let engines: [String: AuxiliaryInferenceEngine] = [routed: Flaky([nil, nil, verdict], failing: down)]
        let events = await logged {
            _ = await consulted(config, ref: ref, engines: engines, health: health)
            _ = await consulted(config, ref: ref, engines: engines, health: health)
        }
        #expect(events == [.asks, .asks], "one per call, not once per outage: the gaps between calls are what's measured")
        let ended = await logged {
            _ = await consulted(config, ref: ref, engines: engines, health: health)
        }
        guard case .recovered = ended.first, ended.count == 1 else { Issue.record("\(ended)"); return }
        VibecopOutage.answered(ref: ref)
    }

    @Test("an errored call alone logs no ask: its caller does, once, or a failed call would count twice (#1768, dev-3's review)")
    func outageLogErrorLogsNoAsk() async {
        let ref = "gemini/model-\(UUID().uuidString)"
        let (config, suite) = settings(ref: ref); defer { teardown(suite) }
        let health = GuardTierHealth()
        health.announce = { _ in true }
        let events = await logged { _ = await judge(config, engines: [routed: Flaky([], failing: down)], health: health) }
        #expect(events.isEmpty, "\(events)")
        VibecopOutage.answered(ref: ref)
        VibecopOutageLog.answered(ref: ref)
    }

    @Test("a stand-in the call's cancellation stops is logged as cut off, not as failed (#1768)")
    func outageLogCutOff() async throws {
        let ref = "gemini/model-\(UUID().uuidString)"
        let (config, suite) = settings(ref: ref); defer { teardown(suite) }
        let health = GuardTierHealth()
        health.announce = { _ in true }
        let events = Locked<[VibecopOutageLog.Event]>([])
        let started = Locked(false)
        let engines: [String: AuxiliaryInferenceEngine] = [routed: Flaky([], failing: down),
                                                           CloudAuxiliaryEngine.vibecopFallbackRole: Hanging(started: started)]
        let task = Task { @MainActor in
            await VibecopOutageLog.$recordEvent.withValue({ event in events.mutate { $0.append(event) } }) {
                await self.judge(config, engines: engines, health: health)
            }
        }
        // Cancelled once the stand-in is judging, not after a fixed wait a busy main actor can outlast (dev-3's review).
        let deadline = TestClock.deadline(10)
        while !started.value, TestClock.now() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(started.value, "the stand-in never began")
        task.cancel()
        _ = try await value(of: task, within: 10)
        guard events.value.count == 2, case .standInCutOff(.llamaCPP, _) = events.value[1] else { Issue.record("\(events.value)"); return }
        VibecopOutage.answered(ref: ref)
        VibecopOutageLog.answered(ref: ref)
    }

    @Test("a stand-in that runs out the bound asks too, and is logged as cut off then asking (#1768 on #1764)")
    func outageLogStandInTimeoutAsks() async throws {
        let ref = "gemini/model-\(UUID().uuidString)"
        let (config, suite) = settings(ref: ref); defer { teardown(suite) }
        let health = GuardTierHealth()
        health.announce = { _ in true }
        let engines: [String: AuxiliaryInferenceEngine] = [routed: Flaky([], failing: down), CloudAuxiliaryEngine.vibecopFallbackRole: Hanging()]
        let events = await logged {
            _ = await AppState.routedVibecopVerdict(seconds: 1, routedRef: ref, named: VibecopOutage.displayName(ref, config: config)) {
                await self.judge(config, engines: engines, health: health)
            }
        }
        #expect(events.first == .fellBack(engine: .llamaCPP, loaded: true), "\(events)")
        #expect(events.filter { $0 == .asks }.count == 1, "the call asks once, though the stand-in was the slow one: \(events)")
        VibecopOutage.answered(ref: ref)
        VibecopOutageLog.answered(ref: ref)
    }
}
