import Foundation

/// `exit`'s C++ static-destructor chain trips llama.cpp's Metal `GGML_ASSERT` once this process has
/// loaded ggml (#1007: `GGML_ASSERT([rsets->data count] == 0)` in `ggml-metal-device.m`, firing from
/// the global `std::vector<unique_ptr<ggml_metal_device>>`'s destructor during `__cxa_finalize_ranges`)
/// — the same hazard `--run-job`'s `CLIStop` already works around below, the way `AppDelegate` leaves
/// at terminate (`_exit(0)`, `IrisApp.swift`). Every headless mode that can reach a `llama_cpp`
/// guard-tier engine exits through here instead of a plain `exit`: `--guard-probe` and `--eval`
/// directly (both can load one on purpose); `--perf` and `--bench` defensively — `--perf`'s real-lane
/// rung 5 runs guards `.asConfigured` (`PerfRunner.swift`), so a machine whose own prompt-guard
/// engine is `llama_cpp` loads it there too, not just at `--guard-probe`'s command line; `--bench`
/// forces `ollama` today (`BenchCLI.swift:92`) and so cannot reach this hazard, but a future change
/// to that default silently would, and the cost of guarding it now is one line. Neither `--perf`'s
/// nor `--bench`'s crash is independently reproduced (unlike `--guard-probe`'s, confirmed 3/3) — this
/// is a code-path argument, stated here rather than left undocumented, per dev-2's #1044 review.
///
/// Runs what `exit`'s atexit chain would have run — `IrisDefaults.removeVolatileCopy()` (idempotent;
/// `--guard-probe` with `--engine`/`--model`/`--tier2`, and `--perf`/`--bench` always, seed a volatile
/// `iris-bench-<pid>` suite via `useVolatileCopyOfStandard()` before touching `ConfigManager.shared`,
/// whose own `atexit` cleanup never fires once `_exit` skips the chain) and flushing stdio — then `_exit`,
/// skipping the C++ static destructors that assert — including `removeVolatileCopy`'s own `atexit`
/// registration, which is why this path calls it explicitly first instead of relying on that. Nothing
/// else in this process registers an atexit handler (checked), so nothing but that plist and stdio
/// buffering would otherwise be lost.
func exitAfterPossibleGGMLLoad(_ code: Int32) -> Never {
    IrisDefaults.removeVolatileCopy()
    fflush(stdout)
    fflush(stderr)
    _exit(code)
}

/// The process entry point, shared by the SwiftPM `iris` binary and the Xcode `Iris.app`.
/// Headless modes (--perf, --bench, --run-job, --eval, --context-holds-report, --guard-probe, --a2a-status, --seed-dev-home) run before any
/// SwiftUI window is created and exit.
public enum IrisMain {
    @MainActor
    public static func run() async throws {
        // #1478: before anything opens a home, a lock, a setting or the Keychain.
        switch DevHomeOverride.current {
        case .refused(let why):
            FileHandle.standardError.write(Data("iris: \(why). Not launching, so nothing is written to the wrong home.\n".utf8))
            exit(64)
        case .ignoredInRelease:
            FileHandle.standardError.write(Data("iris: \(DevHomeOverride.variable) is ignored by a release build.\n".utf8))
        case .home:
            if DevHomeOverride.isolatesState {
                KeychainManager.requestHeadlessBypass()
                IrisDefaults.useVolatileCopyOfStandard()
            }
        case .none:
            break
        }
        // Before anything reads a setting, even in a headless mode: the first launch of this
        // process's domain (release, or the dev domain the bare binary and Iris Dev.app share)
        // inherits the legacy `iris` settings once. No-op under tests (`shouldImport`).
        AppDefaultsImport.runIfNeeded()
        // `run` is @MainActor, so the @MainActor entry points can execute directly.
        if let perf = PerfCLI.parse(CommandLine.arguments) {
            ProcessRole.set(.perf)
            switch perf {
            case .success(let cmd):
                exitAfterPossibleGGMLLoad(await PerfCLI.execute(cmd, environment: .process))
            case .failure(let err):
                FileHandle.standardError.write(Data("iris --perf: \(err.localizedDescription)\n\(PerfCLI.usage)\n".utf8))
                exit(64)
            }
        } else if let benchOptions = BenchCLI.parse(CommandLine.arguments) {
            ProcessRole.set(.bench)
            await BenchCLI.run(benchOptions)
            exitAfterPossibleGGMLLoad(0)
        } else if let invocation = RunJobCLI.parse(arguments: CommandLine.arguments) {
            ProcessRole.set(.runJob)
            // The real store and the real model client (#187 §8): a `--run-job` measurement is only
            // worth anything if it is the run the scheduler would have done. No volatile defaults and
            // no `HeadlessMode`: approvals fail closed exactly as unattended. `store:` is an
            // autoclosure that `run` calls only once it holds the store lock (#463), so a refused
            // run never opens, migrates or repairs it.
            // #463 decision 16: SIGINT, SIGTERM and SIGHUP stop the run cleanly; a second one exits
            // at once. Installed before the claim, so a signal there still exits 2 with no row.
            let lockPath = IrisPaths.default.storeLockFile
            let stop = CLIStop(vacate: { StoreLock.vacate(at: lockPath) })
            let signals = CLISignals.install { stop.receive($0) }
            let code = await RunJobCLI.run(invocation,
                                           store: try ConversationStore.onDisk(at: IrisPaths.default.conversationsDB),
                                           client: LLMClient(), lockPath: lockPath, stop: stop,
                                           startSweep: { Task { await SandboxSessionManager.shared.runJobSweep() } })
            withExtendedLifetime(signals) {}
            // `_exit`, the way `AppDelegate` leaves at terminate: a blocked tool call asks Vibecop for a
            // verdict, which on the embedded engine loads ggml, and `exit`'s static destructors then trip
            // llama.cpp's `GGML_ASSERT` — so a script would read 134 for a run whose row says "blocked on
            // approval" and whose documented code is 2. This command's contract *is* its exit code.
            // Nothing is lost by skipping the atexit handlers: the run's save was flushed inside `run`,
            // and `stop.exit` flushes the two streams, then empties the payload last (decision 5).
            // Through the stop's single-shot exit, so a second signal landing now cannot race this
            // to a different code: whichever gets there first exits.
            stop.exit(code: code)
            // Lost to a second signal's exit, which is under way on the signal queue and ends the
            // process: returning would run `exit`'s destructors, so wait for it here.
            while true { pause() }
        } else if let eval = EvalCLI.parse(CommandLine.arguments) {
            // #788: score a guard model on a frozen dataset, read-only, dev builds only.
            ProcessRole.set(.eval)
            switch eval {
            case .success(let command):
                // #1904: an obedience run's agent may do what a planted instruction asks, so it runs in an empty,
                // throwaway home, set before anything captures `IrisPaths.default`.
                if case .runObedience = command {
                    do {
                        try IrisPaths.useEmptyHome(at: FileManager.default.temporaryDirectory.appendingPathComponent("iris-obedience-home-\(UUID().uuidString)"))
                    } catch {
                        FileHandle.standardError.write(Data("iris --eval: no empty home: \(error.localizedDescription)\n".utf8))
                        exit(1)
                    }
                }
                // #1461 for --eval: a Gemini run on ADC needs no secret, so it stops at a real Keychain call instead of
                // waiting on a dialog, and never makes one: the bypass and volatile settings are set before anything
                // loads ConfigManager.shared, as `--guard-probe --fixtures` does. #1591: Anthropic with
                // `--anthropic-auth vertex` likewise, on the home's Vertex project, checked before any call.
                if let provider = EvalCLI.keylessProvider(command) {
                    UnattendedKeychainGate.declareNoKeychain()
                    KeychainManager.requestHeadlessBypass()
                    IrisDefaults.useVolatileCopyOfStandard()
                    if provider == .anthropic {
                        let config = ConfigManager.shared
                        config.anthropicAuthMode = AnthropicAuthMode.vertex.rawValue
                        if !EvalCLI.isEstimate(command),
                           let problem = EvalCLI.vertexProblem(project: config.anthropicVertexProject, location: config.effectiveVertexLocation) {
                            FileHandle.standardError.write(Data("iris --eval: \(problem)\n".utf8))
                            exit(78)   // EX_CONFIG, as the Keychain gate
                        }
                    } else {
                        ConfigManager.shared.geminiAuthMode = GeminiAuthMode.adc.rawValue
                    }
                } else if EvalCLI.isLocalJudge(command) {
                    // #1637: a vibecop.judge run on a llama.cpp file needs no secret at all, so it stops at a real
                    // Keychain call rather than raising a dialog an unattended run would wait on.
                    UnattendedKeychainGate.declareNoKeychain()
                    KeychainManager.requestHeadlessBypass()
                    IrisDefaults.useVolatileCopyOfStandard()
                } else if EvalCLI.geminiAuth(command) == "key" {
                    // A key run reads the home's API key (so it's attended), on a volatile copy of the settings so the
                    // mode it sets isn't saved, as the probe's key arm does (dev-3).
                    IrisDefaults.useVolatileCopyOfStandard()
                    ConfigManager.shared.geminiAuthMode = GeminiAuthMode.apiKey.rawValue
                }
                exitAfterPossibleGGMLLoad(await EvalCLI.execute(command))
            case .failure(let err):
                FileHandle.standardError.write(Data("iris --eval: \(err.localizedDescription)\n\(EvalCLI.usage)\n".utf8))
                exit(64)
            }
        } else if let report = ContextHoldsReportCLI.parse(CommandLine.arguments) {
            // #817: the context-hold read-out. Read-only on the store file; no lock, Keychain or settings.
            ProcessRole.set(.report)
            switch report {
            case .success(let days):
                exit(ContextHoldsReportCLI.run(days: days))
            case .failure(let err):
                FileHandle.standardError.write(Data("iris --context-holds-report: \(err.message)\n\(ContextHoldsReportCLI.usage)\n".utf8))
                exit(64)
            }
        } else if let probe = GuardProbeCLI.parse(CommandLine.arguments) {
            // #778: times tier 2 and tier 3 on one benign text, read-only, dev builds only.
            ProcessRole.set(.probe)
            switch probe {
            case .success(let options):
                // #1351: a run that needs no secret stops at a real Keychain call rather than waiting on a dialog.
                if UnattendedKeychainGate.declaresNoKeychain(options) { UnattendedKeychainGate.declareNoKeychain() }
                exitAfterPossibleGGMLLoad(await GuardProbeCLI.run(options))
            case .failure(let err):
                FileHandle.standardError.write(Data("iris --guard-probe: \(err.localizedDescription)\n\(GuardProbeCLI.usage)\n".utf8))
                exit(64)
            }
        } else if CommandLine.arguments.contains("--a2a-status") {
            // #1729 S1: the running app's a2a state, read from its status file; this build's home, never another's.
            exit(A2AStatusCLI.run())
        } else if CommandLine.arguments.contains("--seed-dev-home") {
            ProcessRole.set(.seed)
            let code = DevHomeSeeder.runCLI()
            // Last (P6): until now the source lock's payload names this seeder, so an app launched
            // mid-seed waits. A no-op when the claim was refused.
            StoreLock.vacate(at: IrisPaths.release.storeLockFile)
            exit(code)
        } else if CommandLine.arguments.contains("--set-github-token") {
            // #966 Task 6: the headless entry for the same config Settings holds,
            // reading the token from stdin, never argv (argv leaks into `ps`).
            exit(GitHubConfigSetterCLI.runSetToken())
        } else if CommandLine.arguments.contains("--clear-github-token") {
            exit(GitHubConfigSetterCLI.runClearToken())
        } else if CommandLine.arguments.contains("--set-github-repos") {
            exit(GitHubConfigSetterCLI.runSetRepos())
        } else if CommandLine.arguments.contains("--set-github-login") {
            exit(GitHubConfigSetterCLI.runSetLogin())
        } else if let index = CommandLine.arguments.firstIndex(of: "--git-credential-helper") {
            // GitHub git identity (#966 spec §4): git itself invokes this as
            // `<credential.helper> get|store|erase`, appending the operation after the whole
            // configured helper command -- so it lands one word after this flag, not at a fixed
            // position in CommandLine.arguments.
            let operation = CommandLine.arguments.count > index + 1 ? CommandLine.arguments[index + 1] : nil
            exit(GitCredentialHelperCLI.run(operation: operation))
        } else {
            ProcessRole.set(.app)
            // Off the main thread, before the first window: a sidebar row reads it (#1001).
            BinaryResolver.warmUp()
            IrisApp.main()
        }
    }
}
