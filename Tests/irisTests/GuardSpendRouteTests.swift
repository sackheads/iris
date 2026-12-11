import Testing
import Foundation
@testable import IrisKit

/// #1676, #1689: the guard spend sinks #1667 didn't reach. A routed guard call is priced at its provider's rate wherever
/// its tokens land: the health probe's own call (#1689), a script run's posted-line check, and a blocked run's card
/// verdict added to a closed row (#1676). A call on the primary keeps counting as the run's own tokens.
@MainActor
@Suite("Routed guard spend is priced by route in every sink (#1676, #1689)", .timeLimit(.minutes(1)))
struct GuardSpendRouteTests {
    private let deepseek = DelegatedPricing(providerId: "deepseek", model: "deepseek-v4-pro", family: "deepseek")

    nonisolated private static func usage(prompt: Int, output: Int) -> UsageMetadata {
        UsageMetadata(promptTokenCount: prompt, candidatesTokenCount: output, totalTokenCount: prompt + output)
    }

    private final class Recorded: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [(UsageMetadata, DelegatedPricing?)] = []
        func add(_ u: UsageMetadata, _ p: DelegatedPricing?) { lock.withLock { items.append((u, p)) } }
        var all: [(UsageMetadata, DelegatedPricing?)] { lock.withLock { items } }
    }

    @Test("the health probe reports its answer's usage, priced like the routed call it stands beside (#1689; Vibecop's too, #1691)",
          arguments: [CloudAuxiliaryEngine.routedRole, CloudAuxiliaryEngine.vibecopRoutedRole])
    func probeReports(role: String) async throws {
        let suite = "iris-spend-\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suite)!
        defer { store.removePersistentDomain(forName: suite); IrisDefaults.removeSuiteFile(named: suite, in: IrisDefaults.preferencesDirectory) }
        let config = ConfigManager(store: store)
        config.primaryProvider = LLMProvider.openai.rawValue
        config.geminiAuthMode = GeminiAuthMode.adc.rawValue
        config.tier3CloudModelRef = "gemini/gemini-4-hydrogen"
        config.vibecopEngine = "cloud"
        config.vibecopCloudModelRef = "gemini/gemini-4-hydrogen"
        let keychain = KeychainManager(serviceSuffix: ".test-\(UUID().uuidString)")
        let transport: CloudAuxiliaryEngine.RoutedTransport = { _, _, _, _ in
            GeminiResponse(candidates: [Candidate(content: Content(role: "model", parts: [Part(text: "OK")]), finishReason: "STOP")],
                           usageMetadata: Self.usage(prompt: 12, output: 1))
        }
        let cloud = CloudAuxiliaryEngine.make(role: role, config: config, keychain: keychain, transport: transport)
        let recorded = Recorded()
        let outcome = await GuardUsage.$sink.withValue(GuardUsage.Sink(record: { recorded.add($0, $1) })) {
            await cloud.healthProbe?("gemini-4-hydrogen")
        }
        #expect(outcome == .answered)
        #expect((cloud.hedgeMonitor != nil) == (role == CloudAuxiliaryEngine.routedRole), "only the canary hedges (dev-2's review)")
        let calls = recorded.all
        #expect(calls.count == 1, "the probe's call is reported")
        #expect(calls.first?.0.promptTokenCount == 12)
        #expect(calls.first?.1?.providerId == "gemini" && calls.first?.1?.model == "gemini-4-hydrogen", "priced at the route")
    }

    @Test("a script run's spend: the primary's calls are its tokens, a routed call is a priced charge, not raw tokens (#1676)")
    func scriptSpend() async throws {
        let primary = (provider: "Anthropic", model: "claude-sonnet-5-5")
        let spend = GuardSpend(primary: primary)
        await spend.sink.record(Self.usage(prompt: 100, output: 10), nil)
        await spend.sink.record(Self.usage(prompt: 1000, output: 50), deepseek)
        let total = spend.total
        #expect(total.promptTokenCount == 100 && total.candidatesTokenCount == 10, "only the primary's call is the run's own tokens")
        #expect(total.delegatedCharges.count == 1)
        let charge = try #require(total.delegatedCharges.first)
        #expect(charge.providerId == "deepseek" && charge.model == "deepseek-v4-pro")
        #expect(charge.prompt == 1000 && charge.output == 50)
        // dev-3's #1692 review: weighed against the primary, the unit the row's own tokens are in, never the snapshot's cheapest.
        let spent = UsageComponents(prompt: 1000, output: 50)
        let expected = PriceBook.shared.charge(spent, pricing: deepseek, primaryProvider: primary.provider, primaryModel: primary.model)
        #expect(charge.weighted == expected.weighted)
        let againstNothing = PriceBook.shared.charge(spent, pricing: deepseek, primaryProvider: nil, primaryModel: nil)
        #expect(charge.weighted != againstNothing.weighted, "not in the cheapest model's units")
    }

    @Test("a blocked run's card verdict, added after the row closed: a routed call is merged into the row's charges (#1676)")
    func cardVerdictOnClosedRow() throws {
        let store = try ConversationStore.inMemory()
        let job = Job(name: "j", prompt: "p", trigger: .schedule(.interval(seconds: 60)))
        try store.ledger.upsert(job)
        var run = JobRun(jobId: job.id, jobName: job.name, triggerKind: "schedule", startedAt: Date(timeIntervalSince1970: 1_700_000_000))
        run.provider = "Anthropic"
        run.model = "claude-sonnet-5-5"
        try store.ledger.begin(run: run)
        try store.ledger.finish(runId: run.id, status: .blockedOnApproval, outcome: nil, failureReason: "needs approval",
                                blockedTool: "run_command", tokens: TokenUsage(), finishedAt: Date(timeIntervalSince1970: 1_700_000_001))
        try store.ledger.addUsage(runId: run.id, usage: Self.usage(prompt: 400, output: 20), pricing: deepseek)
        try store.ledger.addUsage(runId: run.id, usage: Self.usage(prompt: 100, output: 5), pricing: deepseek)
        try store.ledger.addUsage(runId: run.id, usage: Self.usage(prompt: 30, output: 3))
        let row = try #require(try store.ledger.run(id: run.id))
        #expect(row.promptTokens == 30, "only the primary's call is the row's own tokens")
        #expect(row.delegatedCharges.count == 1, "one model, merged")
        #expect(row.delegatedCharges.first?.prompt == 500 && row.delegatedCharges.first?.output == 25)
        // Weighed against the row's own provider and model (dev-3's #1692 review).
        let book = PriceBook.shared
        let expected = book.charge(UsageComponents(prompt: 400, output: 20), pricing: deepseek, primaryProvider: "Anthropic",
                                   primaryModel: "claude-sonnet-5-5").weighted
            + book.charge(UsageComponents(prompt: 100, output: 5), pricing: deepseek, primaryProvider: "Anthropic",
                          primaryModel: "claude-sonnet-5-5").weighted
        #expect(row.delegatedCharges.first?.weighted == expected)
        #expect(row.provider == "Anthropic" && row.model == "claude-sonnet-5-5", "the stamp the charge was weighed against")
    }
}
