import Testing
import Foundation
@testable import IrisKit

/// #1429 slice 3: a profile's routed turn is priced at its route, exactly as a routed subagent is (`PriceBook.routedRate`):
/// a typed rate, else its family's (an endpoint's own `priceFamily`, else its host), else the overcharging estimate with
/// "set a rate"; loopback with no family free. Never the tier model's, and an unrouted turn is unchanged.
@MainActor
@Suite("A profile's routed turn is priced at its own route (#1429 slice 3)", .timeLimit(.minutes(1)))
struct ProfileRoutedCostTests {
    private let usage = UsageMetadata(promptTokenCount: 10_000, candidatesTokenCount: 1_000, totalTokenCount: 11_000)

    private func app() throws -> (AppState, UUID) {
        let app = AppState(store: try ConversationStore.inMemory(), tier2Provisioning: .provisioned, tier3Provisioning: .provisioned,
                           createIfEmpty: false, emitLaunchNotices: false)
        app.priceBook = .snapshotOnly
        return (app, app.createNewConversation(isBackground: false, select: true))
    }

    private func pricing(_ url: String, family: String? = nil, model: String = "deepseek-chat") -> DelegatedPricing {
        let endpoint = ProviderEndpoint(id: "deepseek", name: "DeepSeek", baseURL: url, models: [model], priceFamily: family)
        return DelegatedPricing(route: ProviderRoute(providerId: "deepseek", target: .endpoint(baseURL: url, apiKey: ""), model: model),
                                endpoints: [endpoint])
    }

    private func bucket(_ app: AppState, _ id: UUID) -> ModelUsageBucket? {
        app.conversations.first { $0.id == id }?.tokenUsage.byModel.first
    }

    @Test("a routed round lands in the route's own bucket, at the route's family rate, never OpenAI's")
    func routeBucketAndRate() throws {
        let (app, id) = try app()
        app.updateTokenUsage(for: id, usage: usage, model: (provider: "OpenAI", model: "gpt-5"), route: pricing("https://api.deepseek.com/v1"))
        let b = try #require(bucket(app, id))
        #expect(b.provider == "deepseek" && b.model == "deepseek-chat", "the route's id, not the family label")
        #expect(b.rates == PriceTable.snapshot.rate(family: "deepseek", model: "deepseek-chat"), "DeepSeek's row")
    }

    /// Composed with #1470's spend cap, which weighs buckets by provider through `CostWeights`: a built-in route's bucket
    /// is named as its family, so it weighs as that provider, not as an unknown one.
    @Test("a built-in route's bucket is named by its family, so it weighs as that provider")
    func builtInRouteWeighs() throws {
        let (app, id) = try app()
        let route = DelegatedPricing(route: ProviderRoute(providerId: "anthropic", target: .builtIn(.anthropic), model: "claude-sonnet-5-5"),
                                     endpoints: [])
        app.updateTokenUsage(for: id, usage: usage, model: nil, route: route)
        let b = try #require(bucket(app, id))
        #expect(b.provider == LLMProvider.anthropic.rawValue && b.model == "claude-sonnet-5-5")
        #expect(CostWeights.rates(for: b.provider) == CostWeights.rates(for: LLMProvider.anthropic.rawValue))
        #expect(CostWeights.rates(for: b.provider) != CostWeights.unknown)
    }

    /// dev-2's ask: the composition end to end, through #1470's own measure of a turn's spend.
    @Test("a built-in routed round's loop spend weighs at its family's rates, as #1470's cap measures it")
    func builtInRouteLoopSpend() throws {
        let (app, id) = try app()
        let before = app.conversations.first { $0.id == id }!.tokenUsage
        // Cache writes: the model fixes the read ratio, but the provider decides what a write weighs (Anthropic 1.25×).
        let cached = UsageMetadata(promptTokenCount: 10_000, candidatesTokenCount: 1_000, totalTokenCount: 11_000, cacheReadTokens: 6_000,
                                   cacheWriteTokens: 2_000)
        let route = DelegatedPricing(route: ProviderRoute(providerId: "anthropic", target: .builtIn(.anthropic), model: "claude-sonnet-5-5"),
                                     endpoints: [])
        app.updateTokenUsage(for: id, usage: cached, model: nil, route: route)
        let after = app.conversations.first { $0.id == id }!.tokenUsage
        let spent = LoopTickRecord.weightedSpent(from: before, to: after)
        let components = UsageComponents(prompt: 10_000, output: 1_000, cacheRead: 6_000, cacheWrite: 2_000)
        #expect(spent == CostWeights.weighted(components, provider: LLMProvider.anthropic.rawValue, model: "claude-sonnet-5-5"))
        #expect(spent != CostWeights.weighted(components, provider: "anthropic", model: "claude-sonnet-5-5"), "never the unknown provider's")
    }

    @Test("a route with no known rate is charged the overcharging estimate, marked, with how to set a rate")
    func unknownRateOvercharges() throws {
        let (app, id) = try app()
        let route = pricing("https://proxy.example/v1", model: "mystery-1")
        app.updateTokenUsage(for: id, usage: usage, model: nil, route: route)
        let b = try #require(bucket(app, id))
        let primarySide = ModelPricing.resolve(family: nil, model: "mystery-1", side: .primary, fetched: nil)
        #expect(b.rateEstimated && b.rates.input > primarySide.rates.input, "the delegated (high) side, never the low one")
        #expect(b.rateNote?.contains("set a rate for DeepSeek in Settings") == true)
    }

    @Test("a local server with no family is free; one with a family set is priced at it")
    func loopback() throws {
        let (app, id) = try app()
        app.updateTokenUsage(for: id, usage: usage, model: nil, route: pricing("http://localhost:11434/v1", model: "gemma4:12b"))
        #expect(bucket(app, id)?.rateSource == .loopback)
        let (other, otherId) = try self.app()
        other.updateTokenUsage(for: otherId, usage: usage, model: nil, route: pricing("http://127.0.0.1:4000/v1", family: "deepseek"))
        #expect(bucket(other, otherId)?.rateSource != .loopback)
    }

    @Test("an unrouted round is recorded exactly as before: its provider label, on the primary side")
    func unroutedUnchanged() throws {
        let (app, id) = try app()
        app.updateTokenUsage(for: id, usage: usage, model: (provider: LLMProvider.gemini.rawValue, model: "gemini-4-hydrogen"))
        let b = try #require(bucket(app, id))
        let expected = PriceBook.snapshotOnly.resolve(family: "gemini", model: "gemini-4-hydrogen", side: .primary)
        #expect(b.provider == LLMProvider.gemini.rawValue && b.rates == expected.rates)
    }
}
