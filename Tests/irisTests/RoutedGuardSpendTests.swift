import Testing
import Foundation
@testable import IrisKit

/// #1667: a tier-3 guard call routed to a provider of its own is priced at that provider's and model's rate, in the
/// conversation's cost and the run's budget alike, where it used to be counted at the run's weights.
@MainActor
@Suite("Routed guard spend is priced at its own provider's rate (#1667)", .timeLimit(.minutes(1)))
struct RoutedGuardSpendTests {
    private struct NoSink: TurnUsageSink { func record(_ tokens: TokenUsage) async {} }

    private let haiku = DelegatedPricing(providerId: "anthropic", model: "claude-haiku-5-5", family: "anthropic")
    private let fable = TurnBudget(maxTokens: 0, seconds: 600, provider: LLMProvider.anthropic.rawValue, model: "claude-fable-5-1")
    private let million = UsageMetadata(promptTokenCount: 1_000_000, candidatesTokenCount: 0, totalTokenCount: 1_000_000)

    private func run() throws -> (AppState, run: UUID, child: UUID) {
        let state = AppState(store: try ConversationStore.inMemory())
        state.priceBook = .snapshotOnly
        let run = state.createNewConversation(isBackground: true, select: false)
        state.registerRun(run, budget: fable, sink: NoSink())
        let child = state.createNewConversation(isSubagent: true, isBackground: true, select: false)
        state.linkBackgroundDescendant(child, of: run)
        return (state, run, child)
    }

    @Test("on the run's own conversation: charged once, at Haiku's rate, and kept in the conversation's own cost")
    func onTheRun() throws {
        let (state, run, _) = try run()
        // Under Haiku's 100K long-context threshold, so the base rate applies (#1607).
        state.chargeGuardUsage(for: run, usage: UsageMetadata(promptTokenCount: 50_000, candidatesTokenCount: 0, totalTokenCount: 50_000),
                               pricing: haiku)
        let usage = state.runUsage(for: run)
        #expect(usage.promptTokenCount == 0, "none of it is weighed again at the run's weights")
        let charge = try #require(usage.delegatedCharges.first)
        // $0.005 at Haiku's $0.10/MTok input is 500 of Fable's $10/MTok input tokens.
        #expect(charge.model == "claude-haiku-5-5" && !charge.estimated)
        #expect((500...501).contains(charge.weighted), "\(charge.weighted)")
        #expect(usage.weighted(provider: fable.provider, model: fable.model) == charge.weighted)
        let own = try #require(state.conversations.first { $0.id == run }?.tokenUsage)
        #expect(own.promptTokenCount == 50_000, "the toolbar still counts the tokens")
        #expect(own.byModel.contains { $0.model == "claude-haiku-5-5" }, "and prices them under Haiku")
    }

    @Test("on a subagent of the run: charged once, at Haiku's rate, never also at the run's weights")
    func onADescendant() throws {
        let (state, run, child) = try run()
        state.chargeGuardUsage(for: child, usage: million, pricing: haiku)
        let usage = state.runUsage(for: run)
        #expect(usage.promptTokenCount == 0)
        #expect(usage.delegatedCharges.count == 1 && usage.delegatedCharges[0].model == "claude-haiku-5-5")
    }

    @Test("a guard call on the primary is counted at the run's weights, as before")
    func onThePrimary() throws {
        let (state, run, child) = try run()
        state.chargeGuardUsage(for: run, usage: million, pricing: nil)
        state.chargeGuardUsage(for: child, usage: million, pricing: nil)
        let usage = state.runUsage(for: run)
        #expect(usage.promptTokenCount == 2_000_000 && usage.delegatedCharges.isEmpty)
    }

    @Test("outside a run, a routed guard call is priced in the conversation's cost and charges no run")
    func outsideARun() throws {
        let state = AppState(store: try ConversationStore.inMemory())
        state.priceBook = .snapshotOnly
        let id = state.createNewConversation(isBackground: false, select: false)
        state.chargeGuardUsage(for: id, usage: million, pricing: haiku)
        let own = try #require(state.conversations.first { $0.id == id }?.tokenUsage)
        #expect(own.promptTokenCount == 1_000_000 && own.byModel.map(\.model) == ["claude-haiku-5-5"])
        #expect(state.runUsage(for: id).delegatedCharges.isEmpty)
    }

    @Test("a routed model with no known rate is counted high and marked estimated, and a budget stop it causes says so")
    func estimatedRateStop() throws {
        let (state, run, _) = try run()
        let unknown = DelegatedPricing(providerId: "anthropic", model: "claude-unlisted-9", family: "anthropic")
        state.chargeGuardUsage(for: run, usage: UsageMetadata(promptTokenCount: 1_000, candidatesTokenCount: 0, totalTokenCount: 1_000),
                               pricing: unknown)
        let usage = state.runUsage(for: run)
        let charge = try #require(usage.delegatedCharges.first)
        #expect(charge.estimated)
        let note = try #require(usage.estimatedRateNote)
        #expect(note.contains("claude-unlisted-9") && note.contains("estimated"))
        let line = IrisEngine.budgetStopLine(origin: "Main agent", reason: TurnBudget.weightedTokensExceeded, estimate: note)
        #expect(line.contains(IrisEngine.budgetStopMarker) && line.contains(TurnBudget.weightedTokensExceeded) && line.hasSuffix(note))
        #expect(IrisEngine.budgetStoppedSubagentSummary(TurnBudget.weightedTokensExceeded, estimate: note).hasSuffix(note))
    }

    @Test("with every charge at a known rate, a budget stop adds nothing")
    func knownRateNoNote() throws {
        let (state, run, _) = try run()
        state.chargeGuardUsage(for: run, usage: million, pricing: haiku)
        #expect(state.runUsage(for: run).estimatedRateNote == nil)
        #expect(IrisEngine.budgetStopLine(origin: "Main agent", reason: TurnBudget.weightedTokensExceeded)
                == "[Main agent] \(TurnBudget.weightedTokensExceeded). \(IrisEngine.budgetStopMarker)")
    }

    @Test("every guard model Settings recommends has a real price row, so the default routed guard is never estimated")
    func recommendedModelsArePriced() {
        #expect(!GuardProviderChoice.measured.isEmpty)
        for (provider, measured) in GuardProviderChoice.measured {
            let rate = PriceBook.snapshotOnly.routedRate(DelegatedPricing(providerId: provider, model: measured.model, family: provider))
            #expect(!rate.estimated, "\(provider)/\(measured.model) has no price row")
        }
    }

    @Test("the cloud engine reports the route it's priced at with its usage; an engine on the primary reports none")
    func engineReportsPricing() async throws {
        let seen = LockedPricing()
        var engine = CloudAuxiliaryEngine()
        engine.role = "canary"
        engine.model = { nil }
        let usage = million
        engine.send = { _, _ in
            GeminiResponse(candidates: [Candidate(content: Content(role: "model", parts: [Part(text: "SAFE")]))], usageMetadata: usage)
        }
        let sink = GuardUsage.Sink(record: { _, pricing in seen.add(pricing) })
        _ = try await GuardUsage.$sink.withValue(sink) { try await engine.generate(prompt: "x", jsonSchema: nil) }
        let routed = haiku
        engine.pricing = { routed }
        _ = try await GuardUsage.$sink.withValue(sink) { try await engine.generate(prompt: "x", jsonSchema: nil) }
        #expect(seen.all == [nil, haiku])
    }

    private final class LockedPricing: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [DelegatedPricing?] = []
        var all: [DelegatedPricing?] { lock.withLock { seen } }
        func add(_ pricing: DelegatedPricing?) { lock.withLock { seen.append(pricing) } }
    }
}
