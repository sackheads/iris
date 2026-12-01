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

    /// #1461 for `--eval` (planner): the paid judge replay on work, `cloud:gemini/…` on ADC, read the real Keychain
    /// through `ConfigManager.shared` with no gate armed.
    @Test("an --eval run whose cloud model is Gemini on ADC declares no Keychain; a key, another provider or a local model doesn't")
    func evalDeclaresForGeminiOnADC() {
        func declares(_ args: [String]) -> Bool? {
            guard case .success(let command)? = EvalCLI.parse(["iris", "--eval"] + args) else { return nil }
            return EvalCLI.declaresNoKeychain(command)
        }
        let paid = ["--allow-paid", "--max-dollars", "1"]
        let hydrogen = "cloud:gemini/gemini-4-hydrogen"
        #expect(declares(["run", "vibecop.judge", "--model", hydrogen] + paid) == true, "work's judge replay")
        #expect(declares(["run", "vibecop.judge", "--model", hydrogen, "--estimate-only"]) == true)
        #expect(declares(["run", "injection.verdict", "--model", hydrogen] + paid) == true)
        #expect(declares(["run", "injection.verdict", "--model", hydrogen, "--estimate-only"]) == true)
        #expect(declares(["run", "injection.stack", "--stack", "1+3", "--tier3", hydrogen] + paid) == true)
        #expect(declares(["run", "vibecop.judge", "--model", hydrogen, "--gemini-auth", "key"] + paid) == false, "a key is a secret")
        #expect(declares(["run", "injection.verdict", "--model", hydrogen, "--gemini-auth", "key"] + paid) == false)
        #expect(declares(["run", "vibecop.judge", "--model", "cloud:anthropic/claude-sonnet-5-5"] + paid) == false)
        #expect(declares(["run", "injection.verdict", "--model", "cloud:openai/gpt-5"] + paid) == false)
        #expect(declares(["run", "vibecop.judge", "--model", "ollama:gemma4"]) == false, "local: nothing to declare for")
        #expect(declares(["table"]) == false)
        // The flag is Gemini's, and takes two words only.
        #expect(declares(["run", "vibecop.judge", "--model", "cloud:anthropic/claude-sonnet-5-5", "--gemini-auth", "adc"] + paid) == nil)
        #expect(declares(["run", "injection.verdict", "--model", hydrogen, "--gemini-auth", "token"] + paid) == nil)
        #expect(declares(["run", "injection.classifier", "--model", "onnx:x", "--gemini-auth", "adc"]) == nil)
    }

    @Test("--gemini-auth is carried to IrisMain: key for a Gemini key run, adc by default, nothing for another provider (dev-3)")
    func evalGeminiAuthIsCarried() {
        func auth(_ args: [String]) -> String?? {
            guard case .success(let command)? = EvalCLI.parse(["iris", "--eval"] + args) else { return .none }
            return .some(EvalCLI.geminiAuth(command))
        }
        let paid = ["--allow-paid", "--max-dollars", "1"]
        #expect(auth(["run", "vibecop.judge", "--model", "cloud:gemini/gemini-4-hydrogen", "--gemini-auth", "key"] + paid) == .some("key"))
        #expect(auth(["run", "injection.verdict", "--model", "cloud:gemini/gemini-4-hydrogen", "--gemini-auth", "key"] + paid) == .some("key"))
        #expect(auth(["run", "vibecop.judge", "--model", "cloud:gemini/gemini-4-hydrogen"] + paid) == .some("adc"))
        #expect(auth(["run", "vibecop.judge", "--model", "cloud:anthropic/claude-sonnet-5-5"] + paid) == .some(nil))
        #expect(auth(["run", "vibecop.judge", "--model", "ollama:gemma4"]) == .some(nil))
    }

    /// Parsing and deciding run before the bypass in `IrisMain`, so neither may load the settings: that's work's
    /// 12-hour hang, the Keychain read before anything could stop it.
    @Test("parsing an --eval cloud run and deciding to declare never resolve ConfigManager.shared")
    func evalPreBypassTouchesNoSettings() {
        let access = ConfigManagerAccess()
        ConfigManagerAccess.$recorder.withValue(access) {
            for args in [["run", "vibecop.judge", "--model", "cloud:gemini/gemini-4-hydrogen", "--allow-paid", "--max-dollars", "1"],
                         ["run", "injection.verdict", "--model", "cloud:gemini/gemini-4-hydrogen", "--thinking-level", "medium", "--estimate-only"],
                         ["run", "injection.stack", "--stack", "1+3", "--tier3", "cloud:gemini/gemini-4-hydrogen", "--allow-paid", "--max-dollars", "1"]] {
                if case .success(let command)? = EvalCLI.parse(["iris", "--eval"] + args) { _ = EvalCLI.declaresNoKeychain(command) }
            }
        }
        #expect(access.count == 0, "nothing before the bypass may load the settings")
    }

    @Test("IrisMain arms the gate, the bypass and volatile settings for such an eval before it runs, and only then")
    func irisMainArmsTheEvalGate() throws {
        let main = try String(contentsOf: PerfPaths.repoRoot().appendingPathComponent("Sources/IrisKit/IrisMain.swift"), encoding: .utf8)
        let decide = try #require(main.range(of: "if EvalCLI.declaresNoKeychain(command) {"))
        let execute = try #require(main.range(of: "await EvalCLI.execute(command)"))
        let block = String(main[decide.upperBound..<execute.lowerBound])
        for step in ["UnattendedKeychainGate.declareNoKeychain()", "KeychainManager.requestHeadlessBypass()",
                     "IrisDefaults.useVolatileCopyOfStandard()", "GeminiAuthMode.adc.rawValue"] {
            #expect(block.contains(step), "\(step) before the run")
        }
        // A key run sets the key mode, on volatile settings, so `--gemini-auth key` isn't parsed and dropped (dev-3).
        let keyRun = try #require(main.range(of: "} else if EvalCLI.geminiAuth(command) == \"key\" {"))
        let keyBlock = String(main[keyRun.upperBound..<execute.lowerBound])
        #expect(keyBlock.contains("IrisDefaults.useVolatileCopyOfStandard()") && keyBlock.contains("GeminiAuthMode.apiKey.rawValue"))
        // And never the bypass or the gate: under the bypass the key reads back empty and the run fails, and the gate
        // would stop the one Keychain read a key run exists to make (dev-3).
        #expect(!keyBlock.contains("requestHeadlessBypass") && !keyBlock.contains("declareNoKeychain"))
        // The bypass before the first use of the settings, which would otherwise build the real Keychain manager.
        let bypass = try #require(block.range(of: "requestHeadlessBypass"))
        let settings = try #require(block.range(of: "ConfigManager.shared"))
        #expect(bypass.lowerBound < settings.lowerBound)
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
