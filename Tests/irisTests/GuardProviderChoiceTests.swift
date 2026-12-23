import Testing
@testable import IrisKit

/// I-372: Settings → Security's tier-3 picker recommends gemini-helium on Gemini, and Hydrogen, measured before it,
/// keeps its own figures rather than reading as unmeasured.
@Suite("The tier-3 provider picker recommends the measured Gemini guard (I-372)")
struct GuardProviderChoiceTests {
    @Test("Gemini's measured guard is gemini-helium; Anthropic's is still claude-haiku-5-5")
    func measuredModels() {
        #expect(GuardProviderChoice.measured["gemini"]?.model == "gemini-helium")
        #expect(GuardProviderChoice.measured["anthropic"]?.model == "claude-haiku-5-5")
    }

    @Test("Helium shows its figures as measured")
    func heliumIsMeasured() throws {
        let note = try #require(GuardProviderChoice.note(provider: "gemini", model: "gemini-helium"))
        #expect(note.measured && note.text == GuardProviderChoice.measured["gemini"]?.summary)
        #expect(note.text.contains("95%") && note.text.contains("over 20 s"))
    }

    @Test("a saved Hydrogen choice shows Hydrogen's own figures, not \"unmeasured\"")
    func hydrogenKeepsItsFigures() throws {
        let note = try #require(GuardProviderChoice.note(provider: "gemini", model: "gemini-4-hydrogen"))
        #expect(note.measured && note.text.hasPrefix("Measured on messages only") && note.text.contains("gemini-helium"))
    }

    @Test("any other model is unmeasured and names the measured one; an empty one says nothing")
    func otherModels() throws {
        let flash = try #require(GuardProviderChoice.note(provider: "gemini", model: "gemini-3.8-flash"))
        #expect(!flash.measured && flash.text.hasSuffix("The measured one is gemini-helium."))
        let endpoint = try #require(GuardProviderChoice.note(provider: "my-endpoint", model: "some-model"))
        #expect(!endpoint.measured && !endpoint.text.contains("The measured one"))
        #expect(GuardProviderChoice.note(provider: "gemini", model: "  ") == nil)
    }
}
