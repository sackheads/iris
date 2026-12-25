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

    @Test("a Providers row shows the sign-in while the family can't authenticate or the person has it open, switch on or off")
    func rowDisclosure() {
        #expect(FamilySignInView.showsInRow(configured: false, open: false), "not signed in: the only way to sign in")
        #expect(FamilySignInView.showsInRow(configured: true, open: true), "signed in while open: stays open")
        #expect(!FamilySignInView.showsInRow(configured: true, open: false),
                "signed in and folded: the key hint, whether or not the switch is on (#1831)")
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

    // MARK: The row's disclosure (dev-1's review): signing in must not fold the field being edited

    /// Anthropic's row as `SubagentProvidersSection` builds it: `configured` re-read from the config on every render.
    private struct AnthropicRow: View {
        let config: ConfigManager
        var open: Bool? = nil
        var quota: String? = nil
        var body: some View {
            let quota = self.quota
            Form {
                FamilySignInDisclosure(config: config, family: .anthropic,
                                       configured: config.isConfigured(family: .anthropic), open: open,
                                       quotaProject: { quota })
            }
        }
    }

    private static let rowSize = CGSize(width: 520, height: 320)

    /// Ink of the bare sign-in in the same Form, which is always open: what a row that stayed open looks like. Not drawn
    /// through the disclosure, so a disclosure that folds can't fold the reference too.
    private func openInk(_ config: ConfigManager) -> Int {
        ViewHost(size: Self.rowSize) { Form { FamilySignInView(config: config, family: .anthropic, quotaProject: { nil }) } }
            .inkPixels()
    }

    @Test("a row opened unsigned-in stays open as the person types the project that signs it in")
    func typingDoesNotFold() {
        let (config, _, suite) = harness(); defer { teardown(suite) }
        let host = ViewHost(size: Self.rowSize) { AnthropicRow(config: config) }
        #expect(host.inkPixels() > 0, "the row rendered")
        host.repaints(within: 1) { config.anthropicVertexProject = "p" }
        #expect(config.isConfigured(family: .anthropic), "precondition: the first character signs it in")
        #expect(host.inkPixels() * 2 > openInk(config), "still open, not folded to the button")
    }

    @Test("a row opened unsigned-in stays open when the quota project prefills it")
    func prefillDoesNotFold() {
        let (config, _, suite) = harness(); defer { teardown(suite) }
        let host = ViewHost(size: Self.rowSize) { AnthropicRow(config: config, quota: "quota-project") }
        let deadline = TestClock.deadline(8)
        while config.anthropicVertexProject.isEmpty && TestClock.now() < deadline { host.repaints(within: 0.1) {} }
        #expect(config.anthropicVertexProject == "quota-project", "precondition: the prefill ran")
        host.repaints(within: 1) {}
        #expect(host.inkPixels() * 2 > openInk(config), "still open, not folded to the button")
    }

    @Test("control: a row that's signed in from the start is folded, which the ink tells apart")
    func signedInRowIsFolded() {
        let (config, _, suite) = harness(); defer { teardown(suite) }
        config.anthropicVertexProject = "p"
        let folded = ViewHost(size: Self.rowSize) { AnthropicRow(config: config) }.inkPixels()
        #expect(folded > 0, "the folded row rendered its button")
        #expect(folded * 2 < openInk(config))
    }

    // MARK: #1831: a signed-in row folds whatever its switch says, and a cleared sign-in reopens and stays open

    /// The row in a VStack, not a Form: offscreen, a Form never lays out the rows a folded row grows into (its ink only
    /// shrank, while the same row in a stack opened), so a fold that opens is measured here.
    private struct StackRow: View {
        let config: ConfigManager
        var body: some View {
            VStack(alignment: .leading) {
                FamilySignInDisclosure(config: config, family: .anthropic,
                                       configured: config.isConfigured(family: .anthropic), quotaProject: { nil })
            }
            .frame(width: FamilySignInTests.rowSize.width, height: FamilySignInTests.rowSize.height, alignment: .topLeading)
        }
    }

    private func openStackInk(_ config: ConfigManager) -> Int {
        ViewHost(size: Self.rowSize) {
            VStack(alignment: .leading) { FamilySignInView(config: config, family: .anthropic, quotaProject: { nil }) }
                .frame(width: Self.rowSize.width, height: Self.rowSize.height, alignment: .topLeading)
        }.inkPixels()
    }

    @Test("a folded row whose sign-in is cleared opens, and stays open as the person types the new one")
    func clearedSignInReopens() {
        let (config, _, suite) = harness(); defer { teardown(suite) }
        config.anthropicVertexProject = "p"
        let host = ViewHost(size: Self.rowSize) { StackRow(config: config) }
        #expect(host.inkPixels() * 2 < openStackInk(config), "precondition: folded")
        #expect(host.repaints { config.anthropicVertexProject = "" })
        #expect(host.inkPixels() * 2 > openStackInk(config), "not signed in: open")
        host.repaints(within: 1) { config.anthropicVertexProject = "q" }
        #expect(config.isConfigured(family: .anthropic), "precondition: the first character signs it in again")
        #expect(host.inkPixels() * 2 > openStackInk(config), "still open, not folded mid-edit")
    }

    @Test("control: a folded row doesn't redraw for a change that leaves it signed in")
    func foldedRowIgnoresOtherFields() {
        let (config, _, suite) = harness(); defer { teardown(suite) }
        config.anthropicVertexProject = "p"
        let host = ViewHost(size: Self.rowSize) { AnthropicRow(config: config) }
        #expect(host.inkPixels() > 0, "the folded row rendered")
        #expect(!host.repaints(within: 1) { config.anthropicVertexLocation = "us-east5" })
    }

    @Test("a signed-in row's caption lists the family's tier models, read-only, and says where they're set")
    func tierCaption() {
        let (config, _, suite) = harness(); defer { teardown(suite) }
        config.anthropicModelEasy = "claude-haiku-5-5"
        config.anthropicModelMedium = "claude-sonnet-5-6"
        config.anthropicModelHard = " "
        config.geminiModelMedium = "gemini-primary-medium"
        let caption = SubagentProvidersSection.tierCaption(.anthropic, config: config)
        #expect(caption.contains("easy claude-haiku-5-5 · medium claude-sonnet-5-6 · hard not set"))
        #expect(caption.contains("set in the primary block"))
        #expect(caption.contains("whole context to \(LLMProvider.anthropic.rawValue)"))
        #expect(!caption.contains(config.geminiModelMedium), "its own family's models, not the primary's")
    }
}
