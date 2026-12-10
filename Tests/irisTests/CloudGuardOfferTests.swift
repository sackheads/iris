import Testing
import Foundation
@testable import IrisKit

/// #1661: the offer of claude-haiku-5-5 as the tier-3 guard. Shown only with Anthropic credentials, on Vertex only after
/// the person's check succeeds, and nothing changes until they accept. No key is set and no request leaves the process.
@MainActor
@Suite("Cloud guard offer: Haiku 5.5 (#1661)", .timeLimit(.minutes(1)))
struct CloudGuardOfferTests {
    private func settings() -> (ConfigManager, String) {
        let suite = "iris-cloudguardoffer-\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suite)!
        store.removePersistentDomain(forName: suite)
        let config = ConfigManager(store: store)
        config.primaryProvider = LLMProvider.gemini.rawValue
        config.geminiAuthMode = GeminiAuthMode.adc.rawValue
        config.anthropicAuthMode = AnthropicAuthMode.vertex.rawValue
        config.anthropicVertexProject = "my-proj"
        config.promptGuardEngine = "llama_cpp"
        return (config, suite)
    }

    private func teardown(_ suite: String) {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        IrisDefaults.removeSuiteFile(named: suite, in: IrisDefaults.preferencesDirectory)
    }

    private let keychain = KeychainManager(serviceSuffix: ".test-\(UUID().uuidString)")

    @Test("shown with an API key; a check first on Vertex; hidden without credentials; in use once accepted")
    func decide() {
        #expect(CloudGuardOffer.decide(guardRef: "", anthropicConfigured: true, onVertex: false) == .offer)
        #expect(CloudGuardOffer.decide(guardRef: "", anthropicConfigured: true, onVertex: true) == .needsCheck)
        #expect(CloudGuardOffer.decide(guardRef: "", anthropicConfigured: false, onVertex: false) == .notOffered)
        #expect(CloudGuardOffer.decide(guardRef: "", anthropicConfigured: false, onVertex: true) == .notOffered)
        #expect(CloudGuardOffer.decide(guardRef: "anthropic/claude-haiku-5-5", anthropicConfigured: true, onVertex: false) == .inUse)
        #expect(CloudGuardOffer.decide(guardRef: "gemini/gemini-4-hydrogen", anthropicConfigured: true, onVertex: false) == .offer,
                "another cloud guard doesn't hide it")
    }

    @Test("on a Gemini-primary install with Vertex Claude, the offer stands: the primary doesn't matter (#1662)")
    func primaryDoesNotMatter() {
        let (config, suite) = settings(); defer { teardown(suite) }
        #expect(CloudGuardOffer.decide(config: config) == .needsCheck)
        config.anthropicVertexProject = ""
        #expect(CloudGuardOffer.decide(config: config) == .notOffered)
    }

    @Test("accepting sets the ref and leaves the local guard as it was; not accepting changes nothing")
    func acceptAndDecline() {
        let (config, suite) = settings(); defer { teardown(suite) }
        config.promptGuardModel = ConfigManager.defaultLocalModel
        #expect(config.tier3CloudModelRef == "", "an install is untouched until the click")
        CloudGuardOffer.accept(config: config)
        #expect(config.tier3CloudModelRef == "anthropic/claude-haiku-5-5")
        #expect(config.promptGuardEngine == "llama_cpp" && config.promptGuardModel == ConfigManager.defaultLocalModel,
                "the local guard stays, as the fallback")
        #expect(CloudGuardOffer.decide(config: config) == .inUse)
    }

    @Test("the Vertex check: one request to the model on the guard's route; a 404 or 403 says where to enable it")
    func check() async {
        let (config, suite) = settings(); defer { teardown(suite) }
        let seen = Locked<[String]>([])
        let ok: CloudAuxiliaryEngine.RoutedTransport = { route, _, model, _ in
            seen.mutate { $0.append("\(route.providerId)/\(model)") }
            return GeminiResponse(candidates: [Candidate(content: Content(role: "model", parts: [Part(text: "OK")]))], usageMetadata: nil)
        }
        #expect(await CloudGuardOffer.check(config: config, keychain: keychain, transport: ok) == nil)
        #expect(seen.value == ["anthropic/claude-haiku-5-5"])

        let forbidden: CloudAuxiliaryEngine.RoutedTransport = { _, _, _, _ in
            throw APIError.http(provider: "Anthropic (Vertex AI)", statusCode: 403, body: Data(#"{"error":{"message":"Permission denied"}}"#.utf8))
        }
        let failure = await CloudGuardOffer.check(config: config, keychain: keychain, transport: forbidden)
        #expect(failure?.contains("Model Garden") == true)

        config.anthropicVertexProject = ""
        let refused = await CloudGuardOffer.check(config: config, keychain: keychain, transport: ok)
        #expect(refused != nil && seen.value.count == 1, "no credentials: no request")
    }

    @Test("the offer says the cost, that the text goes to Anthropic, and what happens offline")
    func text() {
        let text = CloudGuardOffer.offerText
        #expect(text.contains("$0.0002"))
        #expect(text.contains("sent to Anthropic"))
        #expect(text.contains("can't be reached") && text.contains("local guard"))
        #expect(CloudGuardOffer.checkText.contains("paid"))
    }

    @Test("the offer's words match #1668's: no \"kept from the model\", no \"first\", and the credential fallback (the minder's #1686 pass)")
    func wordsMatchTheGuardCard() {
        #expect(!CloudGuardOffer.offerText.contains("from the model"))
        #expect(CloudGuardOffer.offerText.contains("wrongly blocks about 1 in 50"))
        #expect(CloudGuardOffer.offerText.contains("or refuses your credentials"))
        #expect(CloudGuardOffer.offerText.contains("Checked by → The local guard"))
        #expect(CloudGuardOffer.offerText.contains("Gemma 4 12B"), "compared with both local guards, since the 12B is offered too")
        #expect(CloudGuardOffer.offerText.contains("as many in messages as Gemma 4 12B"), "60 of 63 each: not 'more'")
    }

    @Test("with another provider already checking, the card says Use replaces it (dev-2's #1686 review)")
    func saysWhatItReplaces() {
        #expect(CloudGuardOffer.replacing("gemini/gemini-4-hydrogen", providerName: { $0 == "gemini" ? "Gemini" : $0 })
                == "Guarded text is checked by gemini-4-hydrogen on Gemini now; Use replaces it with Claude Haiku 5.5.")
        #expect(CloudGuardOffer.replacing("") == nil)
        #expect(CloudGuardOffer.replacing("anthropic/claude-haiku-5-5") == nil)
    }

    @Test("Not Now is remembered, so the offer stays one line across launches")
    func dismissalPersists() {
        let (config, suite) = settings(); defer { teardown(suite) }
        #expect(!config.cloudGuardOfferDismissed)
        config.cloudGuardOfferDismissed = true
        let relaunched = ConfigManager(store: UserDefaults(suiteName: suite)!)
        #expect(relaunched.cloudGuardOfferDismissed)
        #expect(relaunched.tier3CloudModelRef == "", "putting the offer aside changes no guard")
    }

    @Test("the Ollama offer is decided as before, beside it")
    func ollamaUnaffected() {
        #expect(Tier3Offer.decide(physicalMemory: 32 << 30, ollama: .reachable(installed: [])) == .offer(needsPull: true))
        #expect(Tier3Offer.decide(physicalMemory: 16 << 30, ollama: .unreachable) == .notOffered)
    }
}
