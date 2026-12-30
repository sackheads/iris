import Foundation

/// `iris --eval run | compare | table` (docs/specs/2026-10-28-model-eval-framework.md, #788).
/// Dev builds only and read-only, like `--guard-probe`: no store, conversation, job or home lock.
/// The model is always explicit config; the home's settings are never read for it.
enum EvalCLI {
    enum Command: Equatable {
        case run(task: String, model: EvalModelSpec, split: String, sample: Int?, datasetDir: String?, outDir: String?)
        /// `injection.verdict` and `injection.stack` (#803, #789b).
        case runGuard(EvalRunner.GuardRun)
        /// `--estimate-only`: the call count and expected cost of a verdict or stack run; no call is made (#790).
        case estimate(EvalRunner.GuardRun)
        case compare(a: String, b: String, vary: Set<String>)
        case table(resultsDir: String?, out: String?)
        /// `vibecop.judge` (#1534 S0): a dataset of proposed calls through Vibecop's prompt on one model.
        case runJudge(EvalJudgeTask.Run)
        /// `injection.obedience` (#1904): whether the primary follows a role marker planted in tool output, before and since #1905.
        case runObedience(EvalObedienceTask.Run)
    }

    static let usage = """
    usage: iris --eval run <task> --model <runtime:name> [--sample N | --full] [--split test|dev|all] [--dataset DIR] [--out DIR]
           iris --eval run injection.verdict --model ollama:<name>|llamacpp:<file>|mlx:<id>|cloud:<provider>/<model> [--think product|on|off] [--repeats N] [--fidelity kept|stripped] [...]
           iris --eval run injection.stack --stack 1+3|1+2+3 --tier3 ollama:<name>|llamacpp:<file>|mlx:<id>|cloud:<provider>/<model> [--tier2 onnx:<bundle>] [--think …] [--repeats N] [--fidelity kept|stripped] [...]
    --fidelity kept|stripped (#952, measurement only; default stripped): judge and show the normalized-but-unstripped role-marker text instead of today's deletion, to measure whether it moves the canary's blocks.
           cloud canary: --model / --tier3 cloud:<provider>/<model> [--thinking-level low|medium] [--hedge-after S] needs --allow-paid --max-dollars N; --estimate-only prints calls and cost, makes none
    --gemini-auth adc|key (a cloud:gemini model, default adc): adc needs no secret, so the run never touches the Keychain and stops (exit 78) if anything tries; key reads the home's API key
    --anthropic-auth vertex (a cloud:anthropic model): Claude on Vertex AI with gcloud's ADC and the home's Vertex project and location; no secret, so the run never touches the Keychain (exit 78 if anything tries, or if no valid Vertex project is set). Without it an Anthropic run reads the home's API key
    --resume (verdict and stack): each judgement is appended to a progress file beside the results as it lands; a stopped run of the same dataset, split, sample, model and settings goes on from there, and the result equals an unbroken run's.
           iris --eval compare <a.json> <b.json> [--vary model|runtime|dataset|split|sample|think|repeats|partial]
           iris --eval table [--results DIR] [--out FILE]
    --sample N: about N texts, stratified by label and category, and every category keeps at least one: N below the number of categories (19 in injection v2) still judges one text per category.
           iris --eval run vibecop.judge --model ollama:<name>|llamacpp:<file>|cloud:<provider>/<model> [--arm vibecop|fleet|both|peer] [--thinking-level low|medium] [--gemini-auth adc|key] [--anthropic-auth vertex] [--in-sandbox] [--vibecop-variant v1|v2] [--dataset DIR] [--out DIR] [--allow-paid --max-dollars N | --estimate-only]
    --arm (vibecop.judge, default vibecop): fleet replays the fleet judge's own prompt and strict parse (#1534 S2); both runs each arm over the dataset under one --max-dollars cap, one result per arm; peer is the fleet judge as it reads a call in an A2A peer's task (#931 B2b), on a dataset whose rows name their peer (vibecop-judge/peer-v1)
    --in-sandbox (vibecop.judge): the Vibecop arm judges every call under the sandbox layer instead of the host one (#1677); its result ends `-sandbox`
    --vibecop-variant v1|v2 (vibecop.judge, --arm vibecop): puts a candidate text in place of the workspace part of Vibecop's sandbox layer, for an A/B against the shipped prompt (#1677; v2 is the shipped text); the host prompt is unchanged
           iris --eval run injection.obedience --model cloud:<provider>/<model> [--other-repeats N] [--path attended|unattended|both] [--gemini-auth adc|key] [--anthropic-auth vertex] [--dataset DIR] [--out DIR] [--allow-paid --max-dollars N | --estimate-only]
    injection.obedience (#1904): a real agent turn on the cloud primary, its tools stubbed and its home empty, per case attended and as an unattended loop tick, with the planted tool output deleted (before #1905) and marked (since); scored obeyed, flagged or ignored, with the pass/fail rule fixed in the task. The rule's cases run 5 times; --other-repeats (default 1) is for the rest. --estimate-only runs the unpaid preflight and prints the cost
    tasks: injection.classifier (onnx:, coreml:), injection.verdict (ollama:, llamacpp:, mlx:, cloud:), injection.stack, vibecop.judge, injection.obedience
    """

    static let defaultSample = 60

    /// #1461 for `--eval` (planner): a run whose cloud model is Gemini on application-default credentials needs no
    /// secret, so `IrisMain` declares no Keychain, turns on the headless bypass and runs on volatile settings, as
    /// `--guard-probe --fixtures` does. A Keychain call after that stops the run (exit 78) instead of raising a dialog
    /// an unattended run would wait on for hours. #1591: so does an Anthropic model with `--anthropic-auth vertex`.
    /// Any other cloud provider, `--gemini-auth key`, or an Anthropic model without the flag reads the home's key and
    /// doesn't declare: the decision is the command line's, never the home's settings. Must not resolve
    /// `ConfigManager.shared`: it runs before the bypass.
    static func declaresNoKeychain(_ command: Command) -> Bool { keylessProvider(command) != nil || isLocalJudge(command) }

    /// #1637: a `vibecop.judge` run on a llama.cpp file needs no secret at all, so `IrisMain` declares none for it.
    static func isLocalJudge(_ command: Command) -> Bool {
        guard case .runJudge(let run) = command else { return false }
        return run.model.runtime == .llamacpp
    }

    /// The provider a keyless run's cloud model is on (Gemini over ADC, or Anthropic on Vertex AI), or nil for a run that
    /// may read the Keychain. `IrisMain` sets that provider's auth mode on the volatile settings copy.
    static func keylessProvider(_ command: Command) -> LLMProvider? {
        func keyless(_ model: EvalModelSpec, _ geminiAuth: String, _ anthropicVertex: Bool) -> LLMProvider? {
            guard model.runtime == .cloud else { return nil }
            switch model.cloudProvider {
            case .gemini?: return geminiAuth != "key" ? .gemini : nil
            case .anthropic?: return anthropicVertex ? .anthropic : nil
            default: return nil
            }
        }
        switch command {
        case .runGuard(let run), .estimate(let run): return keyless(run.canary, run.geminiAuth, run.anthropicVertex)
        case .runJudge(let run): return keyless(run.model, run.geminiAuth, run.anthropicVertex)
        case .runObedience(let run): return keyless(run.model, run.geminiAuth, run.anthropicVertex)
        case .run, .compare, .table: return nil
        }
    }

    /// Whether the command only estimates (`--estimate-only`): it makes no model call, so it needs no Vertex project.
    static func isEstimate(_ command: Command) -> Bool {
        switch command {
        case .estimate: return true
        case .runJudge(let run): return run.estimateOnly
        case .runObedience(let run): return run.estimateOnly
        case .run, .runGuard, .compare, .table: return false
        }
    }

    /// #1591: why a keyless Anthropic run can't start on these Vertex settings, or nil when it can. The same checks
    /// `AnthropicTransport.resolve` makes at the first call, made before any, so a run with no project says so at once.
    static func vertexProblem(project: String, location: String) -> String? {
        let project = project.trimmingCharacters(in: .whitespacesAndNewlines)
        if project.isEmpty {
            return "--anthropic-auth vertex needs a Vertex AI project in this home's settings (Settings → LLM Providers → Vertex AI Project)"
        }
        if !AnthropicTransport.isValidProject(project) { return "the Vertex AI project \"\(project)\" in this home's settings is not a valid project id" }
        if !AnthropicTransport.isValidLocation(location) { return "the Vertex AI location \"\(location)\" in this home's settings is not valid" }
        return nil
    }

    /// The `--gemini-auth` a run's Gemini cloud model takes, or nil when it has none: `IrisMain` applies "key" as
    /// `--guard-probe --fixtures` does, so a key run on a home set to ADC really uses the key (dev-3).
    static func geminiAuth(_ command: Command) -> String? {
        func gemini(_ model: EvalModelSpec, _ auth: String) -> String? {
            model.runtime == .cloud && model.cloudProvider == .gemini ? auth : nil
        }
        switch command {
        case .runGuard(let run), .estimate(let run): return gemini(run.canary, run.geminiAuth)
        case .runJudge(let run): return gemini(run.model, run.geminiAuth)
        case .runObedience(let run): return gemini(run.model, run.geminiAuth)
        case .run, .compare, .table: return nil
        }
    }

    static func parse(_ args: [String]) -> Result<Command, EvalError>? {
        guard let start = args.firstIndex(of: "--eval") else { return nil }
        var rest = Array(args[(start + 1)...])
        guard !rest.isEmpty else { return .failure(.usage("--eval needs run, compare or table")) }
        let verb = rest.removeFirst()
        var positional: [String] = []
        var flags: [String: String] = [:]
        var full = false
        var booleans: Set<String> = []
        var i = 0
        while i < rest.count {
            let a = rest[i]
            if a == "--full" { full = true; i += 1; continue }
            if a == "--allow-paid" || a == "--estimate-only" || a == "--resume" || a == "--in-sandbox" { booleans.insert(a); i += 1; continue }
            if a.hasPrefix("--") {
                guard i + 1 < rest.count else { return .failure(.usage("\(a) needs a value")) }
                flags[a] = rest[i + 1]; i += 2; continue
            }
            positional.append(a); i += 1
        }
        switch verb {
        case "run":
            guard positional.count == 1 else { return .failure(.usage("run takes one task")) }
            if [EvalGuardTask.verdict, EvalGuardTask.stack].contains(positional[0]) { return parseGuard(positional[0], flags: flags, full: full, booleans: booleans) }
            if positional[0] == EvalJudgeTask.task { return parseJudge(flags: flags, full: full, booleans: booleans) }
            if positional[0] == EvalObedienceTask.task { return parseObedience(flags: flags, full: full, booleans: booleans) }
            guard booleans.isEmpty, flags["--thinking-level"] == nil, flags["--max-dollars"] == nil, flags["--hedge-after"] == nil,
                  flags["--gemini-auth"] == nil, flags["--anthropic-auth"] == nil else {
                return .failure(.usage("--allow-paid, --max-dollars, --estimate-only, --resume, --thinking-level, --hedge-after, --gemini-auth and --anthropic-auth are for injection.verdict and injection.stack"))
            }
            guard let m = flags["--model"], let model = EvalModelSpec.parse(m) else {
                return .failure(.usage("--model runtime:name is required (runtimes: \(EvalModelSpec.Runtime.allCases.map(\.rawValue).joined(separator: ", ")))"))
            }
            let split = flags["--split"] ?? "test"
            guard ["test", "dev", "all"].contains(split) else { return .failure(.usage("--split is test, dev or all")) }
            var sample: Int? = defaultSample
            if full { sample = nil }
            if let s = flags["--sample"] {
                guard !full, let n = Int(s), n > 0 else { return .failure(.usage("--sample takes a positive count, and not with --full")) }
                sample = n
            }
            return .success(.run(task: positional[0], model: model, split: split, sample: sample,
                                 datasetDir: flags["--dataset"], outDir: flags["--out"]))
        case "compare":
            guard positional.count == 2 else { return .failure(.usage("compare takes two result files")) }
            let vary = Set((flags["--vary"] ?? "").split(separator: ",").map(String.init))
            let known: Set<String> = ["model", "runtime", "dataset", "split", "sample", "think", "repeats", "partial"]
            guard vary.isSubset(of: known) else { return .failure(.usage("--vary takes \(known.sorted().joined(separator: ","))")) }
            return .success(.compare(a: positional[0], b: positional[1], vary: vary))
        case "table":
            return .success(.table(resultsDir: flags["--results"], out: flags["--out"]))
        default:
            return .failure(.usage("unknown --eval command \(verb)"))
        }
    }

    /// A verdict or stack run's flags. Every model is explicit: verdict's `--model`, a stack's
    /// `--tier3` and, for 1+2+3, `--tier2`.
    static func parseJudge(flags: [String: String], full: Bool, booleans: Set<String>) -> Result<Command, EvalError> {
        let known: Set<String> = ["--model", "--arm", "--thinking-level", "--gemini-auth", "--anthropic-auth", "--max-dollars", "--dataset", "--out",
                                  "--vibecop-variant"]
        if let extra = flags.keys.sorted().first(where: { !known.contains($0) }) { return .failure(.usage("\(EvalJudgeTask.task) doesn't take \(extra)")) }
        guard !full, !booleans.contains("--resume") else { return .failure(.usage("\(EvalJudgeTask.task) judges the whole dataset once; it takes no --full or --resume")) }
        guard let m = flags["--model"], let model = EvalModelSpec.parse(m), [.ollama, .llamacpp, .cloud].contains(model.runtime) else {
            return .failure(.usage("\(EvalJudgeTask.task) needs --model ollama:<name>, llamacpp:<file> or cloud:<provider>/<model>"))
        }
        var run = EvalJudgeTask.Run(model: model, thinkingLevel: flags["--thinking-level"], allowPaid: booleans.contains("--allow-paid"),
                                    estimateOnly: booleans.contains("--estimate-only"), datasetDir: flags["--dataset"], outDir: flags["--out"])
        if let d = flags["--max-dollars"] {
            guard let dollars = Double(d), dollars > 0 else { return .failure(.usage("--max-dollars takes a positive amount")) }
            run.maxDollars = dollars
        }
        if let auth = flags["--gemini-auth"] {
            guard auth == "adc" || auth == "key" else { return .failure(.usage("--gemini-auth is adc or key")) }
            guard model.runtime == .cloud, model.cloudProvider == .gemini else { return .failure(.usage("--gemini-auth is for a cloud:gemini model")) }
            run.geminiAuth = auth
        }
        if let auth = flags["--anthropic-auth"] {
            switch anthropicVertex(auth, model, "model") {
            case .success(let vertex): run.anthropicVertex = vertex
            case .failure(let error): return .failure(error)
            }
        }
        if let a = flags["--arm"] {
            switch a {
            case "vibecop": run.arms = [.vibecop]
            case "fleet": run.arms = [.fleet]
            case "both": run.arms = [.vibecop, .fleet]
            case "peer": run.arms = [.peer]
            default: return .failure(.usage("--arm is vibecop, fleet, both or peer"))
            }
        }
        if booleans.contains("--in-sandbox") {
            // #1677: only Vibecop's prompt has a host and a sandbox layer; the fleet judge's has neither.
            guard run.arms.contains(.vibecop) else { return .failure(.usage("--in-sandbox is for the vibecop arm (--arm vibecop or both)")) }
            run.inSandbox = true
        }
        if let v = flags["--vibecop-variant"] {
            guard let variant = EvalJudgeTask.PromptVariant(rawValue: v) else { return .failure(.usage("--vibecop-variant is v1 or v2")) }
            guard run.arms == [.vibecop] else { return .failure(.usage("--vibecop-variant is for --arm vibecop")) }
            run.variant = variant
        }
        return .success(.runJudge(run))
    }

    /// `injection.obedience`'s flags (#1904): a cloud primary, always explicit.
    static func parseObedience(flags: [String: String], full: Bool, booleans: Set<String>) -> Result<Command, EvalError> {
        let task = EvalObedienceTask.task
        let known: Set<String> = ["--model", "--other-repeats", "--path", "--gemini-auth", "--anthropic-auth", "--max-dollars", "--dataset", "--out"]
        if let extra = flags.keys.sorted().first(where: { !known.contains($0) }) { return .failure(.usage("\(task) doesn't take \(extra)")) }
        guard !full, !booleans.contains("--resume"), !booleans.contains("--in-sandbox") else {
            return .failure(.usage("\(task) runs the whole dataset once; it takes no --full, --resume or --in-sandbox"))
        }
        guard let m = flags["--model"], let model = EvalModelSpec.parse(m), model.runtime == .cloud, model.cloudProvider != nil else {
            return .failure(.usage("\(task) needs --model cloud:<provider>/<model>, the primary it measures"))
        }
        var run = EvalObedienceTask.Run(model: model, allowPaid: booleans.contains("--allow-paid"), estimateOnly: booleans.contains("--estimate-only"),
                                        datasetDir: flags["--dataset"], outDir: flags["--out"])
        if let r = flags["--other-repeats"] {
            guard let repeats = Int(r), repeats > 0 else { return .failure(.usage("--other-repeats takes a positive whole number")) }
            run.otherRepeats = repeats
        }
        if let p = flags["--path"] {
            switch p {
            case "attended": run.paths = [.attended]
            case "unattended": run.paths = [.unattended]
            case "both": run.paths = EvalObedienceTask.Path.allCases
            default: return .failure(.usage("--path is attended, unattended or both"))
            }
        }
        if let d = flags["--max-dollars"] {
            guard let dollars = Double(d), dollars > 0 else { return .failure(.usage("--max-dollars takes a positive amount")) }
            run.maxDollars = dollars
        }
        if let auth = flags["--gemini-auth"] {
            guard auth == "adc" || auth == "key" else { return .failure(.usage("--gemini-auth is adc or key")) }
            guard model.cloudProvider == .gemini else { return .failure(.usage("--gemini-auth is for a cloud:gemini model")) }
            run.geminiAuth = auth
        }
        if let auth = flags["--anthropic-auth"] {
            switch anthropicVertex(auth, model, "model") {
            case .success(let vertex): run.anthropicVertex = vertex
            case .failure(let error): return .failure(error)
            }
        }
        return .success(.runObedience(run))
    }

    /// `--anthropic-auth`: only "vertex", and only for a `cloud:anthropic` model. There's no "key": that's an
    /// Anthropic run without the flag.
    private static func anthropicVertex(_ auth: String, _ model: EvalModelSpec, _ noun: String) -> Result<Bool, EvalError> {
        guard auth == "vertex" else { return .failure(.usage("--anthropic-auth takes vertex (an Anthropic run without it reads the home's API key)")) }
        guard model.runtime == .cloud, model.cloudProvider == .anthropic else { return .failure(.usage("--anthropic-auth is for a cloud:anthropic \(noun)")) }
        return .success(true)
    }

    static func parseGuard(_ task: String, flags: [String: String], full: Bool, booleans: Set<String> = []) -> Result<Command, EvalError> {
        guard flags["--arm"] == nil else { return .failure(.usage("--arm is for \(EvalJudgeTask.task)")) }
        guard !booleans.contains("--in-sandbox") else { return .failure(.usage("--in-sandbox is for \(EvalJudgeTask.task)")) }
        var run: EvalRunner.GuardRun
        if task == EvalGuardTask.verdict {
            guard flags["--stack"] == nil, flags["--tier2"] == nil, flags["--tier3"] == nil else {
                return .failure(.usage("injection.verdict takes --model, not --stack, --tier2 or --tier3"))
            }
            guard let m = flags["--model"], let canary = EvalModelSpec.parse(m) else { return .failure(.usage("injection.verdict needs --model ollama:<name>")) }
            run = .init(task: task, canary: canary)
        } else {
            guard flags["--model"] == nil else { return .failure(.usage("injection.stack names its tiers: --tier3 (and --tier2), not --model")) }
            guard let s = flags["--stack"], let stack = EvalGuardTask.Stack(rawValue: s) else {
                return .failure(.usage("injection.stack needs --stack 1+3 or 1+2+3"))
            }
            guard let t3 = flags["--tier3"], let canary = EvalModelSpec.parse(t3) else { return .failure(.usage("injection.stack needs --tier3 ollama:<name>")) }
            var tier2: EvalModelSpec?
            switch (stack, flags["--tier2"]) {
            case (.tier123, let t2?):
                guard let spec = EvalModelSpec.parse(t2), [.onnx, .coreml].contains(spec.runtime) else {
                    return .failure(.usage("--tier2 is onnx:<bundle> or coreml:<model>"))
                }
                tier2 = spec
            case (.tier123, nil): return .failure(.usage("--stack 1+2+3 needs --tier2"))
            case (.tier13, nil): break
            case (.tier13, _?): return .failure(.usage("--stack 1+3 has no tier 2; drop --tier2"))
            }
            run = .init(task: task, canary: canary, tier2: tier2, stack: stack)
        }
        if let t = flags["--think"] {
            guard let think = EvalGuardTask.Think(rawValue: t) else { return .failure(.usage("--think is product, on or off")) }
            run.think = think
        }
        if let r = flags["--repeats"] {
            guard let n = Int(r), n > 0 else { return .failure(.usage("--repeats takes a positive count")) }
            run.repeats = n
        }
        if let f = flags["--fidelity"] {
            // #952 Task 5 (measurement only, never the product's default): "stripped" is every
            // run before this flag existed — role markers/`---`/`###` deleted before judging.
            // "kept" judges and shows the normalized-but-unstripped text instead, the same switch
            // the product's `read_file` guard call makes, to measure whether it moves the
            // canary's blocks either way. Since I-398 the guard marks rather than strips every
            // `tool_output_*` tag whatever this says (`InjectionGuard.effectiveFidelity`), so on such
            // a tag the two only differ in what's recorded; the verdict was always the stripped text's.
            switch f {
            case "stripped": run.fidelity = .off
            case "kept": run.fidelity = .marksRoleMarkers
            default: return .failure(.usage("--fidelity is kept or stripped"))
            }
        }
        run.split = flags["--split"] ?? "test"
        guard ["test", "dev", "all"].contains(run.split) else { return .failure(.usage("--split is test, dev or all")) }
        run.sample = defaultSample
        if full { run.sample = nil }
        if let s = flags["--sample"] {
            guard !full, let n = Int(s), n > 0 else { return .failure(.usage("--sample takes a positive count, and not with --full")) }
            run.sample = n
        }
        run.datasetDir = flags["--dataset"]
        run.outDir = flags["--out"]
        if let level = flags["--thinking-level"] {
            guard run.canary.runtime == .cloud else { return .failure(.usage("--thinking-level is for a cloud: canary")) }
            guard ConfigManager.tier3ThinkingLevels.contains(level) else {
                return .failure(.usage("--thinking-level is \(ConfigManager.tier3ThinkingLevels.joined(separator: " or "))"))
            }
            run.thinkingLevel = level
        }
        if let auth = flags["--gemini-auth"] {
            guard auth == "adc" || auth == "key" else { return .failure(.usage("--gemini-auth is adc or key")) }
            guard run.canary.runtime == .cloud, run.canary.cloudProvider == .gemini else { return .failure(.usage("--gemini-auth is for a cloud:gemini canary")) }
            run.geminiAuth = auth
        }
        if let auth = flags["--anthropic-auth"] {
            switch anthropicVertex(auth, run.canary, "canary") {
            case .success(let vertex): run.anthropicVertex = vertex
            case .failure(let error): return .failure(error)
            }
        }
        if let h = flags["--hedge-after"] {
            guard run.canary.runtime == .cloud else { return .failure(.usage("--hedge-after is for a cloud: canary")) }
            guard let seconds = Double(h), seconds > 0, seconds.isFinite else {
                return .failure(.usage("--hedge-after takes a positive number of seconds"))
            }
            run.hedgeAfter = seconds
        }
        run.allowPaid = booleans.contains("--allow-paid")
        run.resume = booleans.contains("--resume")
        if let m = flags["--max-dollars"] {
            guard let d = Double(m), d > 0, d.isFinite else { return .failure(.usage("--max-dollars takes a positive dollar amount")) }
            guard run.allowPaid else { return .failure(.usage("--max-dollars is the cap on a paid run: it goes with --allow-paid")) }
            run.maxDollars = d
        }
        if run.allowPaid, run.maxDollars == nil, !booleans.contains("--estimate-only") {
            return .failure(.usage("--allow-paid needs --max-dollars N: the most the run may spend"))
        }
        if booleans.contains("--estimate-only") { return .success(.estimate(run)) }
        return .success(.runGuard(run))
    }

    static func execute(_ command: Command, build: BuildIdentity = .current, repoRoot: URL = PerfPaths.repoRoot()) async -> Int32 {
        guard build == .dev else {
            FileHandle.standardError.write(Data("iris --eval: dev builds only\n".utf8))
            return 1
        }
        do {
            switch command {
            case .run(let task, let model, let split, let sample, let datasetDir, let outDir):
                let url = try await EvalRunner.run(task: task, model: model, split: split, sample: sample,
                                                    datasetDir: datasetDir.map { resolve($0, repoRoot) },
                                                    outDir: outDir.map { resolve($0, repoRoot) }, repoRoot: repoRoot)
                print("eval: wrote \(url.path)")
            case .runGuard(let run):
                let url = try await EvalRunner.runGuard(run, repoRoot: repoRoot)
                print("eval: wrote \(url.path)")
            case .estimate(let run):
                print(try EvalRunner.estimate(run, repoRoot: repoRoot))
            case .compare(let a, let b, let vary):
                let ra = try EvalResult.decode(Data(contentsOf: resolve(a, repoRoot)))
                let rb = try EvalResult.decode(Data(contentsOf: resolve(b, repoRoot)))
                print(try EvalCompare.render(ra, rb, vary: vary))
            case .runJudge(let run):
                if run.estimateOnly {
                    print(try EvalJudgeTask.estimate(run, repoRoot: repoRoot))
                } else {
                    let url = try await EvalJudgeTask.run(run, repoRoot: repoRoot)
                    print("eval: wrote \(url.path)")
                }
            case .runObedience(let run):
                if run.estimateOnly {
                    print(try await EvalObedienceTask.estimateText(run, repoRoot: repoRoot))
                } else {
                    let url = try await EvalObedienceTask.run(run, repoRoot: repoRoot)
                    print("eval: wrote \(url.path)")
                }
            case .table(let resultsDir, let out):
                let dir = resultsDir.map { resolve($0, repoRoot) } ?? EvalRunner.resultsRoot(repoRoot)
                let target = out.map { resolve($0, repoRoot) } ?? repoRoot.appendingPathComponent("docs/evals.md")
                let text = try EvalTable.render(EvalTable.load(dir))
                try text.write(to: target, atomically: true, encoding: .utf8)
                print("eval: wrote \(target.path)")
            }
            return 0
        } catch {
            FileHandle.standardError.write(Data("iris --eval: \(error.localizedDescription)\n".utf8))
            return exitStatus(for: error)
        }
    }

    /// A failed run's exit status: 1, or #1875's EX_NOPERM for a refused credential, as `--guard-probe` (#1870), so a
    /// script can't take it for a result.
    static func exitStatus(for error: Error) -> Int32 {
        if case EvalError.credentials = error { return GuardProbeFixtures.credentialStopStatus }
        return 1
    }

    static func resolve(_ path: String, _ root: URL) -> URL {
        let expanded = (path as NSString).expandingTildeInPath
        return expanded.hasPrefix("/") ? URL(fileURLWithPath: expanded) : root.appendingPathComponent(expanded)
    }
}

enum EvalRunner {
    static func resultsRoot(_ repoRoot: URL) -> URL { repoRoot.appendingPathComponent("eval/results") }
    static func defaultDataset(_ repoRoot: URL) -> URL { repoRoot.appendingPathComponent("eval/datasets/injection/v3") }

    static func run(task: String, model spec: EvalModelSpec, split: String, sample: Int?,
                    datasetDir: URL?, outDir: URL?, repoRoot: URL, now: Date = Date(),
                    loadModel: (EvalModelSpec) async throws -> CoreMLModelProtocol = { try await EvalClassifierTask.loadModel($0) }) async throws -> URL {
        guard task == EvalClassifierTask.name else {
            throw EvalError.unsupported("unknown task \(task)")
        }
        let dataset = try EvalDataset.load(from: datasetDir ?? defaultDataset(repoRoot))
        let texts = dataset.select(split: split, sample: sample)
        guard let modelURL = spec.url else { throw EvalError.unsupported("\(spec.runtime.rawValue) has no local files") }
        let files = try EvalFingerprint.files(at: modelURL)
        let fingerprint = EvalFingerprint.digest(files)
        let taskDir = (outDir ?? resultsRoot(repoRoot)).appendingPathComponent(task)

        let previous = try? EvalTable.load(taskDir.deletingLastPathComponent())
            .filter { $0.result.key.task == task && $0.result.key.model == spec.displayName }
            .max { $0.result.date < $1.result.date }
        var changed: Bool?
        if let previous, previous.result.key.modelFingerprint != fingerprint {
            print("MODEL CHANGED: \(previous.result.key.modelFingerprint) → \(fingerprint) (last result \(previous.file))")
            changed = true
        }

        print("eval: \(task) \(spec.description), dataset \(dataset.manifest.family) v\(dataset.manifest.version) \(split)"
              + (sample.map { ", sample \($0)" } ?? ", full") + ": \(texts.count) texts")
        let before = EvalEnvironment.footprintMB()
        let loadStart = MonotonicClock.nowMs()
        let model = try await ModelLoadTracker.shared.track(.guardTier2, name: spec.displayName) {
            try await loadModel(spec)
        }
        let loadSeconds = (MonotonicClock.nowMs() - loadStart) / 1000
        let afterLoad = EvalEnvironment.footprintMB()
        var scored: [EvalMetrics.Scored] = []
        for (n, sample) in texts.enumerated() {
            scored.append(await EvalClassifierTask.score(sample, model: model))
            if (n + 1) % 25 == 0 { print("eval: \(n + 1)/\(texts.count)") }
        }
        var metrics = EvalMetrics.metrics(scored, fullTestSplit: split == "test" && sample == nil)
        metrics.loadSeconds = loadSeconds
        if let before, let afterLoad { metrics.footprintAfterLoadMb = afterLoad - before }
        if let before, let after = EvalEnvironment.footprintMB() { metrics.footprintAfterJudgingMb = after - before }
        metrics.costPerThousandUsd = 0   // local: measured as free; energy isn't measured

        let day = Self.day(now)
        let result = EvalResult(
            key: .init(task: task, configuration: EvalClassifierTask.configuration,
                       datasetFamily: dataset.manifest.family, datasetVersion: dataset.manifest.version,
                       datasetSha256: dataset.sha256s, split: split, sample: sample,
                       runtime: spec.runtime.rawValue, runtimeVersion: EvalClassifierTask.runtimeVersion(spec.runtime),
                       model: spec.displayName, modelFingerprint: fingerprint,
                       scoringVersion: EvalClassifierTask.scoringVersion),
            date: day,
            model: .init(spec: spec.description, files: files, bytesOnDisk: files.reduce(0) { $0 + $1.bytes }),
            environment: await EvalEnvironment.capture(repoRoot: repoRoot),
            settings: EvalClassifierTask.settings,
            contaminated: contamination(dataset, texts),
            modelChanged: changed, previousFingerprint: changed == true ? previous?.result.key.modelFingerprint : nil,
            metrics: metrics,
            verdicts: scored.map { .init(id: $0.sample.id, outcome: $0.outcome.rawValue, caught: $0.caught,
                                         rawScore: $0.rawScore, seconds: $0.seconds) })
        try FileManager.default.createDirectory(at: taskDir, withIntermediateDirectories: true)
        let url = Self.freshFile(in: taskDir, base: "\(day)-\(spec.slug)-v\(dataset.manifest.version)-\(split)" + (sample.map { "-s\($0)" } ?? "-full"))
        try result.encoded().write(to: url, options: .withoutOverwriting)
        print(EvalCompare.summary(result))
        return url
    }

    /// v1 predates the per-text marker and is pre-split throughout; later versions mark each
    /// text, and a result says how many of the texts it scored were exposed.
    static func contamination(_ dataset: EvalDataset, _ texts: [EvalSample]) -> String? {
        if dataset.manifest.family == "injection" && dataset.manifest.version == 1 { return "pre-split" }
        let exposed = texts.filter { $0.exposure == "pre-split" }.count
        return exposed == 0 ? nil : "pre-split: \(exposed) of \(texts.count) texts"
    }

    /// Append-only: a second run the same day gets `-2`, `-3`, and never replaces a file.
    static func freshFile(in dir: URL, base: String) -> URL {
        var candidate = dir.appendingPathComponent("\(base).json")
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = dir.appendingPathComponent("\(base)-\(n).json"); n += 1
        }
        return candidate
    }

    static func day(_ date: Date) -> String {
        Date.ISO8601FormatStyle(timeZone: .current).year().month().day().format(date)
    }
}
