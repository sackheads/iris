import Foundation

/// Seam for injecting a scripted client in tests. The production `LLMClient` conforms;
/// tests supply a mock to drive `IrisEngine` deterministically without network calls.
protocol LLMClientProtocol: Sendable {
    func generateContent(request: GeminiRequest, tier: ModelTier) async throws -> GeminiResponse
    /// Streams the same call. Default (LLMStream.swift): one `generateContent` replayed as events.
    func streamContent(request: GeminiRequest, tier: ModelTier) -> AsyncThrowingStream<LLMStreamEvent, Error>
    /// True only when `streamContent` reads the provider's stream natively. Default false.
    var supportsStreaming: Bool { get }
    /// #1452: the provider a call goes to, as history records it (`Content.producedBy`). nil for a client that isn't a
    /// real provider (a test's fake), whose replies stay untagged.
    var producerId: String? { get }
}

extension LLMClient: LLMClientProtocol {}

struct LLMClient {
    /// Where every call goes when set: a subagent provider (#239). Nil is today's behaviour, the
    /// primary provider and its tier models, read on each call.
    let route: ProviderRoute?
    /// A routed endpoint's session: one that follows no redirect. Injectable for a test's stub.
    let endpointSession: URLSession
    /// The session a built-in provider's non-streaming call goes through. `.shared` pools one
    /// connection per host, so a hedged canary request (#871) passes an ephemeral one to get its own.
    let providerSession: URLSession

    init(route: ProviderRoute? = nil, endpointSession: URLSession = NoRedirectSessionDelegate.session,
         providerSession: URLSession = .shared) {
        self.route = route
        self.endpointSession = endpointSession
        self.providerSession = providerSession
    }

    /// The family a call goes to, or nil for a custom endpoint. Only an unrouted client reads
    /// the primary.
    static func family(route: ProviderRoute?, primary: @autoclosure () -> String) -> String? {
        switch route?.target {
        case .builtIn(let family)?: family.rawValue
        case .endpoint?: nil
        case nil: primary()
        }
    }

    private func family(_ config: ConfigManager) -> String? {
        Self.family(route: route, primary: config.primaryProvider)
    }

    /// #1452: a route's provider id, else the primary family's (`ProviderSlug.id(of:)`, the ids a route uses).
    static func producerId(route: ProviderRoute?, primary: @autoclosure () -> String) -> String? {
        if let route { return route.providerId }
        return LLMProvider(rawValue: primary()).map(ProviderSlug.id(of:))
    }

    var producerId: String? { Self.producerId(route: route, primary: ConfigManager.shared.primaryProvider) }

    /// A routed endpoint's call: its own base URL and key, the no-redirect session, and the key
    /// scrubbed from any error body.
    private func endpointCall(_ request: GeminiRequest, model: String) -> (stream: () -> AsyncThrowingStream<LLMStreamEvent, Error>,
                                                                        generate: () async throws -> GeminiResponse)? {
        guard let route, case .endpoint(let baseURL, let apiKey) = route.target else { return nil }
        let label = route.providerId
        let keyOptional = EndpointURL.isLoopbackURL(baseURL)
        return ({ OpenAIClient.streamContent(request: request, model: model, apiKey: apiKey, baseURL: baseURL, label: label,
                                             session: endpointSession, keyOptional: keyOptional) },
                { try await OpenAIClient.generateContent(request: request, model: model, apiKey: apiKey, baseURL: baseURL, label: label,
                                                         session: endpointSession, keyOptional: keyOptional) })
    }
    /// `streaming` swaps the generate method for the SSE one; a custom base URL is rewritten
    /// only when it names the plain method, and is otherwise taken exactly as configured.
    static func resolveGeminiRequestURL(
        modelName: String,
        isADC: Bool,
        customBaseURL: String,
        quotaProject: String?,
        streaming: Bool = false
    ) throws -> URL {
        let method = streaming ? "streamGenerateContent?alt=sse" : "generateContent"
        let baseURLString: String
        if !customBaseURL.isEmpty {
            if streaming, customBaseURL.hasSuffix(":generateContent") {
                baseURLString = customBaseURL.dropLast("generateContent".count) + method
            } else {
                baseURLString = customBaseURL
            }
        } else if isADC {
            guard let project = quotaProject?.trimmingCharacters(in: .whitespacesAndNewlines), !project.isEmpty else {
                throw APIError(message: "GCP Project ID not found. Required for Application Default Credentials (ADC) Vertex AI endpoint. Set via 'gcloud config set project <PROJECT_ID>' or export GOOGLE_CLOUD_QUOTA_PROJECT.")
            }
            baseURLString = "https://aiplatform.googleapis.com/v1/projects/\(project)/locations/global/publishers/google/models/\(modelName):\(method)"
        } else {
            baseURLString = "https://generativelanguage.googleapis.com/v1beta/models/\(modelName):\(method)"
        }
        
        guard let url = URL(string: baseURLString) else {
            throw APIError(message: "Invalid Gemini base URL configuration: \(baseURLString)")
        }
        return url
    }

    func endpoint(for tier: ModelTier) async -> String {
        let config = ConfigManager.shared
        let modelName = config.getModel(for: tier)
        let isADC = config.geminiAuthMode == GeminiAuthMode.adc.rawValue
        let quotaProject = isADC ? await ADCCredentialManager.shared.getQuotaProject() : nil
        if let url = try? LLMClient.resolveGeminiRequestURL(
            modelName: modelName,
            isADC: isADC,
            customBaseURL: config.geminiBaseURL,
            quotaProject: quotaProject
        ) {
            return url.absoluteString
        }
        return "https://generativelanguage.googleapis.com/v1beta/models/\(modelName):generateContent"
    }
    
    /// The full Gemini request for one call, authenticated as configured. `streaming` only
    /// changes the endpoint method; the body is the same encoded `GeminiRequest` either way.
    func makeGeminiURLRequest(request: GeminiRequest, modelName: String, streaming: Bool) async throws -> URLRequest {
        let config = ConfigManager.shared
        let isADC = config.geminiAuthMode == GeminiAuthMode.adc.rawValue
        let apiKey = config.geminiAPIKey

        if !isADC && apiKey.isEmpty {
            throw APIError(message: "GEMINI_FALLBACK_AUTH_ERROR_1013")
        }

        let cleanRequest = request
        // We no longer strip thought_signature because Gemini requires it to be echoed back

        let quotaProject = isADC ? await ADCCredentialManager.shared.getQuotaProject() : nil
        let requestURL = try LLMClient.resolveGeminiRequestURL(
            modelName: modelName,
            isADC: isADC,
            customBaseURL: config.geminiBaseURL,
            quotaProject: quotaProject,
            streaming: streaming
        )

        guard var urlComponents = URLComponents(url: requestURL, resolvingAgainstBaseURL: false) else {
            throw APIError(message: "Invalid Gemini request URL: \(requestURL.absoluteString)")
        }

        if !isADC {
            var items = urlComponents.queryItems ?? []
            items.append(URLQueryItem(name: "key", value: apiKey))
            urlComponents.queryItems = items
        }

        guard let finalURL = urlComponents.url else {
            throw APIError(message: "Failed to construct Gemini request URL.")
        }
        var urlRequest = URLRequest(url: finalURL)
        urlRequest.httpMethod = "POST"
        urlRequest.addValue("application/json", forHTTPHeaderField: "Content-Type")

        if isADC {
            let accessToken = try await ADCCredentialManager.shared.getAccessToken()
            urlRequest.addValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
            if let project = quotaProject {
                urlRequest.addValue(project, forHTTPHeaderField: "x-goog-user-project")
            }
        }

        urlRequest.httpBody = try LLMClient.geminiWireBody(cleanRequest, isADC: isADC, customBaseURL: config.geminiBaseURL)

        LLMRequestPolicy.apply(to: &urlRequest)
        return urlRequest
    }

    /// The Gemini wire body is nothing but the request's own JSON encoding (no re-serialisation
    /// step like Anthropic/OpenAI's schema round-trip), so this is the whole of what
    /// `makeGeminiURLRequest` sends. Kept as a pure, synchronous, `static` function — unlike the
    /// rest of that method, it depends on neither `ConfigManager.shared` nor the async ADC
    /// handshake, so it's testable for byte-stability without touching process-global config
    /// (AGENTS.md invariant 7). `RequestDump` uses it too, so the dumped and the sent body stay
    /// in sync.
    /// #1705: whether a Gemini route takes the per-request cache-write opt-out. Only the Gemini API on its own host does:
    /// Google documents top-level `cacheControl` for `generateContent` there (aistudio.google.com/docs/caching
    /// ?generate-content=true, read 2026-12-22), and Vertex AI, Iris's ADC route, documents no such field, only a
    /// project-wide `cacheConfig`. A custom base URL may be anything, so it gets nothing it might reject.
    static func cacheWritesOffRoute(isADC: Bool, customBaseURL: String) -> Bool {
        !isADC && customBaseURL.isEmpty
    }

    /// The body `makeGeminiURLRequest` sends on a route: a one-shot call (#1705) asks for no cache writes where the route
    /// takes it. Pure, so a test reaches it without the process-global settings.
    static func geminiWireBody(_ request: GeminiRequest, isADC: Bool, customBaseURL: String) throws -> Data {
        try encodeGeminiBody(request, cacheWritesOff: request.oneShot && cacheWritesOffRoute(isADC: isADC, customBaseURL: customBaseURL))
    }

    /// #1705: Google's opt-out of implicit cache writes for one `generateContent` request, top level. From 2027-01-12
    /// it bills that request's input at 1.0x instead of a write's 1.25x; reads of what's already cached still apply.
    static let cacheWritesOffField: [String: String] = ["mode": "OFF"]

    static func encodeGeminiBody(_ request: GeminiRequest, cacheWritesOff: Bool = false) throws -> Data {
        // #314: Anthropic's own blocks are not Gemini's; an unknown field is a 400.
        var wire = request
        for i in wire.contents.indices { wire.contents[i].anthropicBlocks = nil; wire.contents[i].producedBy = nil }
        wire.systemInstruction?.anthropicBlocks = nil
        wire.systemInstruction?.producedBy = nil
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .useDefaultKeys
        encoder.outputFormatting = [.sortedKeys]
        var body = try encoder.encode(wire)
        if cacheWritesOff, var json = try JSONSerialization.jsonObject(with: body) as? [String: Any] {
            json["cacheControl"] = cacheWritesOffField
            body = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
        }
        guard wire.thinkingLevel != nil || wire.includeThoughts else { return body }
        return try withThinkingConfig(body, level: wire.thinkingLevel, includeThoughts: wire.includeThoughts)
    }

    /// The level a Gemini call sends (#1019): the request's own (tier 3's, #800) if it has one, else
    /// the tier's setting, but never to a guard's cloud call or a call that names its own model.
    static func resolvedThinkingLevel(request: GeminiRequest, tier: ModelTier, config: ConfigManager, modelOverride: Bool) -> String? {
        if let own = request.thinkingLevel { return own }
        if request.ignoresTierThinkingLevel || modelOverride { return nil }
        return config.geminiThinkingLevel(for: tier)
    }

    /// `body` with Gemini's `generationConfig.thinkingConfig.thinkingLevel` set (#800).
    static func withThinkingLevel(_ body: Data, level: String) throws -> Data {
        try withThinkingConfig(body, level: level, includeThoughts: false)
    }

    /// `body` with `generationConfig.thinkingConfig` carrying the level (#800) and, for a streamed
    /// chat call, `includeThoughts` (#1019). Neither given leaves the body as it was.
    static func withThinkingConfig(_ body: Data, level: String?, includeThoughts: Bool) throws -> Data {
        guard level != nil || includeThoughts,
              var json = try JSONSerialization.jsonObject(with: body) as? [String: Any] else { return body }
        var generation = json["generationConfig"] as? [String: Any] ?? [:]
        var config: [String: Any] = [:]
        if let level { config["thinkingLevel"] = level }
        if includeThoughts { config["includeThoughts"] = true }
        generation["thinkingConfig"] = config
        json["generationConfig"] = generation
        return try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
    }

    /// The effort an OpenAI call sends (#1020): the tier's setting, but never to a guard's cloud call
    /// or a call that names its own model, as for Anthropic (#620).
    static func resolvedReasoningEffort(request: GeminiRequest, tier: ModelTier, config: ConfigManager, modelOverride: Bool) -> String? {
        if request.ignoresTierThinkingLevel || modelOverride { return nil }
        return config.openaiReasoningEffort(for: tier)
    }

    /// #1043: a streamed OpenAI call goes to the Responses API only for a `.main` turn on api.openai.com,
    /// and only when its tier asks for an effort this route and model have not refused: a call that asks
    /// for no reasoning (gpt-4o and the like) stays on Chat Completions and never pays a failed first call.
    /// An evaluator (whose verdict is a tool call), a subagent and every other principal stay there too.
    static func usesResponses(baseURL: String, effort: String?, effortKey: String, principal: Principal?) -> Bool {
        guard principal == .main, let effort, !effort.isEmpty, OpenAIResponsesClient.applies(baseURL: baseURL) else { return false }
        return !OpenAIEffortFallback.isRefused(effortKey)
    }

    /// The built-in OpenAI provider's streamed call, with `request.reasoningEffort` already resolved:
    /// Chat Completions with the effort ladder, or the Responses API in front of it (#1043).
    static func openAIStream(request sent: GeminiRequest, model: String, apiKey: String, baseURL: String,
                             session: URLSession = .shared) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        let key = sent.reasoningEffort.map { OpenAIEffortFallback.key(baseURL: baseURL, model: model, effort: $0) } ?? ""
        let chat: @Sendable () -> AsyncThrowingStream<LLMStreamEvent, Error> = {
            OpenAIEffortFallback.stream(key: key, effort: sent.reasoningEffort) { effort in
                var attempt = sent
                attempt.reasoningEffort = effort
                return OpenAIClient.streamContent(request: attempt, model: model, apiKey: apiKey, baseURL: baseURL, session: session)
            }
        }
        guard usesResponses(baseURL: baseURL, effort: sent.reasoningEffort, effortKey: key, principal: sent.principal) else { return chat() }
        return OpenAIResponsesFallback.stream(key: OpenAIResponsesFallback.key(baseURL: baseURL, model: model),
                                              responses: { OpenAIResponsesClient.streamContent(request: sent, model: model, apiKey: apiKey,
                                                                                               baseURL: baseURL, session: session) },
                                              chat: chat)
    }

    var supportsStreaming: Bool { true }

    /// The Anthropic provider's transport for this call (#181): the API key, or Vertex AI with an
    /// ADC token from the same manager the Gemini ADC path uses.
    static func anthropicTransport(config: ConfigManager) async throws -> AnthropicTransport {
        try await anthropicTransport(config: config) { try await ADCCredentialManager.shared.getAccessToken() }
    }

    /// The injectable form, so a test can resolve Vertex mode without a real ADC login.
    static func anthropicTransport(config: ConfigManager, accessToken: () async throws -> String) async throws -> AnthropicTransport {
        try await AnthropicTransport.resolve(config: config, accessToken: accessToken)
    }

    func streamContent(request: GeminiRequest, tier: ModelTier) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        let request = HistoryProvenance.filtered(request, for: producerId)
        let config = ConfigManager.shared
        let provider = family(config)
        let modelName = route?.model ?? config.getModel(for: tier)
        let metricOp: MetricOperationType
        switch tier {
        case .easy: metricOp = .easy
        case .medium: metricOp = .medium
        case .hard: metricOp = .hard
        }
        let inner: AsyncThrowingStream<LLMStreamEvent, Error>
        if let endpoint = endpointCall(request, model: modelName) {
            inner = endpoint.stream()
        } else if provider == LLMProvider.anthropic.rawValue {
            var request = request
            request.reasoningEffort = config.reasoningEffort(for: tier, model: modelName)
            inner = AnthropicClient.streamContent(request: request, model: modelName) {
                try await Self.anthropicTransport(config: config)
            }
        } else if provider == LLMProvider.openai.rawValue {
            // #1020: the tier's reasoning effort, dropped on a model or route that 400s it.
            var asked = request
            asked.reasoningEffort = Self.resolvedReasoningEffort(request: request, tier: tier, config: config, modelOverride: false)
            inner = Self.openAIStream(request: asked, model: modelName, apiKey: config.openAIAPIKey, baseURL: config.openAIBaseURL)
        } else {
            // The missing-key check lives in `makeGeminiURLRequest`, so it throws inside the
            // metrics wrapper below and is recorded like any other failed call.
            // #1019: the tier's thinking level and thought summaries, dropped on a route that 400s them.
            var wanted = request
            wanted.thinkingLevel = Self.resolvedThinkingLevel(request: request, tier: tier, config: config, modelOverride: false)
            wanted.includeThoughts = true
            let key = GeminiThinkingFallback.endpointKey(authMode: config.geminiAuthMode, baseURL: config.geminiBaseURL, model: modelName)
            let asked = wanted
            inner = GeminiThinkingFallback.stream(key: key, level: asked.thinkingLevel, includeThoughts: true) { rung in
                var attempt = asked
                attempt.thinkingLevel = rung.level
                attempt.includeThoughts = rung.includeThoughts
                let sent = attempt
                return LLMStreaming.stream(provider: "Gemini", mapper: GeminiStreamMapper()) {
                    try await self.makeGeminiURLRequest(request: sent, modelName: modelName, streaming: true)
                }
            }
        }
        // Provider latency metrics, as the plain call records them.
        let start = UptimeClock.live.now()   // uptime: a sleep is not time spent (#640)
        return AsyncThrowingStream { continuation in
            let task = Task {
                var succeeded = true
                do {
                    for try await event in inner { continuation.yield(event) }
                } catch {
                    succeeded = false
                    continuation.finish(throwing: error)
                }
                await MetricsManager.shared.trackLatency(operation: metricOp, modelName: modelName,
                                                         durationMs: UptimeClock.live.seconds(since: start) * 1000.0, success: succeeded)
                if succeeded { continuation.finish() }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func generateContent(request: GeminiRequest, tier: ModelTier = .medium) async throws -> GeminiResponse {
        try await generateContent(request: request, tier: tier, model: nil)
    }

    /// `model` replaces the tier's configured model for this one call (#620: Vibecop's cloud
    /// model); nil is the tier's own. The tier still names the call in the metrics.
    func generateContent(request: GeminiRequest, tier: ModelTier, model: String?) async throws -> GeminiResponse {
        let request = HistoryProvenance.filtered(request, for: producerId)
        let config = ConfigManager.shared
        let provider = family(config)
        
        let metricOp: MetricOperationType
        switch tier {
        case .easy: metricOp = .easy
        case .medium: metricOp = .medium
        case .hard: metricOp = .hard
        }
        
        let modelName = route?.model ?? model ?? config.getModel(for: tier)
        
        let startTime = UptimeClock.live.now()   // uptime: a sleep is not time spent (#640)
        
        do {
            let response: GeminiResponse
            if let endpoint = endpointCall(request, model: modelName) {
                response = try await endpoint.generate()
            } else if provider == LLMProvider.anthropic.rawValue {
                // The tier's own model only: a `model` override (Vibecop's cloud model, #620) is a
                // guard call and does not take the user's reasoning effort.
                var request = request
                if model == nil { request.reasoningEffort = config.reasoningEffort(for: tier, model: modelName) }
                response = try await AnthropicClient.generateContent(request: request, model: modelName,
                                                                     transport: try await Self.anthropicTransport(config: config),
                                                                     session: providerSession)
            } else if provider == LLMProvider.openai.rawValue {
                var asked = request
                asked.reasoningEffort = Self.resolvedReasoningEffort(request: request, tier: tier, config: config, modelOverride: model != nil)
                let baseURL = config.openAIBaseURL, apiKey = config.openAIAPIKey
                let key = asked.reasoningEffort.map { OpenAIEffortFallback.key(baseURL: baseURL, model: modelName, effort: $0) } ?? ""
                response = try await OpenAIEffortFallback.run(key: key, effort: asked.reasoningEffort) { effort in
                    var attempt = asked
                    attempt.reasoningEffort = effort
                    return try await OpenAIClient.generateContent(request: attempt, model: modelName, apiKey: apiKey, baseURL: baseURL,
                                                                  session: providerSession)
                }
            } else {
                // Fallback to Gemini. The tier's own model only, as for Anthropic's effort: a `model`
                // override is a guard call and does not take the user's thinking level (#1019).
                var asked = request
                asked.thinkingLevel = Self.resolvedThinkingLevel(request: request, tier: tier, config: config, modelOverride: model != nil)
                let key = GeminiThinkingFallback.endpointKey(authMode: config.geminiAuthMode, baseURL: config.geminiBaseURL, model: modelName)
                // A guard's cloud call owns its level: `CloudAuxiliaryEngine.sendAsking` (#800) catches the
                // 400, remembers it and tells the person, so no ladder here may answer it first.
                // #1705: an endpoint that once refused the cache-write opt-out isn't sent it again this process.
                if asked.oneShot, GeminiCacheControlFallback.refused(key: key) { asked.oneShot = false }
                response = try await GeminiThinkingFallback.run(key: key, level: asked.thinkingLevel, includeThoughts: false,
                                                                laddered: !asked.ignoresTierThinkingLevel) { rung in
                    var attempt = asked
                    attempt.thinkingLevel = rung.level
                    return try await GeminiCacheControlFallback.run(key: key, oneShot: attempt.oneShot) { oneShot in
                        attempt.oneShot = oneShot
                        let urlRequest = try await makeGeminiURLRequest(request: attempt, modelName: modelName, streaming: false)
                        let (data, urlResponse) = try await providerSession.data(for: urlRequest)

                        guard let httpResponse = urlResponse as? HTTPURLResponse else {
                            throw URLError(.badServerResponse)
                        }

                        if httpResponse.statusCode != 200 {
                            // Full body goes to the console; the chat only ever sees the capped form.
                            print("API Error (\(httpResponse.statusCode)): \(String(data: data, encoding: .utf8) ?? "<non-utf8 body>")")
                            throw APIError.http(provider: "Gemini", statusCode: httpResponse.statusCode, body: data,
                                                headers: httpResponse.allHeaderFields)
                        }

                        let decoder = JSONDecoder()
                        decoder.keyDecodingStrategy = .useDefaultKeys
                        return try decoder.decode(GeminiResponse.self, from: data)
                    }
                }
            }
            
            let durationMs = UptimeClock.live.seconds(since: startTime) * 1000.0
            // primaryLLM profiling now happens at the engine's call seam (measure(.primaryLLM))
            // so it covers every client uniformly; here we only track provider latency metrics.
            await MetricsManager.shared.trackLatency(operation: metricOp, modelName: modelName, durationMs: durationMs, success: true)
            return response

        } catch {
            let durationMs = UptimeClock.live.seconds(since: startTime) * 1000.0
            await MetricsManager.shared.trackLatency(operation: metricOp, modelName: modelName, durationMs: durationMs, success: false)
            throw error
        }
    }
}
