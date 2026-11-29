import Foundation

enum PerfCommand: Equatable {
    case run(suite: String, reps: Int?, out: String, fakeOnly: Bool, dumpRequestsDir: String? = nil)
    case report(path: String)
    case compare(baseline: String, current: String, threshold: Double)
}

enum PerfCLIError: Error, Equatable, LocalizedError {
    case usage(String)
    var errorDescription: String? { if case .usage(let m) = self { return m } ; return nil }
}

/// `iris --perf run|report|compare`. Parsed before SwiftUI starts (see main.swift).
enum PerfCLI {
    static let usage = """
    usage:
      iris --perf run     <suite.json> [--reps N] [--out DIR] [--fake-only] [--dump-requests DIR]
      iris --perf report  <run.json>
      iris --perf compare <baseline.json> <run.json> [--threshold 0.20]
    """

    static func parse(_ args: [String]) -> Result<PerfCommand, PerfCLIError>? {
        guard let i = args.firstIndex(of: "--perf") else { return nil }
        var rest = Array(args[(i + 1)...])
        guard !rest.isEmpty else { return .failure(.usage("missing subcommand")) }
        let sub = rest.removeFirst()
        func flag(_ name: String) -> Bool {
            if let j = rest.firstIndex(of: name) { rest.remove(at: j); return true }
            return false
        }
        func value(_ name: String) -> String?? {   // .some(nil) means flag present without value
            guard let j = rest.firstIndex(of: name) else { return nil }
            rest.remove(at: j)
            guard j < rest.count, !rest[j].hasPrefix("--") else { return .some(nil) }
            return .some(rest.remove(at: j))
        }
        switch sub {
        case "run":
            let fakeOnly = flag("--fake-only")
            var reps: Int?
            if let v = value("--reps") {
                guard let s = v, let n = Int(s) else { return .failure(.usage("--reps needs an integer")) }
                reps = n
            }
            var out = "perf/runs"
            if let v = value("--out") {
                guard let s = v else { return .failure(.usage("--out needs a directory")) }
                out = s
            }
            var dumpRequestsDir: String?
            if let v = value("--dump-requests") {
                guard let s = v else { return .failure(.usage("--dump-requests needs a directory")) }
                dumpRequestsDir = s
            }
            guard let suite = rest.first, !suite.hasPrefix("--") else { return .failure(.usage("run needs a suite path")) }
            if rest.count > 1 { return .failure(.usage("unexpected argument \(rest[1])")) }
            return .success(.run(suite: suite, reps: reps, out: out, fakeOnly: fakeOnly, dumpRequestsDir: dumpRequestsDir))
        case "report":
            guard let path = rest.first else { return .failure(.usage("report needs a run record path")) }
            if rest.count > 1 { return .failure(.usage("unexpected argument \(rest[1])")) }
            return .success(.report(path: path))
        case "compare":
            var threshold = 0.2
            if let v = value("--threshold") {
                guard let s = v, let t = Double(s) else { return .failure(.usage("--threshold needs a number")) }
                threshold = t
            }
            guard rest.count >= 2 else { return .failure(.usage("compare needs a baseline and a current record")) }
            if rest.count > 2 { return .failure(.usage("unexpected argument \(rest[2])")) }
            return .success(.compare(baseline: rest[0], current: rest[1], threshold: threshold))
        default:
            return .failure(.usage("unknown subcommand \(sub)"))
        }
    }

    /// Fixed location for a real-lane run's cwd, workspace and volatile `~/.iris` copy — not a
    /// per-run UUID. A per-run location put a different absolute path in the skills list's
    /// `**Path:**` lines on every run (the real `skillFilePath`, unchanged since #151), which
    /// cache-busted the system prompt on every run's turn 1 and confounded cross-run cache
    /// comparisons (#321: an earlier placeholder-based fix for the path itself opened a permission
    /// hole instead — an attended `write_file` to it slipped past the protected-write-dir check —
    /// so the fix is here, at the one thing that actually varied). `base` is injectable so a test
    /// exercises this against its own directory instead of the real `$TMPDIR`, where a concurrent
    /// perf run or another test could collide with it. A run uses the temporary directory unless
    /// `IRIS_PERF_SCRATCH_BASE` names another base (#1440); either is stable across rebuilds.
    static func scratchWorkspaceURL(base: URL = FileManager.default.temporaryDirectory) -> URL {
        // `isDirectory: true` explicitly: without it, `appendingPathComponent` stats the path and
        // only appends a trailing slash once the directory actually exists on disk, so the same
        // call made before and after `claimScratchWorkspace` creates it returns two URLs that
        // compare unequal despite naming the same place.
        base.standardizedFileURL.appendingPathComponent("iris-perf", isDirectory: true)
    }

    /// #1440: moves the scratch workspace and its lock off `$TMPDIR`, so two `iris --perf run`s on two bases run side
    /// by side. An environment variable, not a flag, because work's bake-off scripts already set it under this name.
    /// `TMPDIR` can't do it: `FileManager.temporaryDirectory` ignores it.
    static let scratchBaseKey = "IRIS_PERF_SCRATCH_BASE"

    /// The base the scratch workspace lives under: `IRIS_PERF_SCRATCH_BASE` when set, else the temporary directory.
    /// Absolute only: a relative base would follow the cwd, which the run moves.
    static func scratchBase(_ env: [String: String]) throws -> URL {
        guard let raw = env[scratchBaseKey] else { return FileManager.default.temporaryDirectory }
        guard raw.hasPrefix("/") else {
            throw PerfCLIError.usage("perf: \(scratchBaseKey) must be an absolute path, got \"\(raw)\"")
        }
        return URL(fileURLWithPath: raw, isDirectory: true)
    }

    /// The lock guarding exclusive use of `scratchWorkspaceURL`, beside it rather than inside it:
    /// `claimScratchWorkspace` wipes the directory at the start of every run, and a lock file
    /// living inside it would vanish with it out from under whoever is holding it.
    static func scratchLockURL(base: URL = FileManager.default.temporaryDirectory) -> URL {
        let dir = scratchWorkspaceURL(base: base)
        return dir.deletingLastPathComponent().appendingPathComponent(dir.lastPathComponent + ".lock")
    }

    /// Claims the fixed scratch workspace exclusively and resets it to empty.
    ///
    /// Still "a fresh, empty directory" for the run's cwd and workspace, as promised when this was
    /// a per-run UUID (#151) — but reset rather than freshly named, now that the location is fixed
    /// (#321): a copy left behind by a run that crashed or was interrupted (SIGINT skips
    /// `PerfCLI.execute`'s cleanup `defer`, and `IrisPaths.makeVolatileCopy`'s `copyItem` throws
    /// into a destination that already exists) must never leak into the next run.
    ///
    /// The lock is `StoreLock`'s, as kind `perf`: a live holder is refused rather than raced, and
    /// a crashed one's lock is gone with it. It is held for this process's life (#463 decision 2),
    /// so a second claim here reuses this process's hold (plan note 4) and gets `.acquired`, unless
    /// the lock file was replaced since: then it claims the file now at the path like a first
    /// claim, and can get `.held` or `.failed` (#494, #522).
    static func claimScratchWorkspace(base: URL = FileManager.default.temporaryDirectory) throws -> URL {
        let url = scratchWorkspaceURL(base: base)
        let lockURL = scratchLockURL(base: base)
        switch StoreLock.claimSettling(at: lockURL, kind: .perf) {
        case .acquired:
            break
        case .held(let holder):
            let who = holder.map { "pid \($0.pid)" } ?? "an unnamed process"
            throw PerfCLIError.usage(
                "perf: another run (\(who)) already holds the scratch workspace at \(url.path) — wait for it to finish, or stop it")
        case .legacy(let pid):
            throw PerfCLIError.usage("perf: an older Iris build (pid \(pid)) holds \(lockURL.path) — wait for it, or stop it")
        case .failed(let detail):
            throw PerfCLIError.usage("perf: could not claim the scratch workspace lock at \(lockURL.path): \(detail)")
        }
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Empties the scratch lock's payload. The lock itself stays held until the process exits.
    static func releaseScratchWorkspace(base: URL = FileManager.default.temporaryDirectory) {
        StoreLock.vacate(at: scratchLockURL(base: base))
    }

    /// True when a real-lane run can skip the Keychain entirely: Gemini over ADC and Anthropic on
    /// Vertex AI (#181) are the configurations whose credentials live outside it.
    static func shouldBypassKeychain(provider: String?, geminiAuthMode: String?,
                                     anthropicAuthMode: String? = nil) -> Bool {
        if provider == "Gemini" { return geminiAuthMode == GeminiAuthMode.adc.rawValue }
        if provider == "Anthropic" { return anthropicAuthMode == AnthropicAuthMode.vertex.rawValue }
        return false
    }

    /// What `execute` does to the process before a run: a volatile copy of the settings store, a
    /// volatile `~/.iris` (real lane), and the Keychain bypass (real lane); plus the real lane's
    /// scratch-workspace claim and cwd change around it, so a test can reach the volatile `~/.iris`
    /// call without either. Each of these is a
    /// process-wide, one-way switch, and its readers are singletons (`ConfigManager.shared`,
    /// `MemoryManager.shared`, `KeychainManager.shared`) that capture what they see at first touch,
    /// so they are injected rather than task-scoped like `HeadlessMode` (#324): a task-local volatile
    /// copy seeded from the real domain would be captured by whichever singleton the test happened
    /// to touch first, and would then outlive the scope for the whole test process. The real CLI
    /// passes `process`; a test passes closures that leave the globals alone.
    struct ExecutionEnvironment {
        var useVolatileDefaults: () -> Void
        /// The store the real-lane Keychain decision reads, after `useVolatileDefaults`.
        var defaults: () -> UserDefaults
        var useVolatilePaths: (URL) throws -> Void
        var requestKeychainBypass: () -> Void
        /// The real lane's scratch workspace: a shared lock and directory under `$TMPDIR`, or `IRIS_PERF_SCRATCH_BASE`.
        var claimScratch: () throws -> URL
        var releaseScratch: () -> Void
        /// Moves the whole process's cwd (invariant 7), so a test passes a no-op.
        var changeDirectory: (String) -> Void
        /// The home whose memory the run must leave untouched, read before `useVolatilePaths`.
        var realHome: () -> IrisPaths

        /// The live process: exactly what `iris --perf run` has always done.
        static var process: ExecutionEnvironment { process(environment: ProcessInfo.processInfo.environment) }

        /// The scratch base is read once, here, so the claim and the release name the same lock, and the path in the
        /// skills list stays the same for the whole run (#321).
        static func process(environment env: [String: String]) -> ExecutionEnvironment {
            let base = Result { try scratchBase(env) }
            return ExecutionEnvironment(useVolatileDefaults: { IrisDefaults.useVolatileCopyOfStandard() },
                                        defaults: { IrisDefaults.store },
                                        useVolatilePaths: { try IrisPaths.useVolatileCopy(at: $0) },
                                        requestKeychainBypass: { KeychainManager.requestHeadlessBypass() },
                                        claimScratch: { try claimScratchWorkspace(base: base.get()) },
                                        releaseScratch: { if let base = try? base.get() { releaseScratchWorkspace(base: base) } },
                                        changeDirectory: { FileManager.default.changeCurrentDirectoryPath($0) },
                                        realHome: { IrisPaths.default })
        }
    }

    /// Runs `suite`, entering `HeadlessMode`'s scope first when the lane is fake. Separated from
    /// `execute` so a test can exercise exactly this decision — does a fake-lane suite actually
    /// enter the scope — on its own. `environment` supplies the real lane's volatile `~/.iris`
    /// (see `ExecutionEnvironment`). `client` exists only for that
    /// test seam (forwarded to `PerfRunner.run`, which forwards it to `ScenarioRunner.run`'s
    /// `clientOverride`); production never passes it. Scoped to this call's task tree (#318) — see
    /// `HeadlessMode`. For the real `iris --perf run` CLI this is the process's outermost task and
    /// `main.swift` exits right after, so the scope in practice covers the whole remaining run; a
    /// test calling this directly sees it end right here, leaving the process as it found it.
    @MainActor
    static func runSuiteRespectingLane(_ suite: PerfSuite, repetitionsOverride: Int?, out: String,
                                       dumpRequestsDir: String?,
                                       environment: ExecutionEnvironment,
                                       client: (any LLMClientProtocol)? = nil) async throws -> Int32 {
        let runSuite: () async throws -> Int32 = {
            let root = PerfPaths.repoRoot()   // before any cwd change
            let previousCwd = FileManager.default.currentDirectoryPath
            var scratch: URL?
            var memoryBefore: String?
            let realMemory = environment.realHome().memoryDir   // the real home, before any override
            if suite.lane == .real {
                // If anything between this claim and `scratch = dir` throws, the defer below
                // never sees `scratch`: the half-built directory is left for the next run's
                // claim to reset. The lock goes with this process when it exits (main.swift); a
                // long-lived host calling `execute` repeatedly reuses its own hold (plan note 4).
                if let warning = DevHomeSeeder.unseededCopyWarning(standard: .standard, release: .release) {
                    print(warning)
                }
                let dir = try environment.claimScratch()
                environment.changeDirectory(dir.path)
                // Memory tools write through IrisPaths.default: route the whole home at a
                // copy under the scratch directory so USER.md, the fact store and skills
                // stay untouched. Reads see the same context.
                try environment.useVolatilePaths(dir.appendingPathComponent(".iris"))
                memoryBefore = IrisPaths.fingerprint(of: realMemory)
                print("perf: real-lane file tools, cwd and \(IrisPaths.standard.displayRoot) confined to \(dir.path)")
                scratch = dir
            }
            defer {
                // Restore the cwd before deleting the directory it pointed at, so nothing that
                // runs after this (today: exit) inherits a dangling working directory. The lock
                // is released last, after the directory is gone, so a waiting run's claim finds
                // nothing left to reset.
                if let scratch {
                    environment.changeDirectory(previousCwd)
                    try? FileManager.default.removeItem(at: scratch)
                    environment.releaseScratch()
                }
            }
            let dumpDir = dumpRequestsDir.map { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : root.appendingPathComponent($0) }
            // The perf experiment switches (5a, 5c): read here, at the entry point, and passed down;
            // never a global.
            let experiments = PerfExperiments.fromEnvironment(ProcessInfo.processInfo.environment)
            if experiments.declareStateGatedTools { print("perf: EXPERIMENT — declaring state-gated tools (manage_fact, peer tools) on every turn") }
            for name in experiments.activeNames { if let line = PerfExperiments.describe(name) { print("perf: \(line)") } }
            let record = try await PerfRunner.run(suite: suite, repetitionsOverride: repetitionsOverride, repoRoot: root,
                                                  client: client, headless: suite.lane == .fake, workspacePath: scratch?.path,
                                                  dumpRequestsDir: dumpDir, experiments: experiments)
            print(PerfReport.render(record))
            let dir = out.hasPrefix("/") ? URL(fileURLWithPath: out) : root.appendingPathComponent(out)
            let url = try record.write(toDirectory: dir)
            print("perf: wrote \(url.path)")
            if let before = memoryBefore, IrisPaths.fingerprint(of: realMemory) != before {
                print("perf: WARNING the real \(realMemory.path) changed during the run; something wrote outside the volatile copy")
                return 3
            }
            return 0
        }
        if suite.lane == .fake {
            return try await HeadlessMode.withEnabled(runSuite)
        }
        return try await runSuite()
    }

    /// The process changes a run needs before `ConfigManager.shared` is first touched (inside the
    /// runner): settings from a volatile copy so guard toggles never persist, and for the real
    /// lane the Keychain bypass when the provider never needs a secret. Separate from `execute` so
    /// a test can check the real lane's decision without running a real-lane suite.
    static func prepare(for suite: PerfSuite, environment: ExecutionEnvironment) {
        environment.useVolatileDefaults()
        guard suite.lane != .fake else { return }
        let store = environment.defaults()
        // A rebuilt binary prompts for Keychain access on its first secret read, which
        // blocks an unattended run. Skip the Keychain when the provider never needs it.
        let provider = store.string(forKey: "PRIMARY_PROVIDER") ?? "Gemini"
        let authMode = store.string(forKey: "GEMINI_AUTH_MODE") ?? GeminiAuthMode.apiKey.rawValue
        let anthropicMode = store.string(forKey: "ANTHROPIC_AUTH_MODE") ?? AnthropicAuthMode.apiKey.rawValue
        if shouldBypassKeychain(provider: provider, geminiAuthMode: authMode, anthropicAuthMode: anthropicMode) {
            environment.requestKeychainBypass()
        } else {
            print("perf: provider secrets come from the Keychain; a rebuilt binary prompts once before the run can start")
        }
    }

    /// `environment` has no default on purpose: a test that forgot it would get the live process,
    /// which is #324 again. The real CLI (`IrisMain`) passes `.process`; a test passes its own so a
    /// run leaves the process as it found it.
    @MainActor
    static func execute(_ cmd: PerfCommand, environment: ExecutionEnvironment) async -> Int32 {
        do {
            switch cmd {
            case .run(let suitePath, let reps, let out, let fakeOnly, let dumpRequestsDir):
                let suite = try PerfSuite.load(at: suitePath)
                if fakeOnly, suite.lane == .real {
                    print("perf: skipping real-lane suite \(suite.name) (--fake-only)")
                    return 0
                }
                // Settings come from a volatile copy so guard toggles never persist. Must precede
                // the first touch of ConfigManager.shared (inside the runner).
                prepare(for: suite, environment: environment)
                return try await Self.runSuiteRespectingLane(suite, repetitionsOverride: reps, out: out,
                                                              dumpRequestsDir: dumpRequestsDir, environment: environment)
            case .report(let path):
                print(PerfReport.render(try PerfRunRecord.load(at: path)))
                return 0
            case .compare(let a, let b, let threshold):
                let c = PerfCompare.compare(baseline: try PerfRunRecord.load(at: a), current: try PerfRunRecord.load(at: b), threshold: threshold)
                print(PerfCompare.render(c, threshold: threshold))
                return PerfCompare.exitCode(c)
            }
        } catch {
            FileHandle.standardError.write(Data("iris --perf: \(error.localizedDescription)\n".utf8))
            return 1
        }
    }
}
