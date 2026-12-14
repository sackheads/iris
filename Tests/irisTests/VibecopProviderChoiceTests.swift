import Testing
@testable import IrisKit

/// #1677: Settings → Vibecop recommends the cloud model measured as Vibecop, and says why the others aren't.
@Suite("Vibecop's provider picker recommends the measured model (#1677)")
struct VibecopProviderChoiceTests {
    @Test("choosing a provider fills in its measured model, or leaves the model to type")
    func choosingFillsTheMeasuredModel() {
        #expect(VibecopProviderChoice.ref(choosing: "anthropic") == "anthropic/claude-haiku-5-5")
        #expect(VibecopProviderChoice.ref(choosing: "gemini") == "gemini/")
        #expect(VibecopProviderChoice.ref(choosing: "") == "")
    }

    @Test("the measured model shows its figures as a recommendation")
    func measuredIsRecommended() throws {
        let note = try #require(VibecopProviderChoice.note(provider: "anthropic", model: "claude-haiku-5-5"))
        #expect(note.recommended && note.text == VibecopProviderChoice.measured["anthropic"]?.summary)
        #expect(note.text.contains("23 risky commands") && note.text.contains("$0.00025"))
    }

    @Test("Sonnet and Hydrogen say why they aren't recommended; Sonnet's names the measured one")
    func measuredButNotRecommended() throws {
        let sonnet = try #require(VibecopProviderChoice.note(provider: "anthropic", model: "claude-sonnet-5-5"))
        #expect(!sonnet.recommended && sonnet.text.contains("hasn't been measured in the sandbox")
                && sonnet.text.hasSuffix("The measured one is claude-haiku-5-5."))
        let hydrogen = try #require(VibecopProviderChoice.note(provider: "gemini", model: "gemini-4-hydrogen"))
        #expect(!hydrogen.recommended && hydrogen.text.hasPrefix("Measured at medium thinking, which Vibecop doesn't send"))
    }

    @Test("any other model is unmeasured, an empty one says nothing")
    func othersAreUnmeasured() throws {
        let other = try #require(VibecopProviderChoice.note(provider: "openrouter", model: "some/model"))
        #expect(!other.recommended && other.text == "Unmeasured as Vibecop: nobody has checked how often it approves what it should ask you about.")
        #expect(VibecopProviderChoice.note(provider: "anthropic", model: "  ") == nil)
    }
}
