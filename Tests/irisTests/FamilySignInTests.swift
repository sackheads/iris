import Testing
import Foundation
import SwiftUI
@testable import IrisKit

/// #1824: a built-in family's sign-in is editable whether or not it's the primary. One view, `FamilySignInView`, serves
/// the primary block and the family's Providers row. Each test has its own `ConfigManager` over its own suite and its own
/// in-memory `KeychainManager` (Invariant 7), and no test sets an API key, so nothing is written through the secret setters.
@MainActor
@Suite("A family's sign-in outside the primary (#1824)", .timeLimit(.minutes(1)))
struct FamilySignInTests {
    private func harness() -> (ConfigManager, KeychainManager, String) {
        let suite = "iris-familysignin-\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suite)!
        store.removePersistentDomain(forName: suite)
        let config = ConfigManager(store: store)
        // Gemini over ADC is the primary, as in the issue; Anthropic starts on Vertex with no project, so unconfigured.
        config.primaryProvider = LLMProvider.gemini.rawValue
        config.geminiAuthMode = GeminiAuthMode.adc.rawValue
        config.anthropicAuthMode = AnthropicAuthMode.vertex.rawValue
        config.anthropicVertexProject = ""
        return (config, KeychainManager(serviceSuffix: ".test-\(UUID().uuidString)"), suite)
    }

    private func teardown(_ suite: String) {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        IrisDefaults.removeSuiteFile(named: suite, in: IrisDefaults.preferencesDirectory)
    }

    @Test("each family's sign-in shows the controls for its authentication method")
    func controlsFollowTheMethod() {
        let (config, _, suite) = harness(); defer { teardown(suite) }
        #expect(FamilySignInView.controls(.gemini, config: config) == [.authMethod, .adcHint, .baseURL])
        config.geminiAuthMode = GeminiAuthMode.apiKey.rawValue
        #expect(FamilySignInView.controls(.gemini, config: config) == [.authMethod, .apiKey, .baseURL])

        #expect(FamilySignInView.controls(.anthropic, config: config)
                == [.authMethod, .vertexProject, .vertexLocation, .vertexHint])
        config.anthropicAuthMode = AnthropicAuthMode.apiKey.rawValue
        #expect(FamilySignInView.controls(.anthropic, config: config) == [.authMethod, .apiKey, .baseURL])

        #expect(FamilySignInView.controls(.openai, config: config) == [.apiKey, .baseURL])
    }

    @Test("a Providers row shows the sign-in while its switch is on or the family can't authenticate, and folds otherwise")
    func rowDisclosure() {
        #expect(FamilySignInView.showsInRow(enabled: false, configured: false), "not signed in: the only way to sign in")
        #expect(FamilySignInView.showsInRow(enabled: true, configured: true))
        #expect(FamilySignInView.showsInRow(enabled: true, configured: false))
        #expect(!FamilySignInView.showsInRow(enabled: false, configured: true), "signed in and off: just the key hint")
    }

    @Test("a non-primary Anthropic on Vertex with a project is configured, and usable once its switch is on")
    func nonPrimaryVertexIsUsable() throws {
        let (config, keychain, suite) = harness(); defer { teardown(suite) }
        let anthropic = { config.providerRegistry(keychain: keychain).first { $0.id == ProviderSlug.id(of: .anthropic) } }
        #expect(!config.isConfigured(family: .anthropic), "precondition: Vertex with no project")
        #expect(anthropic()?.hasKey == false)

        // What the row's fields write: the same ConfigManager properties the primary block edits.
        config.anthropicVertexProject = "claude-on-vertex"
        #expect(config.isConfigured(family: .anthropic))
        #expect(anthropic()?.isPrimary == false)
        #expect(anthropic()?.hasKey == true)
        #expect(anthropic()?.usable == false, "configured but switched off")

        config.setSubagentUse(BuiltInSubagentUse(enabled: true), for: .anthropic)
        #expect(anthropic()?.usable == true)
        let route = try config.subagentRoute(provider: ProviderSlug.id(of: .anthropic), model: nil, keychain: keychain).get()
        #expect(route.target == .builtIn(.anthropic))
        #expect(config.primaryProvider == LLMProvider.gemini.rawValue, "the primary never changed")
    }

    @Test("an unsigned-in family's refusal says where to sign it in")
    func refusalNamesTheRow() {
        let (config, keychain, suite) = harness(); defer { teardown(suite) }
        config.setSubagentUse(BuiltInSubagentUse(enabled: true), for: .anthropic)
        guard case .failure(let refusal) = config.subagentRoute(provider: "anthropic", model: nil, keychain: keychain) else {
            Issue.record("an unconfigured family must refuse"); return
        }
        #expect(refusal.message.contains("its row under Providers"))
    }

    /// Below the authentication picker, whose own label redraws on any change of method: the region must show that the
    /// fields under it changed, not just the picker (a frozen list of controls redrew only the picker).
    private static let belowPicker = CGRect(x: 0, y: 0.3, width: 1, height: 0.7)

    /// The row's sign-in reads the config in `body`, so switching Anthropic from Vertex to a key redraws its fields.
    @Test("the sign-in redraws its fields when its authentication method changes")
    func redrawsOnMethodChange() {
        let (config, _, suite) = harness(); defer { teardown(suite) }
        // A typed project, so the Vertex hint's prefill task returns before it reads any ADC file.
        config.anthropicVertexProject = "claude-on-vertex"
        let host = ViewHost(size: CGSize(width: 520, height: 320), region: Self.belowPicker) {
            Form { FamilySignInView(config: config, family: .anthropic) }
        }
        #expect(host.inkPixels() > 0, "the sign-in rendered")
        #expect(host.repaints { config.anthropicAuthMode = AnthropicAuthMode.apiKey.rawValue })
    }

    @Test("control: a change to another family's sign-in doesn't redraw this one")
    func otherFamilyDoesNotRedraw() {
        let (config, _, suite) = harness(); defer { teardown(suite) }
        config.anthropicVertexProject = "claude-on-vertex"
        let host = ViewHost(size: CGSize(width: 520, height: 320), region: Self.belowPicker) {
            Form { FamilySignInView(config: config, family: .anthropic) }
        }
        #expect(host.inkPixels() > 0, "the sign-in rendered")
        #expect(!host.repaints(within: 1) { config.geminiAuthMode = GeminiAuthMode.apiKey.rawValue })
    }
}
