import Testing
import Foundation
@testable import IrisKit

/// #1351: a run that declared it needs no secret stops at a real Keychain call rather than waiting on a dialog, and
/// nothing before its bypass loads the settings. The real path never runs under tests (the in-memory store is forced
/// while XCTest is loaded), so the declaration is a table here and its wiring is pinned by source text, as
/// `InboxRoutingTests` pins its sites.
@Suite("A run that needs no secret never waits on a Keychain dialog (#1351)")
struct UnattendedKeychainGateTests {
    @Test("a probe that needs no secret declares so; one that may need the home's secrets doesn't")
    func declarations() {
        func fixtures(_ auth: String, model: String) -> GuardProbeCLI.Options {
            var f = GuardProbeFixtures.Options(); f.model = model; f.geminiAuth = auth
            var o = GuardProbeCLI.Options(); o.fixtures = f; return o
        }
        #expect(UnattendedKeychainGate.declaresNoKeychain(fixtures("adc", model: "cloud:gemini/gemini-4-hydrogen")), "work's run")
        #expect(UnattendedKeychainGate.declaresNoKeychain(fixtures("adc", model: "ollama:gemma4")))
        #expect(!UnattendedKeychainGate.declaresNoKeychain(fixtures("key", model: "cloud:gemini/gemini-4-hydrogen")), "a key is a secret")

        var local = GuardProbeCLI.Options(); local.engine = "ollama"; local.model = "gemma4"; local.tier2 = "t2"
        #expect(UnattendedKeychainGate.declaresNoKeychain(local), "fully local overrides")
        var cloud = local; cloud.engine = "cloud"
        #expect(!UnattendedKeychainGate.declaresNoKeychain(cloud), "--engine cloud reads the home's key")
        var partial = GuardProbeCLI.Options(); partial.model = "gemma4"
        #expect(!UnattendedKeychainGate.declaresNoKeychain(partial), "a partial override reads the rest of the home")
        #expect(!UnattendedKeychainGate.declaresNoKeychain(GuardProbeCLI.Options()), "the bare probe reads the home by design")
        var compare = GuardProbeCLI.Options(); compare.compare = "/tmp/x"
        #expect(!UnattendedKeychainGate.declaresNoKeychain(compare))
        #expect(UnattendedKeychainGate.message == "this run would read the Keychain; pass --gemini-auth adc or run attended")
    }

    @Test("only IrisMain declares, after parsing: no other source sets the flag")
    func declaredOnlyByIrisMain() throws {
        let dir = PerfPaths.repoRoot().appendingPathComponent("Sources/IrisKit")
        let setters = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".swift") }
            .filter { (try? String(contentsOf: dir.appendingPathComponent($0), encoding: .utf8))?.contains("UnattendedKeychainGate.declareNoKeychain()") == true }
        #expect(setters == ["IrisMain.swift"])
        // It exits as the probe does, `_exit` after a flush: `exit` would run ggml's static destructors (#1007).
        let gate = try String(contentsOf: dir.appendingPathComponent("UnattendedKeychainGate.swift"), encoding: .utf8)
        #expect(gate.contains("exitAfterPossibleGGMLLoad(78)"))
        #expect(gate.range(of: #"(^|[^A-Za-z_])exit\("#, options: .regularExpression) == nil, "no bare exit(")
    }

    /// Work's 12-hour hang: `--fixtures` checks its arm's price before it turns the Keychain bypass on, and pricing a
    /// Gemini model used to resolve `ConfigManager.shared` (a default argument), whose init reads the real Keychain.
    @Test("a fixtures run's checks before the bypass, a Gemini price included, never resolve ConfigManager.shared")
    func fixturesPreBypassTouchesNoSettings() async {
        var o = GuardProbeFixtures.Options()
        o.dir = "/nonexistent"; o.model = "cloud:gemini/not-a-listed-model"; o.arm = "a"; o.out = "/nonexistent"
        o.allowPaid = true
        let access = ConfigManagerAccess()
        // The unlisted model is refused at the paid check (64), before the bypass and any network call.
        let code = await ConfigManagerAccess.$recorder.withValue(access) { await GuardProbeFixtures.run(o) }
        #expect(code == 64)
        #expect(access.count == 0, "nothing before the bypass may load the settings")

        let priced = ConfigManagerAccess()
        ConfigManagerAccess.$recorder.withValue(priced) {
            _ = EvalCost.rates(provider: .gemini, model: "gemini-4-hydrogen")
            _ = EvalCost.rates(provider: .anthropic, model: "claude-sonnet-5-5")
            _ = EvalCost.rates(provider: .openai, model: "gpt-5", openAIBaseURL: "https://api.deepseek.com/v1")
        }
        #expect(priced.count == 0, "only an OpenAI price with no base URL given reads the settings")
        // The seam records: an OpenAI price with none given does read them.
        let openAI = ConfigManagerAccess()
        ConfigManagerAccess.$recorder.withValue(openAI) { _ = EvalCost.rates(provider: .openai, model: "gpt-5") }
        #expect(openAI.count == 1)
    }

    @Test("every real SecItem call in KeychainManager is preceded by the gate")
    func everyRealCallIsGated() throws {
        let url = PerfPaths.repoRoot().appendingPathComponent("Sources/IrisKit/KeychainManager.swift")
        let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: "\n")
        let calls = lines.indices.filter { lines[$0].range(of: #"\bSecItem(CopyMatching|Update|Add|Delete)\("#, options: .regularExpression) != nil }
        #expect(calls.count >= 8, "found \(calls.count) SecItem calls")
        for i in calls {
            #expect(i > 0 && lines[i - 1].contains("UnattendedKeychainGate.checkRealAccess()"), "line \(i + 1) is ungated: \(lines[i])")
        }
        // No other file calls the Keychain directly, so this one file is the whole surface.
        let dir = PerfPaths.repoRoot().appendingPathComponent("Sources/IrisKit")
        let others = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".swift") && $0 != "KeychainManager.swift" }
            .filter { (try? String(contentsOf: dir.appendingPathComponent($0), encoding: .utf8))?
                .range(of: #"\bSecItem(CopyMatching|Update|Add|Delete)\("#, options: .regularExpression) != nil }
        #expect(others.isEmpty, "other files call the Keychain directly: \(others)")
    }
}
