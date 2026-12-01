import Foundation

/// #1534 S3: the judge's engine. A fixed default per provider (fork 1, ruled): Gemini's guard default at thinking medium,
/// Anthropic's Sonnet. It's routed on its own client, like the eval's canary, so no setting is read for its model and no
/// global route is changed. With no default for the provider, no credentials, or a model that doesn't qualify, there's
/// no judge, and every call takes today's ladder (fail closed).
extension FleetJudge {
    struct Live {
        let engine: any AuxiliaryInferenceEngine
        let provider: LLMProvider
        let model: String
        let thinkingLevel: String?
    }

    /// How long a judge may take before the call is held. Until S0 measures the default judge, the bound is generous: a
    /// loop tick isn't waiting on a person, and a slow verdict only holds the call.
    static let timeoutSeconds = 30.0

    static func defaultModel(for provider: LLMProvider) -> (model: String, thinkingLevel: String?)? {
        switch provider {
        case .gemini: ("gemini-4-hydrogen", "medium")
        case .anthropic: ("claude-sonnet-5-5", nil)
        case .openai: nil
        }
    }

    /// The live judge, or why there's none (said once in the conversation).
    static func live(config: ConfigManager = .shared,
                     credentials: (LLMProvider, ConfigManager) -> Bool = { EvalGuardTask.cloudCredentialsConfigured($0, config: $1) })
        -> Result<Live, OffReason> {
        guard let provider = LLMProvider(rawValue: config.primaryProvider) else { return .failure(.noProvider) }
        guard let (model, level) = defaultModel(for: provider) else { return .failure(.noQualifyingModel(provider)) }
        guard qualifies(provider, model: model, thinkingLevel: level) else { return .failure(.noQualifyingModel(provider)) }
        guard credentials(provider, config) else { return .failure(.noCredentials(provider)) }
        var engine = CloudAuxiliaryEngine()
        engine.role = "fleet-judge"
        engine.model = { model }
        engine.thinkingLevel = { level }
        let client = LLMClient(route: ProviderRoute(providerId: provider.rawValue.lowercased(), target: .builtIn(provider), model: model))
        engine.send = { request, chosen in try await client.generateContent(request: request, tier: .easy, model: chosen ?? model) }
        return .success(Live(engine: engine, provider: provider, model: model, thinkingLevel: level))
    }

    enum OffReason: Error, Equatable {
        case noProvider
        case noQualifyingModel(LLMProvider)
        case noCredentials(LLMProvider)

        var notice: String {
            switch self {
            case .noProvider:
                "Judge fleet loops' calls is on, but no primary provider is set, so there's no judge: this loop's calls wait for you as before."
            case .noQualifyingModel(let p):
                "Judge fleet loops' calls is on, but \(p.rawValue) has no model good enough to judge (Gemini's gemini-4-hydrogen or Anthropic's claude-sonnet-5-5), so this loop's calls wait for you as before."
            case .noCredentials(let p):
                "Judge fleet loops' calls is on, but \(p.rawValue)'s credentials aren't set, so there's no judge: this loop's calls wait for you as before."
            }
        }
    }

    /// The outside text a round's other calls may bring before this one is judged: their results land in parallel, so
    /// the judge is told the kinds a sibling could add (dev-1's batch point). Set by the dispatcher for the round.
    @TaskLocal static var batchKinds: Set<OutsideKind> = []
}
