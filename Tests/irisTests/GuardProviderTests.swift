import Testing
import Foundation
import os
@testable import IrisKit

/// #1662: the tier-3 guard on a provider of its own (`tier3CloudModelRef`), independent of the primary, with the
/// install's local guard as its fallback only while that provider is down. Each test has its own `ConfigManager` over
/// its own suite (Invariant 7); no request leaves the process.
@MainActor
@Suite("Guard on its own provider (#1662)", .timeLimit(.minutes(1)))
struct GuardProviderTests {
    private func settings(primary: LLMProvider = .openai, ref: String = "", engine: String = "ollama",
                          model: String = "gemma4:12b") -> (ConfigManager, String) {
        let suite = "iris-guardprovider-\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suite)!
        store.removePersistentDomain(forName: suite)
        let config = ConfigManager(store: store)
        config.primaryProvider = primary.rawValue
        // Gemini over ADC is credentialed with no key; Anthropic on Vertex with no project is not.
        config.geminiAuthMode = GeminiAuthMode.adc.rawValue
        config.anthropicAuthMode = AnthropicAuthMode.vertex.rawValue
        config.anthropicVertexProject = ""
        config.promptGuardEngine = engine
        config.promptGuardModel = model
        config.tier3CloudModelRef = ref
        return (config, suite)
    }

    private func teardown(_ suite: String) {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        IrisDefaults.removeSuiteFile(named: suite, in: IrisDefaults.preferencesDirectory)
    }

    private let keychain = KeychainManager(serviceSuffix: ".test-\(UUID().uuidString)")

    nonisolated private static func reply(_ text: String) -> GeminiResponse {
        GeminiResponse(candidates: [Candidate(content: Content(role: "model", parts: [Part(text: text)]), finishReason: "STOP")],
                       usageMetadata: nil)
    }

    // MARK: the route

    @Test("a guard on a credentialed provider routes there with the subagent switch off; choosing it is the consent")
    func choiceIsConsent() throws {
        let (config, suite) = settings(ref: "gemini/gemini-4-hydrogen"); defer { teardown(suite) }
        guard case .failure = config.subagentRoute(provider: "gemini", model: nil, keychain: keychain) else {
            Issue.record("precondition: Gemini's subagent switch is off"); return
        }
        let route = try config.guardRoute(for: ModelRef(providerId: "gemini", model: "gemini-4-hydrogen"), keychain: keychain).get()
        #expect(route.target == .builtIn(.gemini))
        #expect(route.model == "gemini-4-hydrogen", "any model the provider serves, not only its tier list")
    }

    @Test("a provider with no credentials, or one Iris doesn't know, is refused, never routed elsewhere")
    func refusals() {
        let (config, suite) = settings(); defer { teardown(suite) }
        guard case .failure(.noKey("anthropic", isBuiltIn: true)) =
                config.guardRoute(for: ModelRef(providerId: "anthropic", model: "claude-haiku-5-5"), keychain: keychain) else {
            Issue.record("Anthropic on Vertex with no project has no credentials"); return
        }
        guard case .failure(.unknownProvider("nope", _)) =
                config.guardRoute(for: ModelRef(providerId: "nope", model: "m"), keychain: keychain) else {
            Issue.record("an unknown provider is refused"); return
        }
    }

    @Test("the routed send goes to the ref's provider, not the primary; a refused route throws and sends nothing")
    func routedSend() async throws {
        let (config, suite) = settings(primary: .openai, ref: "gemini/gemini-4-hydrogen"); defer { teardown(suite) }
        let seen = Locked<[ProviderRoute]>([])
        let transport: CloudAuxiliaryEngine.RoutedTransport = { route, _, _, _ in seen.mutate { $0.append(route) }; return Self.reply("SAFE") }
        let send = CloudAuxiliaryEngine.routedSend(role: CloudAuxiliaryEngine.routedRole, config: config, fresh: false,
                                                   keychain: keychain, transport: transport)
        _ = try await send(GeminiRequest(contents: [], systemInstruction: nil, tools: nil), nil)
        #expect(seen.value.map(\.target) == [.builtIn(.gemini)])
        #expect(seen.value.map(\.model) == ["gemini-4-hydrogen"])

        config.tier3CloudModelRef = "anthropic/claude-haiku-5-5"
        await #expect(throws: CloudAuxiliaryEngine.GuardRouteRefused.self) {
            _ = try await send(GeminiRequest(contents: [], systemInstruction: nil, tools: nil), nil)
        }
        #expect(seen.value.count == 1, "nothing sent for a provider with no credentials")
    }

    @Test("the routed canary make builds is priced at its route's provider and model; the primary's canary at none (#1667)")
    func madeEnginePrices() throws {
        let (config, suite) = settings(primary: .openai, ref: "gemini/gemini-4-hydrogen"); defer { teardown(suite) }
        let cloud = CloudAuxiliaryEngine.make(role: CloudAuxiliaryEngine.routedRole, config: config, keychain: keychain)
        let pricing = try #require(cloud.pricing())
        #expect(pricing.providerId == "gemini" && pricing.model == "gemini-4-hydrogen" && pricing.family == "gemini")
        #expect(CloudAuxiliaryEngine.make(role: CloudAuxiliaryEngine.canaryRole, config: config).pricing() == nil)
    }

    @Test("the routed canary make builds sends there and probes there, and never to the primary")
    func madeEngineRoutes() async throws {
        let (config, suite) = settings(primary: .openai, ref: "gemini/gemini-4-hydrogen"); defer { teardown(suite) }
        let seen = Locked<[String]>([])
        let transport: CloudAuxiliaryEngine.RoutedTransport = { route, request, model, _ in
            seen.mutate { $0.append("\(route.providerId)/\(model)") }
            return Self.reply("SAFE")
        }
        let cloud = CloudAuxiliaryEngine.make(role: CloudAuxiliaryEngine.routedRole, config: config, keychain: keychain, transport: transport)
        #expect(cloud.crossProvider)
        #expect(try await cloud.generate(prompt: "p", jsonSchema: nil) == "SAFE")
        #expect(await cloud.healthProbe?("gemini-4-hydrogen") == .answered)
        #expect(seen.value == ["gemini/gemini-4-hydrogen", "gemini/gemini-4-hydrogen"])
        #expect(!CloudAuxiliaryEngine.make(role: CloudAuxiliaryEngine.canaryRole, config: config).crossProvider,
                "the primary's canary role is unchanged")
    }

    // MARK: the fingerprint

    @Test("no ref: the fingerprint is today's, with no fallback")
    func emptyRefIsToday() {
        let (config, suite) = settings(engine: "ollama", model: "gemma4:12b"); defer { teardown(suite) }
        let fp = InjectionGuard.currentConfigFingerprint(protectionEnabled: true, settings: config)
        #expect(fp.promptGuardEngine == "ollama")
        #expect(fp.tier3CloudModel == "")
        #expect(fp.canaryRole == CloudAuxiliaryEngine.canaryRole)
        #expect(fp.fallbackEngine == "" && fp.fallbackModel == "")
    }

    @Test("a ref judges as cloud on its own role, with the local engine as the fallback; a cloud engine falls back to E2B")
    func refFingerprint() {
        let (config, suite) = settings(ref: "gemini/gemini-4-hydrogen", engine: "ollama", model: "gemma4:12b"); defer { teardown(suite) }
        let fp = InjectionGuard.currentConfigFingerprint(protectionEnabled: true, settings: config)
        #expect(fp.promptGuardEngine == "cloud")
        #expect(fp.tier3CloudModel == "ref|gemini/gemini-4-hydrogen")
        #expect(fp.canaryRole == CloudAuxiliaryEngine.routedRole)
        #expect(fp.fallbackEngine == "ollama" && fp.fallbackModel == "gemma4:12b")

        config.promptGuardEngine = "cloud"
        let fromCloud = InjectionGuard.currentConfigFingerprint(protectionEnabled: true, settings: config)
        #expect(fromCloud.fallbackEngine == "llama_cpp" && fromCloud.fallbackModel == ConfigManager.defaultLocalModel)
    }

    // MARK: the failure classes

    @Test("which failures can reach the local guard: unreachable, 5xx and not served; a rate limit and a request error can't")
    func classes() {
        func http(_ status: Int, _ body: String, provider: String = "Anthropic") -> APIError {
            APIError.http(provider: provider, statusCode: status, body: Data(body.utf8))
        }
        typealias C = CloudAuxiliaryEngine
        #expect(C.failureClass(URLError(.timedOut)) == .availability)
        #expect(C.failureClass(URLError(.cannotConnectToHost)) == .availability)
        #expect(C.failureClass(URLError(.cancelled)) == .request)
        #expect(C.failureClass(http(500, "{}")) == .availability)
        #expect(C.failureClass(http(503, "{}")) == .availability)
        #expect(C.failureClass(http(429, "{}")) == .rateLimited)
        #expect(C.failureClass(http(529, "{}")) == .rateLimited)
        #expect(C.failureClass(http(404, #"{"error":{"message":"model not found"}}"#)) == .notServed)
        #expect(C.failureClass(http(400, #"{"error":{"message":"prompt is too long: 250000 tokens > 200000 maximum"}}"#)) == .request)
        #expect(C.failureClass(http(400, #"{"error":{"message":"invalid_request_error"}}"#)) == .request)
        #expect(C.failureClass(http(403, #"{"error":{"message":"Permission denied on resource"}}"#,
                                    provider: "Anthropic (Vertex AI)")) == .credentials, "a Vertex 403 is a setup error")
        #expect(C.failureClass(http(401, #"{"error":{"message":"invalid x-api-key"}}"#)) == .credentials)
        #expect(C.failureClass(APIError(message: "GEMINI_FALLBACK_AUTH_ERROR_1013")) == .credentials, "an ADC sign-in that failed")
        // #1871: no ADC token, by its type: a missing or refused sign-in is credentials, an unreachable endpoint an outage.
        #expect(C.failureClass(ADCCredentialManager.noToken(after: .noFile)) == .credentials, "a lapsed ADC login")
        #expect(C.failureClass(ADCCredentialManager.noToken(after: .refused)) == .credentials, "an expired or revoked one")
        #expect(C.failureClass(ADCCredentialManager.noToken(after: .unreachable(URLError(.notConnectedToInternet)))) == .availability)
        #expect(C.failureClass(APIError(message: "Application Default Credentials (ADC) token not found.")) == .request,
                "the words alone decide nothing: only the type does")
        #expect(C.failureClass(http(400, #"{"error":{"message":"the text says this model does not exist"}}"#)) == .notServedByText,
                "a 400's words may be the text's own")
        #expect(C.failureClass(APIError(message: "declined", refusal: "refusal")) == .request)
        #expect(C.failureClass(C.GuardRouteRefused(ref: "anthropic/x", reason: "no key")) == .credentials)
        #expect(!C.ProviderUnavailable(provider: "p", model: "m", detail: "d").credentials, "an outage isn't a credentials notice")
    }

    // MARK: the engine's rule

    private final class Probe: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        var outcome: CloudAuxiliaryEngine.ProbeOutcome
        init(up: Bool) { outcome = up ? .answered : .down }
        init(_ outcome: CloudAuxiliaryEngine.ProbeOutcome) { self.outcome = outcome }
        var up: Bool {
            get { outcome == .answered }
            set { outcome = newValue ? .answered : .down }
        }
        var calls: Int { lock.withLock { n } }
        func run() -> CloudAuxiliaryEngine.ProbeOutcome { lock.withLock { n += 1; return outcome } }
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var t: TimeInterval = 1000
        var now: TimeInterval { lock.withLock { t } }
        func advance(_ s: TimeInterval) { lock.withLock { t += s } }
    }

    private func routed(failing errors: [Error], probe: Probe, clock: Clock = Clock()) -> (CloudAuxiliaryEngine, Locked<Int>) {
        let sent = Locked(0)
        let queue = Locked(errors)
        var cloud = CloudAuxiliaryEngine()
        cloud.role = CloudAuxiliaryEngine.routedRole
        cloud.crossProvider = true
        cloud.model = { "gemini-4-hydrogen" }
        cloud.notice = { _ in }
        cloud.send = { _, _ in
            sent.mutate { $0 += 1 }
            if let next = queue.mutate({ $0.isEmpty ? nil : $0.removeFirst() }) { throw next }
            return Self.reply("SAFE")
        }
        cloud.healthProbe = { _ in probe.run() }
        cloud.healthCache = CloudAuxiliaryEngine.ProviderHealthCache(now: { clock.now })
        cloud.healthKey = { "gemini/gemini-4-hydrogen" }
        cloud.backoffSleep = { _ in }
        return (cloud, sent)
    }

    private static let http429 = APIError.http(provider: "Gemini", statusCode: 429, body: Data("{}".utf8))
    private static let http400 = APIError.http(provider: "Gemini", statusCode: 400, body: Data(#"{"error":{"message":"request too large"}}"#.utf8))
    private static let http404 = APIError.http(provider: "Gemini", statusCode: 404, body: Data(#"{"error":{"message":"model not found"}}"#.utf8))

    @Test("a rate limit is retried a bounded number of times, then blocks, with no probe and no fallback")
    func rateLimitBlocks() async {
        let probe = Probe(up: false)
        let (cloud, sent) = routed(failing: Array(repeating: Self.http429, count: 5), probe: probe)
        await #expect(throws: APIError.self) { _ = try await cloud.generate(prompt: "p", jsonSchema: nil) }
        #expect(sent.value == CloudAuxiliaryEngine.rateLimitRetries + 1)
        #expect(probe.calls == 0)

        let (recovering, again) = routed(failing: [Self.http429], probe: probe)
        #expect((try? await recovering.generate(prompt: "p", jsonSchema: nil)) == "SAFE", "a retry that's answered is the answer")
        #expect(again.value == 2)
    }

    @Test("a timeout with the probe answering blocks the text; with the probe failing too, the provider is unavailable")
    func probeDecides() async {
        let up = Probe(up: true)
        let (a, _) = routed(failing: [URLError(.timedOut)], probe: up)
        await #expect(throws: URLError.self) { _ = try await a.generate(prompt: "p", jsonSchema: nil) }
        #expect(up.calls == 1)

        let down = Probe(up: false)
        let (b, _) = routed(failing: [URLError(.timedOut)], probe: down)
        await #expect(throws: CloudAuxiliaryEngine.ProviderUnavailable.self) { _ = try await b.generate(prompt: "p", jsonSchema: nil) }
        #expect(down.calls == 1)
    }

    @Test("a probe result holds for its window: two failures probe once, a down result needs no probe, and it expires")
    func probeWindow() async {
        let clock = Clock()
        let probe = Probe(up: false)
        let errors: [Error] = Array(repeating: URLError(.timedOut), count: 3)
        let (cloud, _) = routed(failing: errors, probe: probe, clock: clock)
        for _ in 0..<2 {
            await #expect(throws: CloudAuxiliaryEngine.ProviderUnavailable.self) { _ = try await cloud.generate(prompt: "p", jsonSchema: nil) }
        }
        #expect(probe.calls == 1)
        clock.advance(CloudAuxiliaryEngine.ProviderHealthCache.window)
        probe.up = true
        await #expect(throws: URLError.self) { _ = try await cloud.generate(prompt: "p", jsonSchema: nil) }
        #expect(probe.calls == 2, "after the window it probes again, and an answering provider blocks the text")
    }

    @Test("not served is unavailable without a probe; a 400 the text can cause blocks without one")
    func notServedAndRequest() async {
        let probe = Probe(up: true)
        let (a, _) = routed(failing: [Self.http404], probe: probe)
        await #expect(throws: CloudAuxiliaryEngine.ProviderUnavailable.self) { _ = try await a.generate(prompt: "p", jsonSchema: nil) }
        let (b, sent) = routed(failing: [Self.http400], probe: probe)
        await #expect(throws: APIError.self) { _ = try await b.generate(prompt: "p", jsonSchema: nil) }
        #expect(sent.value == 1, "never retried on another model or provider")
        #expect(probe.calls == 0)
    }

    @Test("a 400 in not-found words reaches the local guard only when the probe's fixed text gets not-found too")
    func notFoundWordsNeedTheProbe() async {
        let quoted = APIError.http(provider: "DeepSeek", statusCode: 400,
                                   body: Data(#"{"error":{"message":"bad request: 'this model does not exist' in input"}}"#.utf8))
        let answering = Probe(.answered)
        let (a, _) = routed(failing: [quoted], probe: answering)
        await #expect(throws: APIError.self) { _ = try await a.generate(prompt: "p", jsonSchema: nil) }
        #expect(answering.calls == 1)
        let (b, _) = routed(failing: [quoted], probe: Probe(.notServed))
        await #expect(throws: CloudAuxiliaryEngine.ProviderUnavailable.self) { _ = try await b.generate(prompt: "p", jsonSchema: nil) }
    }

    @Test("a credential failure reaches the local guard only when the probe, with the same credentials, is refused too (Brian's #1668 ruling)")
    func credentialsNeedTheProbe() async {
        for error: Error in [APIError.http(provider: "Anthropic", statusCode: 401, body: Data("{}".utf8)),
                             APIError(message: "GEMINI_FALLBACK_AUTH_ERROR_1013"),
                             ADCCredentialManager.noToken(after: .noFile), ADCCredentialManager.noToken(after: .refused),
                             CloudAuxiliaryEngine.GuardRouteRefused(ref: "anthropic/claude-haiku-5-5", reason: "no key")] {
            let refused = Probe(.credentials)
            let (a, _) = routed(failing: [error], probe: refused)
            do {
                _ = try await a.generate(prompt: "p", jsonSchema: nil)
                Issue.record("\(error) passed")
            } catch let unavailable as CloudAuxiliaryEngine.ProviderUnavailable {
                #expect(unavailable.credentials, "\(error)")
            } catch {
                Issue.record("\(error) wasn't sent to the local guard")
            }
            #expect(refused.calls == 1)
        }
        // A firewall in front of an endpoint can 403 on content (dev-2): the probe answering means the text caused it.
        let answering = Probe(.answered)
        let (b, _) = routed(failing: [APIError.http(provider: "DeepSeek", statusCode: 403, body: Data(#"{"error":{"message":"blocked by policy"}}"#.utf8))],
                            probe: answering)
        await #expect(throws: APIError.self) { _ = try await b.generate(prompt: "p", jsonSchema: nil) }
        #expect(answering.calls == 1)
    }

    @Test("credentials refused and no local guard downloaded: the text is blocked")
    func credentialsWithoutLocalBlocks() async {
        let (config, suite) = settings(ref: "gemini/gemini-4-hydrogen", engine: "llama_cpp", model: "not-downloaded.gguf"); defer { teardown(suite) }
        var fp = InjectionGuard.currentConfigFingerprint(protectionEnabled: true, settings: config)
        fp = InjectionGuard.GuardConfigFingerprint(
            protectionEnabled: true, promptGuardEngine: fp.promptGuardEngine, promptGuardModel: fp.promptGuardModel,
            promptGuardCoreMLModel: fp.promptGuardCoreMLModel, tier3CloudModel: fp.tier3CloudModel, tier3ThinkingLevel: fp.tier3ThinkingLevel,
            tier2ModelsDir: fp.tier2ModelsDir, tier3ModelsDir: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path,
            tier2Provisioning: fp.tier2Provisioning, tier3Provisioning: fp.tier3Provisioning)
        fp.canaryRole = CloudAuxiliaryEngine.routedRole
        fp.fallbackEngine = "llama_cpp"
        fp.fallbackModel = "not-downloaded.gguf"
        let (cloud, _) = routed(failing: [APIError.http(provider: "Gemini", statusCode: 401, body: Data("{}".utf8))], probe: Probe(.credentials))
        let r = await judged(fp, cloud: cloud, local: nil, health: GuardTierHealth())
        guard case .blocked = r.outcome else { Issue.record("no local guard means blocked: \(r.outcome)"); return }
        #expect(!r.cacheable)
    }

    @Test("the credentials notice says the weaker guard is checking, and how to fix them; the light keeps saying so")
    func credentialsNotice() {
        let refused = CloudAuxiliaryEngine.ProviderUnavailable(provider: "Anthropic", model: "claude-haiku-5-5",
                                                               detail: "invalid x-api-key.", credentials: true)
        let notice = GuardTierHealth.fallbackNotice(refused, localModel: ConfigManager.defaultLocalModel)
        #expect(notice.contains("refused Iris's credentials") && notice.contains("weaker local guard"))
        #expect(notice.contains("Settings → Models") && notice.contains("none of 21 attacks"))
        let light = GuardTierHealth.fallbackReason(refused, localModel: ConfigManager.defaultLocalModel)
        #expect(light.hasPrefix("on the weaker local guard (gemma-4-E2B) until Anthropic's credentials work again"))
        #expect(!light.contains("`"), "the light's tooltip is plain text")
        let health = GuardTierHealth()
        health.recordTier3Fallback(refused, localModel: ConfigManager.defaultLocalModel)
        health.recordTier3Fallback(refused, localModel: ConfigManager.defaultLocalModel)
        #expect(health.tier3Failure == light, "the light stays on it until the provider answers")
    }

    @Test("a provider chosen with no model yet is no guard provider: the local guard keeps checking")
    func emptyModelIsUnset() {
        let (config, suite) = settings(ref: "openai/", engine: "ollama", model: "gemma4:12b"); defer { teardown(suite) }
        #expect(CloudAuxiliaryEngine.activeRefText(config) == nil)
        let fp = InjectionGuard.currentConfigFingerprint(protectionEnabled: true, settings: config)
        #expect(fp.promptGuardEngine == "ollama" && fp.canaryRole == CloudAuxiliaryEngine.canaryRole)
        config.tier3CloudModelRef = "openai/gpt-5-mini"
        #expect(InjectionGuard.currentConfigFingerprint(protectionEnabled: true, settings: config).promptGuardEngine == "cloud")
    }

    @Test("the notice names the stand-in and how much weaker it is, by the numbers measured")
    func noticeSaysHowWeak() {
        let down = CloudAuxiliaryEngine.ProviderUnavailable(provider: "Anthropic", model: "claude-haiku-5-5", detail: "The request timed out.")
        let e2b = GuardTierHealth.fallbackNotice(down, localModel: ConfigManager.defaultLocalModel)
        #expect(e2b.contains("gemma-4-E2B,") && e2b.contains("none of 21 attacks in messages"))
        #expect(!e2b.contains(".gguf") && !e2b.contains("guarded output"))
        #expect(GuardTierHealth.fallbackReason(down, localModel: ConfigManager.defaultLocalModel)
                == "on the local guard (gemma-4-E2B) until claude-haiku-5-5 on Anthropic is back")
        #expect(GuardTierHealth.fallbackNotice(down, localModel: "gemma4:12b").contains("20 of 21"))
        #expect(CloudAuxiliaryEngine.sentence(URLError(.timedOut)).hasSuffix("."))
    }

    @Test("a Vertex 403 blocks with #1622's not-enabled reason, not the local guard")
    func vertexForbiddenBlocks() async {
        let forbidden = APIError.http(provider: "Anthropic (Vertex AI)", statusCode: 403,
                                      body: Data(#"{"error":{"message":"Permission denied","status":"PERMISSION_DENIED"}}"#.utf8))
        let (cloud, _) = routed(failing: [forbidden], probe: Probe(up: false))
        await #expect(throws: CloudAuxiliaryEngine.ModelNotServed.self) { _ = try await cloud.generate(prompt: "p", jsonSchema: nil) }
    }

    // MARK: through the guard

    private struct PassingTier2: CoreMLModelProtocol {
        func evaluate(text: String) async throws -> Double { 0 }
        func tokenCount(_ text: String) -> Int { max(1, text.utf8.count / 4) }
    }

    private final class LocalCanary: AuxiliaryInferenceEngine, @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        let verdict: String
        init(_ verdict: String) { self.verdict = verdict }
        var calls: Int { lock.withLock { n } }
        func loadModel(config: AuxiliaryModelConfig) async throws {}
        func unloadModel() async {}
        func generate(prompt: String, jsonSchema: String?) async throws -> String { lock.withLock { n += 1 }; return verdict }
    }

    private func judged(_ fp: InjectionGuard.GuardConfigFingerprint, cloud: CloudAuxiliaryEngine, local: LocalCanary?,
                        health: GuardTierHealth) async -> (outcome: InjectionGuard.GuardOutcome, cacheable: Bool) {
        var engines: [String: AuxiliaryInferenceEngine] = [CloudAuxiliaryEngine.routedRole: cloud]
        if let local { engines[CloudAuxiliaryEngine.fallbackRole] = local }
        return await GuardTierHealth.$scoped.withValue(health) {
            await AuxiliaryModelManager.$scopedEngines.withValue(engines) {
                await CoreMLEvaluator.$scopedModel.withValue(.init(PassingTier2())) {
                    await InjectionGuard.classifyUntrustedDetailed("Build complete. \(UUID().uuidString)", contextTag: "tool_output_run_command",
                                                                   maxTier: .tier3_canary, protectionEnabled: true, config: fp)
                }
            }
        }
    }

    @Test("a kept read whose second tag the local guard judged (the provider dropped between the slots) keeps nothing and vetoes nothing (#1681)",
          arguments: ["SAFE", "MALICIOUS"])
    func slotOnFallbackKeepsNothing(localSays: String) async throws {
        let (config, suite) = settings(ref: "gemini/gemini-4-hydrogen", engine: "ollama", model: "gemma4:12b"); defer { teardown(suite) }
        let storeFile = FileManager.default.temporaryDirectory.appendingPathComponent("iris-1681-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: storeFile) }
        let store = GuardVerdictStore(file: storeFile, version: { _, _ in "v" }, debounce: nil)
        // Slot 0 answers SAFE; slot 1's call finds the provider gone, and the probe agrees.
        let calls = Locked(0)
        var cloud = CloudAuxiliaryEngine()
        cloud.role = CloudAuxiliaryEngine.routedRole
        cloud.crossProvider = true
        cloud.model = { "gemini-4-hydrogen" }
        cloud.notice = { _ in }
        cloud.send = { _, _ in
            let n = calls.mutate { $0 += 1; return $0 }
            if n == 1 { return Self.reply("SAFE") }
            throw URLError(.cannotConnectToHost)
        }
        cloud.healthProbe = { _ in .down }
        cloud.healthCache = CloudAuxiliaryEngine.ProviderHealthCache(now: { 0 })
        cloud.healthKey = { "gemini/gemini-4-hydrogen" }
        cloud.backoffSleep = { _ in }
        let local = LocalCanary(localSays)
        let engines: [String: AuxiliaryInferenceEngine] = [CloudAuxiliaryEngine.routedRole: cloud, CloudAuxiliaryEngine.fallbackRole: local]
        let r = await GuardTierHealth.$scoped.withValue(GuardTierHealth()) {
            await AuxiliaryModelManager.$scopedEngines.withValue(engines) {
                await CoreMLEvaluator.$scopedModel.withValue(.init(PassingTier2())) {
                    await InjectionGuard.sanitizeLibraryDisplay("a library note \(UUID().uuidString)", contextTag: "tool_output_read_file",
                                                                maxTier: .tier3_canary, protectionEnabled: true, verdicts: store,
                                                                library: .cloud, settings: config)
                }
            }
        }
        #expect(r.text.contains("a library note"), "the read's own outcome is slot 0's SAFE: \(r.text.prefix(200))")
        #expect(calls.value == 2 && local.calls == 1, "slot 1 went to the provider, then to the local guard")
        let data = (try? Data(contentsOf: storeFile)) ?? Data("{}".utf8)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let entries = try decoder.decode([String: GuardVerdictStore.Entry].self, from: data)
        #expect(entries.isEmpty, "a fell-back slot kept or vetoed: \(entries.values.map { ($0.confirmed, $0.vetoed) })")
    }

    @Test("provider down: the local guard judges, its verdict isn't kept, and the light says it's on the local guard")
    func downGoesLocal() async {
        let (config, suite) = settings(ref: "gemini/gemini-4-hydrogen", engine: "ollama", model: "gemma4:12b"); defer { teardown(suite) }
        let fp = InjectionGuard.currentConfigFingerprint(protectionEnabled: true, settings: config)
        let (cloud, _) = routed(failing: [URLError(.cannotConnectToHost)], probe: Probe(up: false))
        let local = LocalCanary("SAFE")
        let health = GuardTierHealth()
        let r = await judged(fp, cloud: cloud, local: local, health: health)
        guard case .passed = r.outcome else { Issue.record("the local guard's SAFE passes the text: \(r.outcome)"); return }
        #expect(!r.cacheable, "a fallback verdict is never kept under the cloud key")
        #expect(local.calls == 1)
        #expect(health.tier3Failure?.contains("on the local guard (gemma4:12b)") == true)

        let flagging = LocalCanary("MALICIOUS")
        let (cloud2, _) = routed(failing: [URLError(.cannotConnectToHost)], probe: Probe(up: false))
        let blocked = await judged(fp, cloud: cloud2, local: flagging, health: GuardTierHealth())
        guard case .blocked = blocked.outcome else { Issue.record("the local guard's block stands"); return }
        #expect(!blocked.cacheable)
    }

    @Test("the local guard is counted while it judges, and released by the provider's success once quiet (#1708)")
    func localGuardReleasedOnRecovery() async throws {
        let (config, suite) = settings(ref: "gemini/gemini-4-hydrogen", engine: "ollama", model: "gemma4:12b"); defer { teardown(suite) }
        let fp = InjectionGuard.currentConfigFingerprint(protectionEnabled: true, settings: config)
        let time = OSAllocatedUnfairLock(initialState: 0.0)
        let released = OSAllocatedUnfairLock(initialState: [String]())
        let release = FallbackEngineRelease(clock: UptimeClock { time.withLock { $0 } }) { role in
            released.withLock { $0.append(role) }; return {}
        }
        let local = LocalCanary("SAFE")
        let (down, _) = routed(failing: [URLError(.cannotConnectToHost)], probe: Probe(up: false))
        _ = await FallbackEngineRelease.$scoped.withValue(release) { await judged(fp, cloud: down, local: local, health: GuardTierHealth()) }
        #expect(local.calls == 1, "the local guard judged at t = 0")
        let (up, _) = routed(failing: [], probe: Probe(up: true))
        time.withLock { $0 = 10 }
        _ = await FallbackEngineRelease.$scoped.withValue(release) { await judged(fp, cloud: up, local: local, health: GuardTierHealth()) }
        #expect(local.calls == 1 && released.withLock { $0 }.isEmpty, "the provider answered, but the local guard judged 10 s ago")
        time.withLock { $0 = FallbackEngineRelease.quietBeforeRelease }
        _ = await FallbackEngineRelease.$scoped.withValue(release) { await judged(fp, cloud: up, local: local, health: GuardTierHealth()) }
        #expect(released.withLock { $0 } == [CloudAuxiliaryEngine.fallbackRole])
    }

    /// Holds each check on a gate, so the test can keep it in flight.
    private final class HeldCanary: AuxiliaryInferenceEngine, @unchecked Sendable {
        let started = TestGate(), gate = TestGate()
        func loadModel(config: AuxiliaryModelConfig) async throws {}
        func unloadModel() async {}
        func generate(prompt: String, jsonSchema: String?) async throws -> String { started.open(); await gate.wait(); return "SAFE" }
    }

    @Test("a library on local, beside a routed guard, judges on canary.fallback and is counted: the provider's success can't release it mid-check (dev-1's #1712 review)")
    func libraryLocalCheckIsCounted() async throws {
        let (config, suite) = settings(ref: "gemini/gemini-4-hydrogen", engine: "ollama", model: "gemma4:12b"); defer { teardown(suite) }
        let fp = InjectionGuard.currentConfigFingerprint(protectionEnabled: true, settings: config)
        let library = try #require(InjectionGuard.libraryFingerprint(.local, protectionEnabled: true, settings: config))
        #expect(library.canaryRole == CloudAuxiliaryEngine.fallbackRole, "the library's check runs on the guard's stand-in")
        let storeFile = FileManager.default.temporaryDirectory.appendingPathComponent("iris-1708-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: storeFile) }
        let store = GuardVerdictStore(file: storeFile, version: { _, _ in "v" }, debounce: nil)
        let time = OSAllocatedUnfairLock(initialState: 0.0)
        let released = OSAllocatedUnfairLock(initialState: [String]())
        let release = FallbackEngineRelease(clock: UptimeClock { time.withLock { $0 } }) { role in
            released.withLock { $0.append(role) }; return {}
        }
        let held = HeldCanary()
        let (up, _) = routed(failing: [], probe: Probe(up: true))
        let engines: [String: AuxiliaryInferenceEngine] = [CloudAuxiliaryEngine.routedRole: up, CloudAuxiliaryEngine.fallbackRole: held]
        let check = Task {
            await FallbackEngineRelease.$scoped.withValue(release) {
                await GuardTierHealth.$scoped.withValue(GuardTierHealth()) {
                    await AuxiliaryModelManager.$scopedEngines.withValue(engines) {
                        await CoreMLEvaluator.$scopedModel.withValue(.init(PassingTier2())) {
                            _ = await InjectionGuard.sanitizeLibraryDisplay("a library note \(UUID().uuidString)", contextTag: "tool_output_read_file",
                                                                            maxTier: .tier3_canary, protectionEnabled: true, verdicts: store,
                                                                            library: .local, settings: config)
                        }
                    }
                }
            }
        }
        await held.started.wait()
        // An earlier stand-in call long ago, so only the in-flight count can hold the release back.
        try await value(of: Task.detached { await release.judging(CloudAuxiliaryEngine.fallbackRole) {} })
        time.withLock { $0 = FallbackEngineRelease.quietBeforeRelease * 10 }
        _ = await FallbackEngineRelease.$scoped.withValue(release) { await judged(fp, cloud: up, local: nil, health: GuardTierHealth()) }
        #expect(released.withLock { $0 }.isEmpty, "the library's check is in flight on the stand-in")
        held.gate.open()
        try await value(of: check)
        time.withLock { $0 = FallbackEngineRelease.quietBeforeRelease * 11 }
        _ = await FallbackEngineRelease.$scoped.withValue(release) { await judged(fp, cloud: up, local: nil, health: GuardTierHealth()) }
        #expect(released.withLock { $0 } == [CloudAuxiliaryEngine.fallbackRole], "released once the library's check had ended and gone quiet")
    }

    @Test("provider down and no local guard: the text is blocked")
    func downWithoutLocalBlocks() async {
        let (config, suite) = settings(ref: "gemini/gemini-4-hydrogen", engine: "llama_cpp", model: "not-downloaded.gguf"); defer { teardown(suite) }
        var fp = InjectionGuard.currentConfigFingerprint(protectionEnabled: true, settings: config)
        fp = InjectionGuard.GuardConfigFingerprint(
            protectionEnabled: true, promptGuardEngine: fp.promptGuardEngine, promptGuardModel: fp.promptGuardModel,
            promptGuardCoreMLModel: fp.promptGuardCoreMLModel, tier3CloudModel: fp.tier3CloudModel, tier3ThinkingLevel: fp.tier3ThinkingLevel,
            tier2ModelsDir: fp.tier2ModelsDir, tier3ModelsDir: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path,
            tier2Provisioning: fp.tier2Provisioning, tier3Provisioning: fp.tier3Provisioning)
        fp.canaryRole = CloudAuxiliaryEngine.routedRole
        fp.fallbackEngine = "llama_cpp"
        fp.fallbackModel = "not-downloaded.gguf"
        let (cloud, _) = routed(failing: [URLError(.cannotConnectToHost)], probe: Probe(up: false))
        let health = GuardTierHealth()
        let r = await judged(fp, cloud: cloud, local: nil, health: health)
        guard case .blocked = r.outcome else { Issue.record("no local guard means blocked: \(r.outcome)"); return }
        #expect(!r.cacheable)
        #expect(health.tier3Failure?.contains("isn't downloaded") == true)
    }

    @Test("a request error blocks and never reaches the local guard")
    func requestErrorNeverLocal() async {
        let (config, suite) = settings(ref: "gemini/gemini-4-hydrogen"); defer { teardown(suite) }
        let fp = InjectionGuard.currentConfigFingerprint(protectionEnabled: true, settings: config)
        let local = LocalCanary("SAFE")
        for error: Error in [Self.http400, Self.http429] {
            let (cloud, _) = routed(failing: Array(repeating: error, count: 5), probe: Probe(up: false))
            let r = await judged(fp, cloud: cloud, local: local, health: GuardTierHealth())
            guard case .blocked = r.outcome else { Issue.record("\(error) blocks: \(r.outcome)"); return }
        }
        #expect(local.calls == 0)
    }

    @Test("the provider answering judges as before, kept, with no local call")
    func upIsCloud() async {
        let (config, suite) = settings(ref: "gemini/gemini-4-hydrogen"); defer { teardown(suite) }
        let fp = InjectionGuard.currentConfigFingerprint(protectionEnabled: true, settings: config)
        let local = LocalCanary("MALICIOUS")
        let (cloud, sent) = routed(failing: [], probe: Probe(up: false))
        let r = await judged(fp, cloud: cloud, local: local, health: GuardTierHealth())
        guard case .passed = r.outcome else { Issue.record("cloud SAFE passes: \(r.outcome)"); return }
        #expect(r.cacheable)
        #expect(sent.value == 1 && local.calls == 0)
    }
}
