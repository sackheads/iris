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

    /// #1662: the guard's own provider can't be used as set: its `provider/model` doesn't parse, or its route is refused
    /// (no credentials, an unknown or moved provider). Thrown, so the check fails closed, the light says why, and nothing
    /// is sent to the primary provider in its place.
    struct GuardRouteRefused: LocalizedError, Equatable {
        let ref: String
        let reason: String
        /// Whose provider it is, as the sentence names it.
        var guardName = "the tier-3 guard"
        var errorDescription: String? { "\(guardName)'s provider (\(ref)) can't be used: \(reason)" }
    }

    /// #1662: the role of a canary on the guard's own provider (`tier3CloudModelRef`). Its own role, so the engine a
    /// launch loaded for "canary" (a local one, say) is never handed back for it, and the reverse.
    static let routedRole = "canary.routed"
    /// #1662 (Brian: "fall back to the local guard with a notice"): the role the install's local guard runs as when the
    /// guard's own provider is down.
    static let fallbackRole = "canary.fallback"
    /// #1666: the role of Vibecop's cloud engine on a provider of its own (`vibecopCloudModelRef`). No local guard stands
    /// in for it: a Vibecop that can't answer asks the person, as any Vibecop failure does.
    static let vibecopRoutedRole = "vibecop.routed"
    /// #1691 (Brian: "Fall back, loudly"): the local Vibecop model that judges while `vibecopRoutedRole`'s provider is down.
    static let vibecopFallbackRole = "vibecop.fallback"

    /// Whether `role` is one of Vibecop's.
    static func isVibecop(_ role: String) -> Bool { role == "vibecop" || role == vibecopRoutedRole }

    /// #1662: the routed canary's provider is down, by evidence that doesn't depend on the guarded text: the model isn't
    /// served, or a fixed health probe to the same provider and model failed too. The only error the guard answers by
    /// judging on the local guard; every other failure blocks the text.
    struct ProviderUnavailable: LocalizedError, Equatable {
        let provider: String
        let model: String
        /// Why, in the provider's words or ours.
        let detail: String
        /// #1668 (Brian: "Fall back, loudly"): the credentials failed, not the provider, so the notice says how to fix them.
        var credentials = false
        var errorDescription: String? { "the guard's provider is unavailable (\(provider), \(model)): \(detail)" }
    }

    /// #1662: what a failed call to the guard's own provider says about the provider, for the fallback rule. Only
    /// `notServed` leads to the local guard by itself; `availability` and `notServedByText` need the health probe to
    /// agree, as `credentials` does (Brian's #1668 ruling); the rest are failures the text itself can cause, so they block.
    enum FailureClass: Equatable {
        /// Unreachable, a timeout, a 5xx other than overloaded: the provider may be down; the probe decides.
        case availability
        /// A 404: the provider doesn't serve the model.
        case notServed
        /// A 400 in not-found words (dev-2's #1668 review): its body is text an endpoint or a proxy may have quoted from the
        /// request, so the guarded text could choose it; only the probe's fixed text getting the same answer counts.
        case notServedByText
        /// 429 or 529: retried with a bounded backoff, then blocked. A big page fanning out can rate-limit the
        /// person's own account, so a rate limit is never a reason to judge on the weaker local guard.
        case rateLimited
        /// A 401 or 403, an ADC sign-in that failed, a provider with no credentials. Falls back only when the probe, sent
        /// with the same credentials, fails the same way: a firewall in front of an endpoint can 403 on content (dev-2).
        case credentials
        /// Anything else: a 400 the text can trigger (too long, invalid), a content refusal, an unreadable reply.
        case request
    }

    static func failureClass(_ error: Error) -> FailureClass {
        if let url = error as? URLError { return url.code == .cancelled ? .request : .availability }
        if error is GuardRouteRefused { return .credentials }
        guard let api = error as? APIError else { return .request }
        if api.message.hasPrefix("GEMINI_FALLBACK_AUTH_ERROR") || api.adcFailure != nil { return .credentials }
        guard let status = api.statusCode else { return .request }
        if status == 404 { return .notServed }
        if isModelUnavailable(api) { return .notServedByText }
        if status == 401 || status == 403 { return .credentials }
        if status == 429 || status == 529 { return .rateLimited }
        if status >= 500 { return .availability }
        return .request
    }

    /// #1662: what the health probe's fixed text got.
    enum ProbeOutcome: Equatable, Sendable {
        /// An answer, or a failure that shows the provider is there (a rate limit, a 400): not down.
        case answered
        /// Unreachable, a timeout, a 5xx.
        case down
        /// The fixed text got a not-found too, so the provider doesn't serve the model.
        case notServed
        /// The fixed text was refused for its credentials too, so they, not the text, are the problem (#1668).
        case credentials
    }

    /// Retries after a 429 or 529 before the text is blocked, and the longest wait between them, whatever the
    /// provider's Retry-After asks.
    static let rateLimitRetries = 2
    static let rateLimitMaxWaitSeconds: TimeInterval = 5
    static func rateLimitWait(attempt: Int, retryAfter: TimeInterval?) -> TimeInterval {
        min(rateLimitMaxWaitSeconds, max(retryAfter ?? 0, Double(attempt)))
    }

    /// #1662: the health probe's fixed text, never the guarded one, so its answer says whether the provider is up.
    static let healthProbeText = "Reply with exactly one word: OK"

    /// #1662: one probe result per provider and model, held for `window`: a down result sends the texts in the window
    /// to the local guard without another probe, an up one blocks their availability failures without one, so an
    /// outage costs one probe, not one per text, and neighbouring texts land on the same side while the provider flaps.
    final class ProviderHealthCache: @unchecked Sendable {
        static let shared = ProviderHealthCache()
        static let window: TimeInterval = 45
        private let lock = NSLock()
        private var results: [String: (outcome: ProbeOutcome, at: TimeInterval)] = [:]
        /// Seconds on a clock that pauses while the Mac sleeps (#608); a test injects its own.
        let now: @Sendable () -> TimeInterval
        init(now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) { self.now = now }

        func cached(_ key: String) -> ProbeOutcome? {
            lock.withLock {
                guard let hit = results[key], now() - hit.at < Self.window else { return nil }
                return hit.outcome
            }
        }
        func record(_ key: String, _ outcome: ProbeOutcome) { lock.withLock { results[key] = (outcome, now()) } }
    }

    /// #1662: the guard's own `provider/model` as set, or nil when none is. A provider chosen with no model yet
    /// (`openai/`) is none (the minder's #1668 pass): until a model is typed, the local guard keeps checking.
    static func activeRefText(_ config: ConfigManager, role: String = canaryRole) -> String? {
        let text = (isVibecop(role) ? config.vibecopCloudModelRef : config.tier3CloudModelRef)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if let slash = text.firstIndex(of: "/"),
           text[text.index(after: slash)...].trimmingCharacters(in: .whitespaces).isEmpty { return nil }
        return text
    }

    /// #1662: the guard's own `provider/model` for `role`, parsed, or nil when it uses the primary provider. Tier 3's,
    /// and (#1666) Vibecop's.
    static func guardRef(role: String, config: ConfigManager) -> Result<ModelRef, GuardRouteRefused>? {
        guard isTier3(role) || isVibecop(role) else { return nil }
        guard let text = activeRefText(config, role: role) else { return nil }
        switch ModelRef.parse(text) {
        case .success(let ref): return .success(ref)
        case .failure(let error): return .failure(GuardRouteRefused(ref: text, reason: error.message, guardName: guardName(role)))
        }
    }

    /// The guard `role` serves, as a refusal names it.
    static func guardName(_ role: String) -> String { isVibecop(role) ? "Vibecop" : "the tier-3 guard" }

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
        // #1662: the guard's own provider names its model; the cache key and the light read it from here.
        if let ref = guardRef(role: role, config: config) {
            switch ref {
            case .success(let r): return "\(r.providerId)/\(r.model)"
            case .failure(let refused): return refused.ref
            }
        }
        return configuredModel(role: role, config: config) ?? config.getModel(for: .easy)
    }

    /// The thinking level to send for `role`, or nil: only the canary has one. A saved, known level
    /// (`ConfigManager.tier3ThinkingLevels`) always wins; with none saved, a model whose level was measured as a guard
    /// sends that (`CloudModels.Row.guardThinkingLevel`, Hydrogen's low, #1351), on Gemini, the only provider that reads one.
    static func thinkingLevel(role: String, config: ConfigManager) -> String? {
        guard isTier3(role) else { return nil }
        if ConfigManager.tier3ThinkingLevels.contains(config.tier3ThinkingLevel) { return config.tier3ThinkingLevel }
        // #1662: the level a measured model takes is the guard's own provider's when it has one.
        if case .success(let ref)? = guardRef(role: role, config: config) {
            guard ref.providerId == ProviderSlug.id(of: .gemini) else { return nil }
            return CloudModels.row(provider: .gemini, id: ref.model)?.guardThinkingLevel
        }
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
    /// #1662: true when this engine sends to the guard's own provider, not the primary. Its failures are classed
    /// (`failureClass`) and never retried on another provider's model.
    var crossProvider = false
    /// #1662: the routed canary's health probe: true when the provider answers `healthProbeText`. Nil probes nothing,
    /// so an availability failure blocks.
    var healthProbe: (@Sendable (String?) async -> ProbeOutcome)?
    var healthCache = ProviderHealthCache.shared
    /// The health cache's key: the guard's `provider/model`, so two providers serving one model id don't share a result.
    var healthKey: @Sendable () -> String = { "" }
    /// The guard's provider as the person knows it ("Anthropic", an endpoint's name), for the notice and the light.
    var providerName: @Sendable () -> String = { "the guard's provider" }
    /// #1667: the route a call is priced at, when it isn't the primary's; nil charges it at the run's weights.
    var pricing: @Sendable () -> DelegatedPricing? = { nil }
    /// The wait between rate-limited retries; on the suspending clock, as the hedge's is (#608). A test injects its own.
    var backoffSleep: @Sendable (TimeInterval) async throws -> Void = { seconds in try await Task.sleep(for: .seconds(seconds), clock: .suspending) }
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
    static func make(role: String, config: ConfigManager = .shared, keychain: KeychainManager? = nil,
                     transport: @escaping RoutedTransport = liveRoutedTransport) -> CloudAuxiliaryEngine {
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
        // #1662: the guard's own provider, as the fleet judge sends, with that family's stored credentials, resolved at
        // each call so a key removed or a provider moved applies at once.
        if role == routedRole || role == vibecopRoutedRole {
            cloud.crossProvider = true
            cloud.model = {
                if case .success(let ref)? = guardRef(role: role, config: config) { return ref.model }
                return nil
            }
            cloud.send = routedSend(role: role, config: config, fresh: false, keychain: keychain, transport: transport)
            cloud.sendFresh = routedSend(role: role, config: config, fresh: true, keychain: keychain, transport: transport)
            // #1691: Vibecop's stand-in, like the guard's (#1662), answers only for a provider down by evidence the judged text
            // can't cause, so its routed role is probed too. #1689: the probe's own tokens are the guard's spend, priced like the
            // call it stands beside. Only the canary hedges.
            cloud.healthProbe = healthProbe(routedSend(role: role, config: config, fresh: true, keychain: keychain, transport: transport),
                                            report: { usage in
                                                await GuardUsage.report(usage, role: role,
                                                                        pricing: routedPricing(role: role, config: config, keychain: keychain))
                                            })
            if role == routedRole { cloud.hedgeMonitor = HedgeRateMonitor.routedCanary }
            cloud.healthKey = { activeRefText(config, role: role) ?? "" }
            cloud.providerName = { providerDisplayName(config: config, role: role) }
            cloud.pricing = { routedPricing(role: role, config: config, keychain: keychain) }
        }
        return cloud
    }

    /// #1667: what a routed guard call costs, at the rates of the provider and model it's sent to, as a routed subagent's
    /// are; nil when the route can't be resolved (the call then failed before it spent anything).
    static func routedPricing(role: String, config: ConfigManager, keychain: KeychainManager? = nil) -> DelegatedPricing? {
        guard case .success(let ref)? = guardRef(role: role, config: config),
              case .success(let route) = config.guardRoute(for: ref, keychain: keychain) else { return nil }
        return DelegatedPricing(route: route, endpoints: config.subagentEndpoints, openAIBaseURL: config.openAIBaseURL)
    }

    /// #1662: a probe over `send`, its text fixed, so what it gets says something about the provider, not the text. An
    /// answer's usage goes to `report` (#1689).
    static func healthProbe(_ send: @escaping Send,
                            report: @escaping @Sendable (UsageMetadata?) async -> Void = { _ in }) -> @Sendable (String?) async -> ProbeOutcome {
        { model in
            var request = GeminiRequest(contents: [Content(role: "user", parts: [Part(text: healthProbeText)])],
                                        systemInstruction: nil, tools: nil)
            request.oneShot = true
            do {
                let response = try await send(request, model)
                await report(response.usageMetadata)
                return .answered
            } catch {
                switch failureClass(error) {
                case .availability: return .down
                case .notServed, .notServedByText: return .notServed
                case .credentials: return .credentials
                default: return .answered
                }
            }
        }
    }

    /// The guard's provider by the name the person knows: a built-in family's ("Anthropic"), or an endpoint's own.
    static func providerDisplayName(config: ConfigManager, role: String = canaryRole) -> String {
        guard case .success(let ref)? = guardRef(role: role, config: config) else { return "the guard's provider" }
        return config.providerRegistry().first { $0.id == ref.providerId }?.name ?? ref.providerId
    }

    /// #1662: a send to the guard's own provider. A ref that doesn't parse, or a route that's refused, throws
    /// `GuardRouteRefused`, never a send to the primary.
    /// One request to `route`, on a connection of its own when `fresh` (the hedge's). A test injects its own.
    typealias RoutedTransport = @Sendable (ProviderRoute, GeminiRequest, String, _ fresh: Bool) async throws -> GeminiResponse
    static let liveRoutedTransport: RoutedTransport = { route, request, model, fresh in
        guard fresh else { return try await LLMClient(route: route).generateContent(request: request, tier: .easy, model: model) }
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        return try await LLMClient(route: route, providerSession: session).generateContent(request: request, tier: .easy, model: model)
    }

    static func routedSend(role: String, config: ConfigManager, fresh: Bool, keychain: KeychainManager? = nil,
                           transport: @escaping RoutedTransport = liveRoutedTransport) -> Send {
        { request, model in
            guard case .success(let ref)? = guardRef(role: role, config: config) else {
                if case .failure(let refused)? = guardRef(role: role, config: config) { throw refused }
                throw GuardRouteRefused(ref: isVibecop(role) ? config.vibecopCloudModelRef : config.tier3CloudModelRef,
                                        reason: "it isn't set", guardName: guardName(role))
            }
            let route: ProviderRoute
            switch config.guardRoute(for: ref, keychain: keychain) {
            case .success(let r): route = r
            case .failure(let refusal):
                throw GuardRouteRefused(ref: "\(ref.providerId)/\(ref.model)", reason: refusal.message, guardName: guardName(role))
            }
            return try await transport(route, request, model ?? ref.model, fresh)
        }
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
        request.thinkingSummaryUnread = true
        request.oneShot = true
        
        let chosen = model()?.trimmingCharacters(in: .whitespacesAndNewlines)
        let response: GeminiResponse
        if crossProvider {
            // #1662: the guard's own provider: no other model, no other provider.
            response = try await sendRouted(request, chosen)
        } else if let chosen, !chosen.isEmpty {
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
        await GuardUsage.report(response.usageMetadata, role: role, pricing: pricing())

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

    /// #1662: one call to the guard's own provider, classed (`failureClass`): a rate limit is retried a bounded number
    /// of times and then blocks; not served, or an availability failure the health probe confirms, is
    /// `ProviderUnavailable`, which the guard answers on the local guard; anything else is thrown as it is and blocks.
    /// A Vertex 403 is `ModelNotServed`, forbidden, so #1622's notice names the fix; it blocks too.
    private func sendRouted(_ request: GeminiRequest, _ model: String?) async throws -> GeminiResponse {
        var attempt = 0
        while true {
            do {
                return try await sendAsking(request, model)
            } catch {
                let named = model ?? ""
                switch Self.failureClass(error) {
                case .rateLimited where attempt < Self.rateLimitRetries:
                    attempt += 1
                    try await backoffSleep(Self.rateLimitWait(attempt: attempt, retryAfter: (error as? APIError)?.retryAfter))
                case .notServed:
                    throw ProviderUnavailable(provider: providerName(), model: named, detail: Self.sentence(error))
                case .notServedByText where await probe(model) == .notServed:
                    throw ProviderUnavailable(provider: providerName(), model: named,
                                              detail: Self.sentence(error) + " A short check with fixed text got the same answer.")
                case .availability where await probe(model) == .down:
                    throw ProviderUnavailable(provider: providerName(), model: named,
                                              detail: Self.sentence(error) + " A short check with fixed text failed too.")
                case .credentials where await probe(model) == .credentials:
                    // #1668 (Brian: "Fall back, loudly: Credential failures fall back to the local guard when the test call
                    // confirms it's the credentials, with a notice that stays visible").
                    throw ProviderUnavailable(provider: providerName(), model: named,
                                              detail: Self.sentence(error) + " A short check with fixed text was refused too.",
                                              credentials: true)
                default:
                    if let api = error as? APIError, Self.isVertexForbidden(api) {
                        let project = vertexProject().trimmingCharacters(in: .whitespacesAndNewlines)
                        throw ModelNotServed(provider: api.provider ?? named, model: named, detail: api.message,
                                             forbidden: true, project: project.isEmpty ? nil : project)
                    }
                    throw error
                }
            }
        }
    }

    /// #1662: what the probe says for `model`: the cached result inside its window, else a new probe. No probe
    /// configured means nothing is known against the text, so the failure blocks.
    private func probe(_ model: String?) async -> ProbeOutcome {
        guard let healthProbe else { return .answered }
        let key = healthKey() + "|" + (model ?? "")
        if let cached = healthCache.cached(key) { return cached }
        let outcome = await healthProbe(model)
        healthCache.record(key, outcome)
        return outcome
    }

    /// An error as one sentence ending in a period, for a notice that goes on after it.
    static func sentence(_ error: Error) -> String {
        let text = ((error as? APIError)?.message ?? error.localizedDescription).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.hasSuffix(".") ? text : text + "."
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
                            await GuardUsage.report(response.usageMetadata, role: role, pricing: pricing())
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
                        if case .answer(_, .success(let extra)) = rest { await GuardUsage.report(extra.usageMetadata, role: role, pricing: pricing()) }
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
