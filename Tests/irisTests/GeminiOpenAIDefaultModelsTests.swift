import Testing
import Foundation
@testable import IrisKit

/// #1696: the Gemini and OpenAI medium and hard tiers default to Gemini 4 Hydrogen and Neon, and GPT-6.1 Terra and
/// GPT-6.2 Sol; the easy tiers, which are also the cloud canary's model, are unchanged. A default is read on every
/// launch and never written back, so it reaches every install that hasn't stored that tier; a stored id stays.
@Suite("Gemini and OpenAI default tier models (#1696)")
struct GeminiOpenAIDefaultModelsTests {
    private func withStore(_ body: (UserDefaults) -> Void) {
        let name = "iris-1696-\(UUID().uuidString)"
        let store = UserDefaults(suiteName: name)!
        defer {
            store.removePersistentDomain(forName: name)
            IrisDefaults.removeSuiteFile(named: name, in: IrisDefaults.preferencesDirectory)
        }
        body(store)
    }

    @Test("a settings store with no tier stored gets the new defaults, and none is written back")
    func freshDefaults() {
        withStore { store in
            let config = ConfigManager(store: store)
            #expect(config.geminiModelEasy == "gemini-3.1-flash-lite")
            #expect(config.geminiModelMedium == "gemini-4-hydrogen")
            #expect(config.geminiModelHard == "gemini-4-neon")
            #expect(config.openaiModelEasy == "gpt-5.6-luna")
            #expect(config.openaiModelMedium == "gpt-6.1-terra")
            #expect(config.openaiModelHard == "gpt-6.2-sol")
            for key in ["GEMINI_MODEL_MEDIUM", "GEMINI_MODEL_HARD", "OPENAI_MODEL_MEDIUM", "OPENAI_MODEL_HARD"] {
                #expect(store.string(forKey: key) == nil, "\(key) is not written back")
            }
        }
    }

    @Test("a stored model, the old defaults included, is kept; so is a migrated pre-tier one")
    func storedModelsKept() {
        withStore { store in
            store.set("gemini-3.5-flash", forKey: "GEMINI_MODEL_MEDIUM")
            store.set("gpt-5.6-sol", forKey: "OPENAI_MODEL_HARD")
            store.set("OpenAI", forKey: "PRIMARY_PROVIDER")
            store.set("gpt-5.6-terra", forKey: "MODEL_MEDIUM")
            let config = ConfigManager(store: store)
            #expect(config.geminiModelMedium == "gemini-3.5-flash")
            #expect(config.geminiModelHard == "gemini-4-neon")
            #expect(config.openaiModelHard == "gpt-5.6-sol")
            #expect(config.openaiModelMedium == "gpt-5.6-terra")
        }
    }
}
