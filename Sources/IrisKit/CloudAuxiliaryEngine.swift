import Foundation

/// Whether a hedge fired for the call in scope, independent of whether it also landed a usable
/// answer (#876 review 2): a stalled leg that loses the race reports no usage, so `GuardUsage`
/// alone can't say a hedge happened. Task-local, the same seam as `GuardUsage.sink`.
enum HedgeSignal {
    @TaskLocal static var onFired: (@Sendable () -> Void)?
}

/// A guard on the primary provider. Vibecop (#620) asks the model set in Settings
/// (`vibecopCloudModel`), or the easy tier's when none is. Tier 3's canary (#800) asks
/// `tier3CloudModel`, else Vibecop's, else the easy tier's, and may send a thinking level. A model the provider does not have falls back to the easy tier for
/// that call, with one notice per model, so a typo never quietly turns every check into a prompt.
struct CloudAuxiliaryEngine: AuxiliaryInferenceEngine {
    typealias Send = @Sendable (GeminiRequest, String?) async throws -> GeminiResponse

    /// The provider doesn't serve the easy tier's model (#1610): a 404, or a 400 in not-found words
    /// (`isModelUnavailable`). Thrown in place of the raw `APIError` so the guard can say what it is and how to fix
    /// it; the check still fails closed.
    struct ModelNotServed: LocalizedError, Equatable {
        let provider: String
        let model: String
        /// The provider's own words, which may name a project or region instead.
        let detail: String
        /// A Vertex 403 rather than a not-found (#1622): the model is there, but not enabled for the project or not
        /// allowed to the account, so the fix is in Model Garden and IAM before it's another model.
        var forbidden = false
        /// The Vertex AI project the call went to, so the notice can name it (#1622). Nil off Vertex.
        var project: String? = nil
        var errorDescription: String? { "model not served by this provider (\(provider), \(model)): \(detail)" }
        /// Claude through Vertex AI, where a model also has to be enabled for the project in Model Garden (#1622).
        var onAnthropicVertex: Bool { AnthropicTransport.isVertexLabel(provider) }
    }

    /// The role tier 3's canary engine is built for.
    static let canaryRole = "canary"

    /// Tier 3 runs as "canary"; Settings tests it as "promptGuard" (`ModelLoadPurpose`), and the test
    /// must ask what the guard asks.
    static func isTier3(_ role: String) -> Bool { ModelLoadPurpose(role: role) == .guardTier3 }

    /// The model the Settings name for `role`, trimmed, or nil for the easy tier. A canary's own
    /// field comes first and falls back to Vibecop's, which is what tier 3 used before it had one.
    static func configuredModel(role: String, config: ConfigManager) -> String? {
        func trimmed(_ text: String) -> String? {
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        }
        if isTier3(role), let own = trimmed(config.tier3CloudModel) { return own }
        return trimmed(config.vibecopCloudModel)
    }

    /// What a call for `role` asks, the easy tier's model when none is set: the one place Settings,
    /// the LED detail and the verdict cache's key read it from.
    static func effectiveModel(role: String, config: ConfigManager) -> String {
        configuredModel(role: role, config: config) ?? config.getModel(for: .easy)
    }

    /// The thinking level to send for `role`, or nil: only the canary has one. A saved, known level
    /// (`ConfigManager.tier3ThinkingLevels`) always wins; with none saved, a model whose level was measured as a guard
    /// sends that (`CloudModels.Row.guardThinkingLevel`, Hydrogen's low, #1351), on Gemini, the only provider that reads one.
    static func thinkingLevel(role: String, config: ConfigManager) -> String? {
        guard isTier3(role) else { return nil }
        if ConfigManager.tier3ThinkingLevels.contains(config.tier3ThinkingLevel) { return config.tier3ThinkingLevel }
        guard config.primaryProvider == LLMProvider.gemini.rawValue else { return nil }
        return CloudModels.row(provider: .gemini, id: effectiveModel(role: role, config: config))?.guardThinkingLevel
    }

    /// The easy tier's model, for naming it when its provider doesn't serve it (#1610). Read at each call.
    var easyModel: @Sendable () -> String = { ConfigManager.shared.getModel(for: .easy) }
    /// The Vertex AI project Claude is called in, for naming it when Vertex refuses the easy tier's model (#1622).
    var vertexProject: @Sendable () -> String = { ConfigManager.shared.anthropicVertexProject }
    /// The configured model, read at each call so a change in Settings applies at once; nil or
    /// blank is the easy tier. The default is Vibecop's; `AuxiliaryModelManager` sets the role's.
    var model: @Sendable () -> String? = { ConfigManager.shared.vibecopCloudModel }
    /// The thinking level to send, read at each call; nil sends none.
    var thinkingLevel: @Sendable () -> String? = { nil }
    var send: Send = { request, model in try await LLMClient().generateContent(request: request, tier: .easy, model: model) }
    /// How long a request may go unanswered before a second one is sent beside it; nil sends one.
    /// Only tier 3's canary sets it (#871). The first usable answer wins and the other request is
    /// cancelled. The delay is a constant; whether tier 3 hedges at all is a setting (`hedgeEnabled`).
    var hedgeAfter: TimeInterval?
    /// Read at each call, so a change in Settings applies at once. False sends one request whatever
    /// `hedgeAfter` says.
    var hedgeEnabled: @Sendable () -> Bool = { true }
    /// Counts the calls that sent a second request and says when too many do (#871). Nil counts nothing.
    var hedgeMonitor: HedgeRateMonitor?
    /// The hedge's request. Nil reuses `send`; the product's is on its own connection, since a stuck
    /// one on a shared pool would carry both requests and the hedge would win nothing.
    var sendFresh: Send?
    /// Waits out `hedgeAfter`. The hedge is an optimisation, not a kill (Invariant 4's dispatch-queue
    /// rule is for kills), so a held pool only makes it fire late; a test injects its own wait. On the
    /// suspending clock, so a Mac asleep mid-request does not fire a second paid call at the wake (#608).
    var hedgeSleep: @Sendable (TimeInterval) async throws -> Void = { seconds in try await Task.sleep(for: .seconds(seconds), clock: .suspending) }

    /// The canary's hedge delay: the p95 to p99 of 930 calls on gemini-3.8-flash (6.0 s median, 29.9 s
    /// p99), so about 2.5% of calls are hedged and the 30 s to 110 s ones end near 20 s plus one call.
    static let canaryHedgeSeconds: TimeInterval = 20

    /// The engine for `role`: the Settings' model and level read at each call, and tier 3's canary alone hedged (#871).
    static func make(role: String, config: ConfigManager = .shared) -> CloudAuxiliaryEngine {
        var cloud = CloudAuxiliaryEngine()
        cloud.role = role
        cloud.model = { configuredModel(role: role, config: config) }
        cloud.easyModel = { config.getModel(for: .easy) }
        cloud.vertexProject = { config.anthropicVertexProject }
        cloud.thinkingLevel = { thinkingLevel(role: role, config: config) }
        if isTier3(role) {
            cloud.hedgeAfter = canaryHedgeSeconds
            cloud.hedgeEnabled = { config.tier3Hedge }
            cloud.hedgeMonitor = HedgeRateMonitor.canary
            cloud.sendFresh = freshConnectionSend
        }
        return cloud
    }

    /// A request on a connection of its own: an ephemeral session pools nothing with `.shared`'s.
    static let freshConnectionSend: Send = { request, model in
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        return try await LLMClient(providerSession: session).generateContent(request: request, tier: .easy, model: model)
    }
    /// Which guard this engine serves ("vibecop", "canary"), for the unattributed-usage log.
    var role = "guard"
    var notice: @Sendable (String) async -> Void = { text in
        await MainActor.run { _ = GuardTierHealth.shared.announce?(text) }
    }

    func loadModel(config: AuxiliaryModelConfig) async throws {
        // Cloud models don't require explicit loading into memory.
    }
    
    func unloadModel() async {
        // No-op
    }
    
    func generate(prompt: String, jsonSchema: String?) async throws -> String {
        var finalPrompt = prompt
        if let schema = jsonSchema {
            finalPrompt += "\n\nYou MUST return your response as a valid JSON object matching the following schema. Return ONLY JSON, no markdown formatting or prose:\n\(schema)"
        }
        
        let requestContent = Content(
            role: "user", 
            parts: [Part(text: finalPrompt, functionCall: nil, functionResponse: nil, thought_signature: nil, thoughtSignature: nil)]
        )
        
        var request = GeminiRequest(contents: [requestContent], systemInstruction: nil, tools: nil)
        request.thinkingLevel = thinkingLevel()
        request.ignoresTierThinkingLevel = true
        
        let chosen = model()?.trimmingCharacters(in: .whitespacesAndNewlines)
        let response: GeminiResponse
        if let chosen, !chosen.isEmpty {
            do {
                response = try await sendAsking(request, chosen)
            } catch let error as APIError where Self.isModelUnavailable(error) {
                if Self.firstFallback(for: chosen) {
                    // The provider's own words too: a 404 can also be a wrong project or region,
                    // and the easy-tier retry then fails on its own, so the notice must not blame
                    // the model alone.
                    await notice("Vibecop's cloud model \(chosen) couldn't be used on \(error.provider ?? "the primary provider") (\(error.message)); using the easy tier's model instead. Change it in Settings → Vibecop.")
                }
                response = try await sendEasy(request)
            }
        } else {
            // The easy tier, as always: speed and cost.
            response = try await sendEasy(request)
        }
        
        // #689: the call's tokens go to whoever caused it, not nowhere.
        await GuardUsage.report(response.usageMetadata, role: role)

        guard let candidate = response.candidates?.first, 
              let content = candidate.content,
              let part = content.parts.first, 
              let text = part.text else {
            // #1560: a provider that declined says so, apart from one that couldn't be reached.
            if let refusal = response.refusalReason {
                throw APIError(message: "The cloud provider declined to answer (\(refusal)).", refusal: refusal)
            }
            throw APIError(message: "No text returned from cloud provider for Vibecop (\(response.emptyReason ?? "no text")).")
        }
        
        return text
    }

    /// The easy tier's model, as `sendAsking(_, nil)` asks it. Below it there's nothing to fall back to, so a
    /// provider that doesn't serve it is said as such (#1610), not as the provider's raw error.
    private func sendEasy(_ request: GeminiRequest) async throws -> GeminiResponse {
        do {
            return try await sendAsking(request, nil)
        } catch let error as APIError where Self.isModelUnavailable(error) || Self.isVertexForbidden(error) {
            let project = AnthropicTransport.isVertexLabel(error.provider)
                ? vertexProject().trimmingCharacters(in: .whitespacesAndNewlines) : ""
            throw ModelNotServed(provider: error.provider ?? "the primary provider", model: easyModel(), detail: error.message,
                                 forbidden: Self.isVertexForbidden(error), project: project.isEmpty ? nil : project)
        }
    }

    /// A 403 from Claude on Vertex AI (#1622): Google's docs say to check that the base model is enabled in Model Garden
    /// and that the caller has the Vertex AI User role. Either way the easy tier's model can't be used as set, so it's
    /// told as not served, with both fixes named. Only there: a 403 elsewhere stays the provider's error. So does a
    /// Vertex 403 whose reason is about the project, not the model (the API off, billing, an org policy or a service
    /// perimeter, dev-3's review): Google names the reason in the body, which `detail` keeps.
    static func isVertexForbidden(_ error: APIError) -> Bool {
        guard error.statusCode == 403, AnthropicTransport.isVertexLabel(error.provider) else { return false }
        let text = error.message + " " + (error.detail ?? "")
        return !vertexForbiddenNotModel.contains { text.contains($0) }
    }

    /// Google's 403 reasons that aren't about the model, so a Vertex 403 carrying one stays the provider's own error.
    static let vertexForbiddenNotModel = ["SERVICE_DISABLED", "BILLING_DISABLED", "ORG_POLICY", "VPC_SERVICE_CONTROLS",
                                          "SECURITY_POLICY_VIOLATED", "RESOURCES_NOT_IN_SAME_SERVICE_PERIMETER",
                                          "USER_PROJECT_DENIED", "CONSUMER_INVALID"]

    /// Sends `request`. A model that answers 400 to a request carrying a thinking level (Gemini 2.5 takes
    /// a budget, not a level) is remembered for the process and asked without it from then on, so the
    /// level costs the setting rather than failing tier 3 closed, and costs one failed round trip, not
    /// one per check (#800 review). The message text is not matched: a 400 to a request with a level counts
    /// only once the request succeeds without it.
    private func sendAsking(_ request: GeminiRequest, _ model: String?) async throws -> GeminiResponse {
        guard let level = request.thinkingLevel else { return try await sendHedged(request, model) }
        let key = "thinking:\(model ?? "easy")|\(level)"
        var plain = request
        plain.thinkingLevel = nil
        if Self.levelRefused(key) { return try await sendHedged(plain, model) }
        do {
            return try await sendHedged(request, model)
        } catch let error as APIError where error.statusCode == 400 && !Self.isModelUnavailable(error) {
            // The level is the cause only if the same request succeeds without it: a 400 for the text
            // (oversized, malformed) fails both, and one such result must not drop the chosen level.
            let response = try await sendHedged(plain, model)
            Self.markLevelRefused(key)
            await notice("The \(model ?? "easy tier") model answered 400 to a request with thinking level \(level) (\(error.message)) and accepted it without; asking without a level from now on. Only Gemini 3 models take a level; set Thinking to Not sent in Settings → Security to stop this.")
            return response
        }
    }

    /// One request, or two when `hedgeAfter` is set and the first has no answer by then. A request that
    /// fails before the delay fails the call as it always did (a 429 or a 400 is not doubled). Once
    /// the second is out, the first usable answer wins and the other request is cancelled; both
    /// failing throws the first request's error, which the 400 handling above matches on.
    private func sendHedged(_ request: GeminiRequest, _ model: String?) async throws -> GeminiResponse {
        guard let delay = hedgeAfter, hedgeEnabled() else { return try await send(request, model) }
        let monitor = hedgeMonitor
        let call = monitor?.began()
        let first = send
        let second = sendFresh ?? send
        let sleep = hedgeSleep
        let role = role
        enum Leg: Sendable {
            case answer(hedge: Bool, Result<GeminiResponse, Error>)
            case due, noTimer
        }
        return try await withThrowingTaskGroup(of: Leg.self) { group in
            func run(_ hedge: Bool, _ call: @escaping Send) {
                group.addTask {
                    do {
                        let response = try await call(request, model)
                        guard Self.hasText(response) else {
                            // Paid all the same (a thinking model can spend its budget on thoughts).
                            await GuardUsage.report(response.usageMetadata, role: role)
                            return .answer(hedge: hedge, .failure(APIError(message: "No text returned from cloud provider for Vibecop.")))
                        }
                        return .answer(hedge: hedge, .success(response))
                    } catch {
                        return .answer(hedge: hedge, .failure(error))
                    }
                }
            }
            run(false, first)
            group.addTask {
                do { try await sleep(delay); return .due } catch { return .noTimer }
            }
            var hedged = false
            var firstError: Error?
            var lastError: Error?
            var failures = 0
            while let leg = try await group.next() {
                switch leg {
                case .due:
                    hedged = true
                    HedgeSignal.onFired?()
                    if let call, let rate = monitor?.fired(call) { await notice(HedgeRateMonitor.warning(rate)) }
                    run(true, second)
                case .noTimer:
                    break
                case .answer(let hedge, .failure(let error)):
                    failures += 1
                    lastError = error
                    if !hedge { firstError = error }
                    if !hedged || failures == 2 {
                        group.cancelAll()
                        try Task.checkCancellation()
                        throw firstError ?? lastError ?? error
                    }
                case .answer(_, .success(let response)):
                    group.cancelAll()
                    // The other request may have finished too before the cancel reached it; it was paid for.
                    while let rest = try? await group.next() {
                        if case .answer(_, .success(let extra)) = rest { await GuardUsage.report(extra.usageMetadata, role: role) }
                    }
                    return response
                }
            }
            try Task.checkCancellation()
            throw lastError ?? APIError(message: "No text returned from cloud provider for Vibecop.")
        }
    }

    /// Whether `response` carries the text `generate` reads; one that does not is a failed answer.
    private static func hasText(_ response: GeminiResponse) -> Bool {
        response.candidates?.first?.content?.parts.first?.text != nil
    }

    private static let levelLock = NSLock()
    nonisolated(unsafe) private static var refusedLevels: Set<String> = []
    private static func levelRefused(_ key: String) -> Bool { levelLock.withLock { refusedLevels.contains(key) } }
    private static func markLevelRefused(_ key: String) { levelLock.withLock { _ = refusedLevels.insert(key) } }

    /// A provider's answer that the model does not exist: a 404 (Gemini, Anthropic, OpenAI's
    /// `model_not_found`), or a 400 in not-found words. Not any 400 that mentions a model: "this
    /// model's maximum context length", "max_tokens is not supported with this model" or "function
    /// calling is not enabled for models/…" are a real model refusing the request, and must surface
    /// rather than be retried on another model (#627 review).
    static func isModelUnavailable(_ error: APIError) -> Bool {
        guard let status = error.statusCode else { return false }
        if status == 404 { return true }
        guard status == 400 else { return false }
        let text = (error.message + " " + (error.detail ?? "")).lowercased()
        return ["model_not_found", "does not exist", "not found", "unknown model", "invalid model",
                "no such model", "is not a valid model"].contains { text.contains($0) }
    }

    private static let fallbackLock = NSLock()
    nonisolated(unsafe) private static var announced: Set<String> = []

    /// True the first time a model falls back in this process, so the notice is said once.
    static func firstFallback(for model: String) -> Bool {
        fallbackLock.withLock { announced.insert(model).inserted }
    }

    /// Whether `model` looks like one of `provider`'s, for Settings' warning; nil when it does or
    /// when that cannot be told (an OpenAI-compatible endpoint serves any names).
    static func providerMismatch(model: String, provider: String) -> String? {
        let m = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !m.isEmpty else { return nil }
        let looksGemini = m.hasPrefix("gemini") || m.hasPrefix("gemma")
        let looksClaude = m.hasPrefix("claude")
        switch provider {
        case LLMProvider.anthropic.rawValue where !looksClaude:
            return "This doesn't look like a Claude model, and the primary provider is Anthropic."
        case LLMProvider.gemini.rawValue where !looksGemini:
            return "This doesn't look like a Gemini model, and the primary provider is Gemini."
        case LLMProvider.openai.rawValue where looksGemini || looksClaude:
            return "This looks like another provider's model, and the primary provider is OpenAI."
        default:
            return nil
        }
    }
}
