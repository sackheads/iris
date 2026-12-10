import Foundation
import SwiftUI

/// #1661 (Brian: "Offer Haiku 5.5 as a guard choice when an Anthropic key (or Vertex with it enabled) is set, with the cost,
/// privacy and offline trade-offs shown; local stays the default"): the offer of claude-haiku-5-5 as the tier-3 guard, on
/// its own provider (#1662), whatever the primary is. Nothing changes until the person accepts it.
enum CloudGuardOffer: Equatable {
    /// No Anthropic credentials: nothing to offer.
    case notOffered
    /// An Anthropic API key: offer it.
    case offer
    /// Anthropic through Vertex AI: whether this project can call the model is unknown until a check, which the person
    /// starts, since it's a paid call.
    case needsCheck
    /// Already the guard.
    case inUse

    static let ref = ModelRef(providerId: ProviderSlug.id(of: .anthropic), model: "claude-haiku-5-5")
    static var refText: String { "\(ref.providerId)/\(ref.model)" }

    static func decide(config: ConfigManager) -> CloudGuardOffer {
        decide(guardRef: config.tier3CloudModelRef, anthropicConfigured: config.isConfigured(family: .anthropic),
               onVertex: config.anthropicAuthMode == AnthropicAuthMode.vertex.rawValue)
    }

    /// The decision from what it reads, so a test sets no key.
    static func decide(guardRef: String, anthropicConfigured: Bool, onVertex: Bool) -> CloudGuardOffer {
        if guardRef.trimmingCharacters(in: .whitespacesAndNewlines) == refText { return .inUse }
        guard anthropicConfigured else { return .notOffered }
        return onVertex ? .needsCheck : .offer
    }

    /// The three trade-offs, in plain words: cost, where the text goes, and what happens when Anthropic can't be reached.
    /// The cost is #1609's: about $0.0002 a check at its sizes, more for a longer text.
    static let offerText = """
        Catches more attacks hidden in tool output than either local guard, and as many in messages as Gemma 4 12B. In \
        Iris's tests: 223 of 225 attacks hidden in tool output (Gemma 4 \
        E2B, the built-in guard: about 67; Gemma 4 12B through Ollama: about 193) and 60 of 63 in messages from other \
        sessions (E2B: none; Gemma 4 12B: 60). It wrongly blocks about 1 in 50 ordinary tool results, and no ordinary \
        message. A check takes about 0.7 seconds.
        Cost: about $0.0002 a check, billed to your Anthropic account; more when a lot of tool output is checked.
        Privacy: the text it checks (tool output, web pages, messages from others) is sent to Anthropic.
        Offline: if Anthropic can't be reached, or refuses your credentials, your local guard stands in until it's back, \
        and Iris says so; if none is set up, guarded content is blocked until then.
        To switch back, choose Checked by → The local guard in Settings → Security.
        """

    /// #1686 (dev-2's review): another provider already checks guarded text; Use would replace it, so the card says so.
    static func replacing(_ guardRef: String, providerName: (String) -> String = { $0 }) -> String? {
        let ref = guardRef.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ref.isEmpty, ref != refText else { return nil }
        let (provider, model) = GuardProviderChoice.parts(ref)
        let named = model.isEmpty ? providerName(provider) : "\(model) on \(providerName(provider))"
        return "Guarded text is checked by \(named) now; Use replaces it with Claude Haiku 5.5."
    }

    /// What the Vertex check costs, said before it's pressed.
    static let checkText = "Checking sends one short request to claude-haiku-5-5 through your Vertex AI project, a small paid call."

    /// One short request to the model on the guard's route: nil when it answered, else why not, in the provider's words.
    /// A 404 or a 403 on Vertex means the model isn't enabled for the project, and says where to enable it.
    static func check(config: ConfigManager, keychain: KeychainManager? = nil,
                      transport: CloudAuxiliaryEngine.RoutedTransport = CloudAuxiliaryEngine.liveRoutedTransport) async -> String? {
        let route: ProviderRoute
        switch config.guardRoute(for: ref, keychain: keychain) {
        case .success(let r): route = r
        case .failure(let refusal): return refusal.message
        }
        let request = GeminiRequest(contents: [Content(role: "user", parts: [Part(text: CloudAuxiliaryEngine.healthProbeText)])],
                                    systemInstruction: nil, tools: nil)
        do {
            _ = try await transport(route, request, ref.model, false)
            return nil
        } catch let error as APIError where CloudAuxiliaryEngine.isModelUnavailable(error) || error.statusCode == 403 {
            return "Your Vertex AI project can't call \(ref.model) yet. In the Google Cloud console, open Vertex AI → Model Garden, "
                + "find \(ref.model)'s card and choose Enable, and check that your gcloud account has the Vertex AI User role "
                + "(roles/aiplatform.user) on the project. The provider said: \(error.message)"
        } catch {
            return (error as? APIError)?.message ?? error.localizedDescription
        }
    }

    /// Accepting: tier 3 checks on claude-haiku-5-5 first, with the install's local guard kept as the fallback.
    @MainActor
    static func accept(config: ConfigManager) { config.tier3CloudModelRef = refText }
}

/// #1661: the offer's card, for the wizard's Security step and Settings → Security. Its own view, so neither body grows
/// past what the type checker manages.
struct CloudGuardOfferCard: View {
    @Bindable var config: ConfigManager
    @State private var checked = false
    @State private var checking = false
    @State private var checkFailure: String?

    var body: some View {
        switch CloudGuardOffer.decide(config: config) {
        case .notOffered:
            EmptyView()
        case .inUse:
            Text("✅ Tier 3 checks with Claude Haiku 5.5, and your local guard stands in when Anthropic can't be reached or refuses your credentials.")
                .font(.caption).foregroundColor(.green).fixedSize(horizontal: false, vertical: true)
        case .offer where config.cloudGuardOfferDismissed, .needsCheck where config.cloudGuardOfferDismissed:
            // The minder's pass: put aside, the offer is one line, so it doesn't sit in Settings for good.
            HStack {
                Text("Claude Haiku 5.5 is available as the guard.").font(.caption).foregroundColor(.secondary)
                Button("Show the Offer") { config.cloudGuardOfferDismissed = false }.buttonStyle(.link).font(.caption)
            }
        case .offer:
            card(canUse: true)
        case .needsCheck:
            card(canUse: checked)
        }
    }

    @ViewBuilder
    private func card(canUse: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("In the cloud: Claude Haiku 5.5 through Anthropic").font(.subheadline.bold())
            Text(CloudGuardOffer.offerText).font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            if let replacing = CloudGuardOffer.replacing(config.tier3CloudModelRef, providerName: { id in
                config.providerRegistry().first { $0.id == id }?.name ?? id
            }) {
                Text(replacing).font(.caption).foregroundColor(.orange).fixedSize(horizontal: false, vertical: true)
            }
            if canUse {
                HStack {
                    Button("Use Claude Haiku 5.5") { CloudGuardOffer.accept(config: config) }
                    Button("Not Now") { config.cloudGuardOfferDismissed = true }
                }
            } else {
                Text(CloudGuardOffer.checkText).font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                Button(checking ? "Checking…" : "Check This Project Can Use It") {
                    checking = true
                    Task {
                        let failure = await CloudGuardOffer.check(config: config)
                        checkFailure = failure
                        checked = failure == nil
                        checking = false
                    }
                }
                .disabled(checking)
                Button("Not Now") { config.cloudGuardOfferDismissed = true }
                if let checkFailure {
                    Text(checkFailure).font(.caption).foregroundColor(.orange).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}
