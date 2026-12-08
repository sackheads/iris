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
        #expect(UnattendedKeychainGate.message == "this run would read the Keychain; pass --gemini-auth adc (Gemini) or --anthropic-auth vertex (Anthropic, --eval) or run attended")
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
        // #1637: the judge on the shipped Vibecop model, a llama.cpp file, needs no secret and declares none.
        #expect(declares(["run", "vibecop.judge", "--model", "llamacpp:/m/gemma-4-E2B-it-Q4_K_M.gguf"]) == true)
        #expect(declares(["run", "injection.verdict", "--model", "llamacpp:/m/gemma-4-E2B-it-Q4_K_M.gguf"]) == false, "only the judge's arm")
        #expect(declares(["table"]) == false)
        // The flag is Gemini's, and takes two words only.
        #expect(declares(["run", "vibecop.judge", "--model", "cloud:anthropic/claude-sonnet-5-5", "--gemini-auth", "adc"] + paid) == nil)
        #expect(declares(["run", "injection.verdict", "--model", hydrogen, "--gemini-auth", "token"] + paid) == nil)
        #expect(declares(["run", "injection.classifier", "--model", "onnx:x", "--gemini-auth", "adc"]) == nil)
    }

    /// #1591, for #823's Claude arm: Anthropic on Vertex AI needs no secret, but only the command line may say so.
    @Test("an --eval Anthropic run declares no Keychain with --anthropic-auth vertex, and only with it")
    func evalDeclaresForAnthropicOnVertex() {
        func provider(_ args: [String]) -> LLMProvider?? {
            guard case .success(let command)? = EvalCLI.parse(["iris", "--eval"] + args) else { return .none }
            #expect(EvalCLI.declaresNoKeychain(command) == (EvalCLI.keylessProvider(command) != nil))
            return .some(EvalCLI.keylessProvider(command))
        }
        let paid = ["--allow-paid", "--max-dollars", "1"]
        let sonnet = "cloud:anthropic/claude-sonnet-5-5"
        let vertex = ["--anthropic-auth", "vertex"]
        #expect(provider(["run", "vibecop.judge", "--model", sonnet] + vertex + paid) == .some(.anthropic))
        #expect(provider(["run", "vibecop.judge", "--model", sonnet, "--estimate-only"] + vertex) == .some(.anthropic))
        #expect(provider(["run", "injection.verdict", "--model", sonnet] + vertex + paid) == .some(.anthropic))
        #expect(provider(["run", "injection.verdict", "--model", sonnet, "--estimate-only"] + vertex) == .some(.anthropic))
        #expect(provider(["run", "injection.stack", "--stack", "1+3", "--tier3", sonnet] + vertex + paid) == .some(.anthropic))
        // Without the flag an Anthropic run reads the home's key, whatever the home's auth mode: never inferred.
        #expect(provider(["run", "vibecop.judge", "--model", sonnet] + paid) == .some(nil))
        #expect(provider(["run", "injection.verdict", "--model", sonnet] + paid) == .some(nil))
        #expect(provider(["run", "injection.stack", "--stack", "1+3", "--tier3", sonnet] + paid) == .some(nil))
        // Gemini is unchanged.
        #expect(provider(["run", "vibecop.judge", "--model", "cloud:gemini/gemini-4-hydrogen"] + paid) == .some(.gemini))
        // The flag is Anthropic's, takes "vertex" only, and only on the tasks that take a cloud model.
        #expect(provider(["run", "vibecop.judge", "--model", "cloud:gemini/gemini-4-hydrogen"] + vertex + paid) == .none)
        #expect(provider(["run", "injection.verdict", "--model", "cloud:openai/gpt-5"] + vertex + paid) == .none)
        #expect(provider(["run", "vibecop.judge", "--model", "ollama:gemma4"] + vertex) == .none)
        #expect(provider(["run", "vibecop.judge", "--model", sonnet, "--anthropic-auth", "key"] + paid) == .none)
        #expect(provider(["run", "injection.verdict", "--model", sonnet, "--anthropic-auth", "adc"] + paid) == .none)
        #expect(provider(["run", "injection.classifier", "--model", "onnx:x", "--anthropic-auth", "vertex"]) == .none)
    }

    @Test("a keyless Anthropic run refuses before any call without a valid Vertex project or location")
    func vertexPreflight() {
        #expect(EvalCLI.vertexProblem(project: "my-project-1", location: "us-east5") == nil)
        #expect(EvalCLI.vertexProblem(project: " my-project-1 ", location: "global") == nil)
        #expect(EvalCLI.vertexProblem(project: "", location: "global")?.contains("needs a Vertex AI project") == true)
        #expect(EvalCLI.vertexProblem(project: "   ", location: "global")?.contains("needs a Vertex AI project") == true)
        #expect(EvalCLI.vertexProblem(project: "Not_A_Project", location: "global")?.contains("not a valid project id") == true)
        #expect(EvalCLI.vertexProblem(project: "my-project-1", location: "us-east5/../x")?.contains("location") == true)
        // An estimate makes no call, so IrisMain skips the project check for it (dev-3's #1596 review).
        func estimate(_ args: [String]) -> Bool? {
            guard case .success(let command)? = EvalCLI.parse(["iris", "--eval"] + args) else { return nil }
            return EvalCLI.isEstimate(command)
        }
        let sonnet = "cloud:anthropic/claude-sonnet-5-5"
        #expect(estimate(["run", "vibecop.judge", "--model", sonnet, "--anthropic-auth", "vertex", "--estimate-only"]) == true)
        #expect(estimate(["run", "injection.verdict", "--model", sonnet, "--anthropic-auth", "vertex", "--estimate-only"]) == true)
        #expect(estimate(["run", "vibecop.judge", "--model", sonnet, "--anthropic-auth", "vertex", "--allow-paid", "--max-dollars", "1"]) == false)
        #expect(estimate(["run", "injection.verdict", "--model", sonnet, "--anthropic-auth", "vertex", "--allow-paid", "--max-dollars", "1"]) == false)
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
                         ["run", "injection.stack", "--stack", "1+3", "--tier3", "cloud:gemini/gemini-4-hydrogen", "--allow-paid", "--max-dollars", "1"],
                         ["run", "vibecop.judge", "--model", "cloud:anthropic/claude-sonnet-5-5", "--anthropic-auth", "vertex", "--allow-paid", "--max-dollars", "1"],
                         ["run", "injection.verdict", "--model", "cloud:anthropic/claude-sonnet-5-5", "--estimate-only"]] {
                if case .success(let command)? = EvalCLI.parse(["iris", "--eval"] + args) {
                    _ = EvalCLI.declaresNoKeychain(command); _ = EvalCLI.keylessProvider(command)
                }
            }
        }
        #expect(access.count == 0, "nothing before the bypass may load the settings")
    }

    @Test("IrisMain arms the gate, the bypass and volatile settings for such an eval before it runs, and only then")
    func irisMainArmsTheEvalGate() throws {
        let main = try String(contentsOf: PerfPaths.repoRoot().appendingPathComponent("Sources/IrisKit/IrisMain.swift"), encoding: .utf8)
        let decide = try #require(main.range(of: "if let provider = EvalCLI.keylessProvider(command) {"))
        let execute = try #require(main.range(of: "await EvalCLI.execute(command)"))
        let block = String(main[decide.upperBound..<execute.lowerBound])
        for step in ["UnattendedKeychainGate.declareNoKeychain()", "KeychainManager.requestHeadlessBypass()",
                     "IrisDefaults.useVolatileCopyOfStandard()", "GeminiAuthMode.adc.rawValue"] {
            #expect(block.contains(step), "\(step) before the run")
        }
        // #1637: a llama.cpp judge run arms the same three, in its own branch, before the run.
        let local = try #require(main.range(of: "} else if EvalCLI.isLocalJudge(command) {"))
        let localEnd = try #require(main.range(of: "} else if EvalCLI.geminiAuth(command) == \"key\" {"))
        let localBlock = String(main[local.upperBound..<localEnd.lowerBound])
        for step in ["UnattendedKeychainGate.declareNoKeychain()", "KeychainManager.requestHeadlessBypass()", "IrisDefaults.useVolatileCopyOfStandard()"] {
            #expect(localBlock.contains(step), "\(step) for a local judge run")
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
        // #1591: the Anthropic arm sets Vertex mode on the volatile copy and refuses (78) without a valid project, before the run.
        let anthropic = try #require(block.range(of: "if provider == .anthropic {"))
        let rest = String(block[anthropic.upperBound...])
        for step in ["AnthropicAuthMode.vertex.rawValue", "!EvalCLI.isEstimate(command)", "EvalCLI.vertexProblem(", "exit(78)"] {
            #expect(rest.contains(step), "\(step) in the Anthropic arm")
        }
        #expect(block.range(of: "IrisDefaults.useVolatileCopyOfStandard()")!.lowerBound < anthropic.lowerBound, "Vertex mode is never saved")
    }

    /// #1591, planner: the product's own launch must load its secrets exactly as before. The skip is the eval's flag,
    /// never the home's Anthropic auth mode, so nothing outside the eval's keyless arm sets Vertex mode or turns the
    /// bypass on, and the app's branch does neither.
    @Test("the app launch still loads its secrets: no bypass or Vertex mode outside the headless arms that declare")
    func appPathStillLoadsSecrets() throws {
        let main = try String(contentsOf: PerfPaths.repoRoot().appendingPathComponent("Sources/IrisKit/IrisMain.swift"), encoding: .utf8)
        let app = try #require(main.range(of: "ProcessRole.set(.app)"))
        let appBranch = String(main[app.lowerBound...])
        for setting in ["requestHeadlessBypass", "useVolatileCopyOfStandard", "declareNoKeychain", "anthropicAuthMode"] {
            #expect(!appBranch.contains(setting), "the app's launch must not \(setting)")
        }
        // The only place IrisMain sets Anthropic's auth mode is the eval's keyless arm.
        #expect(main.components(separatedBy: "anthropicAuthMode =").count == 2)
        let decide = try #require(main.range(of: "if let provider = EvalCLI.keylessProvider(command) {"))
        let set = try #require(main.range(of: "anthropicAuthMode ="))
        let execute = try #require(main.range(of: "await EvalCLI.execute(command)"))
        #expect(decide.upperBound < set.lowerBound && set.lowerBound < execute.lowerBound)
        // And with no command-line flag, an Anthropic eval doesn't declare (see evalDeclaresForAnthropicOnVertex),
        // so ConfigManager's init reads the Keychain for it as for the app.
        guard case .success(let command)? = EvalCLI.parse(["iris", "--eval", "run", "vibecop.judge", "--model",
                                                          "cloud:anthropic/claude-sonnet-5-5", "--estimate-only"]) else {
            Issue.record("parse"); return
        }
        #expect(EvalCLI.keylessProvider(command) == nil)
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
