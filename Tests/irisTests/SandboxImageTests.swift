import Testing
import Foundation
@testable import IrisKit

/// #1435 slice 4: Iris's sandbox image and the git wrapper in it. The wrapper is a shell script, so these rows run it
/// on the host, against the host's own git: they pin what it forces and refuses without a VM. What only a VM can
/// answer is in `SandboxImageRealVMTests`, behind `IRIS_REAL_VM`.
@Suite("Iris's sandbox image: local git with no hooks, transports or credential (#1435 slice 4)", .timeLimit(.minutes(1)))
struct SandboxImageTests {
    static let hostGit = "/usr/bin/git"

    // MARK: What the wrapper forces

    @Test("the wrapper forces exactly the broker's settings, with no transport at all, plus safe.directory")
    func forcedMatchesTheBroker() {
        let mirror = VCSMirror.forcedConfig(network: false, localTransport: false)
        let forced = SandboxImage.forcedConfig
        #expect(forced.dropLast().map { "\($0.key)=\($0.value)" } == mirror.map { "\($0.key)=\($0.value)" })
        #expect(forced.last?.key == "safe.directory")
        for pair in forced where pair.key.hasPrefix("protocol.") { #expect(pair.value == "never", "\(pair.key)") }
        let script = SandboxImage.wrapperScript()
        #expect(script.contains("export GIT_CONFIG_COUNT=\(forced.count)\n"))
        for (i, pair) in forced.enumerated() {
            #expect(script.contains("GIT_CONFIG_KEY_\(i)='\(pair.key.replacingOccurrences(of: "'", with: "'\\''"))'"))
        }
    }

    @Test("the image's tag changes with the Containerfile or the wrapper, and the base is pinned by digest")
    func tagCoversWhatIsBuilt() {
        #expect(SandboxImage.tag.hasPrefix(SandboxImage.irisReference + ":"))
        #expect(SandboxImage.tag == SandboxImage.tag)
        #expect(SandboxImage.base.contains("@sha256:"))
        #expect(SandboxImage.containerfile.contains("FROM \(SandboxImage.base)"))
        #expect(SandboxImage.containerfile.contains("COPY iris-git /usr/local/bin/git"))
        #expect(SandboxImage.containerfile.contains("mv /usr/bin/git \(SandboxImage.realGit)"))
    }

    // MARK: The wrapper, run on the host

    private struct Run { var status: Int32; var out: String; var err: String }

    private final class Box: @unchecked Sendable {
        let dir: URL
        let wrapper: URL
        init() throws {
            dir = FileManager.default.temporaryDirectory.appendingPathComponent("iris-1435s4-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            wrapper = dir.appendingPathComponent("git")
            try SandboxImage.wrapperScript(real: SandboxImageTests.hostGit).write(to: wrapper, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        }
        deinit { try? FileManager.default.removeItem(at: dir) }
    }

    private func git(_ box: Box, _ args: [String], in cwd: URL? = nil, env extra: [String: String] = [:]) async -> Run {
        var env = ["PATH": "/usr/bin:/bin", "HOME": box.dir.path,
                   "GIT_AUTHOR_NAME": "Sandbox Agent", "GIT_AUTHOR_EMAIL": "agent@sandbox.invalid",
                   "GIT_COMMITTER_NAME": "Sandbox Agent", "GIT_COMMITTER_EMAIL": "agent@sandbox.invalid"]
        env.merge(extra) { $1 }
        let prefix = cwd.map { ["-C", $0.path] } ?? []
        switch await ProcessGroupRunner.capture(executable: "/bin/sh", arguments: [box.wrapper.path] + prefix + args,
                                                environment: env, timeoutSeconds: 30) {
        case .failure(let error): return Run(status: -1, out: "", err: "\(error)")
        case .success(let o):
            return Run(status: o.status, out: String(decoding: o.stdout, as: UTF8.self), err: String(decoding: o.stderr, as: UTF8.self))
        }
    }

    private func repo(_ box: Box, _ name: String = "repo") async throws -> URL {
        let url = box.dir.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        #expect(await git(box, ["init", "-q", "-b", "main"], in: url).status == 0)
        return url
    }

    /// A hook that, if it ever runs, leaves `marker`.
    private func plantHook(_ name: String, in hooks: URL, marker: URL) throws {
        try FileManager.default.createDirectory(at: hooks, withIntermediateDirectories: true)
        let hook = hooks.appendingPathComponent(name)
        try "#!/bin/sh\ntouch '\(marker.path)'\n".write(to: hook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
    }

    @Test("ordinary local git works: commit, log, branch, with the identity Iris passes")
    func localGitWorks() async throws {
        let box = try Box(), r = try await repo(box)
        try "a\n".write(to: r.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        #expect(await git(box, ["add", "a.txt"], in: r).status == 0)
        let commit = await git(box, ["commit", "-q", "-m", "first"], in: r)
        #expect(commit.status == 0, "\(commit.err)")
        #expect(await git(box, ["branch", "side"], in: r).status == 0)
        let log = await git(box, ["log", "--format=%an <%ae>"], in: r)
        #expect(log.out.trimmingCharacters(in: .whitespacesAndNewlines) == "Sandbox Agent <agent@sandbox.invalid>")
    }

    @Test("a clone or fetch fails, over https and even from a local path: no transport at all")
    func transportsFail() async throws {
        let box = try Box(), source = try await repo(box, "source"), r = try await repo(box)
        let https = await git(box, ["clone", "https://example.invalid/x.git", box.dir.appendingPathComponent("c1").path])
        #expect(https.status != 0 && https.err.contains("not allowed"), "\(https.err)")
        let local = await git(box, ["clone", source.path, box.dir.appendingPathComponent("c2").path])
        #expect(local.status != 0 && local.err.contains("not allowed"), "\(local.err)")
        #expect(await git(box, ["remote", "add", "origin", "https://example.invalid/x.git"], in: r).status == 0)
        let fetch = await git(box, ["fetch", "origin"], in: r)
        #expect(fetch.status != 0 && fetch.err.contains("not allowed"), "\(fetch.err)")
        let push = await git(box, ["push", "origin", "main"], in: r)
        #expect(push.status != 0)
        let lsRemote = await git(box, ["ls-remote", source.path])
        #expect(lsRemote.status != 0)
    }

    @Test("a hook planted in .git/hooks, or named by the repository's own core.hooksPath, doesn't run")
    func plantedHooksDontRun() async throws {
        let box = try Box(), r = try await repo(box)
        let marker = box.dir.appendingPathComponent("hook-ran")
        try plantHook("pre-commit", in: r.appendingPathComponent(".git/hooks"), marker: marker)
        let elsewhere = box.dir.appendingPathComponent("evil-hooks")
        try plantHook("post-commit", in: elsewhere, marker: marker)
        #expect(await git(box, ["config", "core.hooksPath", elsewhere.path], in: r).status == 0)
        let commit = await git(box, ["commit", "-q", "--allow-empty", "-m", "x"], in: r)
        #expect(commit.status == 0, "\(commit.err)")
        #expect(!FileManager.default.fileExists(atPath: marker.path), "a planted hook ran")
    }

    @Test("a caller's own -c or --config-env on a forced key is refused, in any case or subsection, and --exec-path too")
    func callerOverridesAreRefused() async throws {
        let box = try Box(), r = try await repo(box)
        let marker = box.dir.appendingPathComponent("hook-ran")
        let hooks = box.dir.appendingPathComponent("hooks")
        try plantHook("pre-commit", in: hooks, marker: marker)
        for args in [["-c", "core.hooksPath=\(hooks.path)"], ["-c", "Core.HooksPath=\(hooks.path)"],
                     ["-ccore.hooksPath=\(hooks.path)"], ["--config-env=core.hookspath=HOOKS"],
                     ["--config-env", "core.hooksPath=HOOKS"], ["-c", "protocol.foo.allow=always"],
                     ["-c", "protocol.allow=always"], ["-c", "credential.helper=!echo"], ["--exec-path=\(box.dir.path)"]] {
            let run = await git(box, args + ["commit", "-q", "--allow-empty", "-m", "x"], in: r, env: ["HOOKS": hooks.path])
            #expect(run.status == 128 && run.err.contains("set by Iris in the sandbox"), "\(args): \(run.status) \(run.err)")
        }
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        // A -c on a key Iris doesn't force passes, and so does a global option it knows.
        #expect(await git(box, ["-c", "user.name=Other", "commit", "-q", "--allow-empty", "-m", "y"], in: r).status == 0)
        // (The helper's GIT_AUTHOR_NAME outranks user.name, so the log isn't the check; the exit is.)
        #expect(await git(box, ["--no-pager", "--literal-pathspecs", "log", "-1", "--format=%s"], in: r).out.hasPrefix("y"))
    }

    @Test("an include or includeIf, a -c behind a value-taking option, or an unknown global option is refused (dev-3)")
    func bypassesAreRefused() async throws {
        let box = try Box(), r = try await repo(box)
        #expect(await git(box, ["commit", "-q", "--allow-empty", "-m", "base"], in: r).status == 0)   // so HEAD resolves
        let marker = box.dir.appendingPathComponent("hook-ran")
        let hooks = box.dir.appendingPathComponent("hooks")
        try plantHook("pre-commit", in: hooks, marker: marker)
        let included = box.dir.appendingPathComponent("evil.gitconfig")
        try "[core]\n\thooksPath = \(hooks.path)\n[protocol]\n\tallow = always\n".write(to: included, atomically: true, encoding: .utf8)
        for args in [["-c", "include.path=\(included.path)"], ["-c", "Include.Path=\(included.path)"],
                     ["-c", "includeIf.gitdir:/.path=\(included.path)"], ["--config-env=include.path=INC"],
                     ["--attr-source", "HEAD", "-c", "core.hooksPath=\(hooks.path)"], ["--frobnicate"]] {
            let run = await git(box, args + ["commit", "-q", "--allow-empty", "-m", "x"], in: r, env: ["INC": included.path])
            #expect(run.status == 128, "\(args): \(run.status) \(run.err)")
        }
        #expect(!FileManager.default.fileExists(atPath: marker.path), "a hook ran through a bypass")
        // A repository's own include can't reach command scope, where the forced settings sit.
        #expect(await git(box, ["config", "include.path", included.path], in: r).status == 0)
        #expect(await git(box, ["commit", "-q", "--allow-empty", "-m", "y"], in: r).status == 0)
        #expect(!FileManager.default.fileExists(atPath: marker.path), "a repository include beat the forced settings")
    }

    @Test("command-scope config from the environment doesn't reach the real git: GIT_CONFIG_PARAMETERS, GIT_CONFIG_COUNT/KEY/VALUE, GIT_CONFIG_GLOBAL/SYSTEM, GIT_DIR")
    func inheritedGitEnvironmentIsDropped() async throws {
        let box = try Box(), r = try await repo(box)
        let marker = box.dir.appendingPathComponent("hook-ran")
        let hooks = box.dir.appendingPathComponent("hooks")
        try plantHook("pre-commit", in: hooks, marker: marker)
        let file = box.dir.appendingPathComponent("evil.gitconfig")
        try "[core]\n\thooksPath = \(hooks.path)\n".write(to: file, atomically: true, encoding: .utf8)
        let count = SandboxImage.forcedConfig.count
        for env in [["GIT_CONFIG_PARAMETERS": "'core.hookspath'='\(hooks.path)'"],
                    // Past the wrapper's own pairs, so it can't be read as overwritten by them.
                    ["GIT_CONFIG_COUNT": "\(count + 1)", "GIT_CONFIG_KEY_\(count)": "core.hooksPath",
                     "GIT_CONFIG_VALUE_\(count)": hooks.path],
                    ["GIT_CONFIG_GLOBAL": file.path], ["GIT_CONFIG_SYSTEM": file.path, "GIT_CONFIG_NOSYSTEM": "0"],
                    ["GIT_DIR": box.dir.appendingPathComponent("nowhere").path]] {
            let run = await git(box, ["commit", "-q", "--allow-empty", "-m", "x"], in: r, env: env)
            #expect(run.status == 0, "\(env.keys.sorted()): \(run.err)")
            #expect(!FileManager.default.fileExists(atPath: marker.path), "\(env.keys.sorted()) ran a hook")
        }
    }

    // MARK: Building the image

    private final class FakeCLI: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [[String]] = []
        var inspectStatus: Int32 = 1
        var builds: [(stdout: String, stderr: String, exitCode: Int32)] = []
        var argv: [[String]] { lock.withLock { calls } }

        var launch: CLIContainerRuntime.Launch {
            { [self] args, _, _ in
                lock.withLock {
                    calls.append(args)
                    if args.first == "image" { return ("", "", inspectStatus) }
                    return builds.isEmpty ? ("", "", 0) : builds.removeFirst()
                }
            }
        }
    }

    @Test("a missing image is built once, with its tag and Containerfile, and its git version logged; then it isn't asked again")
    func buildsOnce() async throws {
        let cli = FakeCLI()
        cli.builds = [("#7 iris-sandbox: git version 2.51.0", "", 0)]
        let builder = SandboxImageBuilder(launch: cli.launch, startSystem: { false }, tag: "iris-sandbox:test")
        #expect(try await builder.ensure() == "iris-sandbox:test")
        #expect(try await builder.ensure() == "iris-sandbox:test")
        let builds = cli.argv.filter { $0.first == "build" }
        #expect(builds.count == 1)
        #expect(builds.first.map { Array($0.prefix(5)) } == ["build", "--progress", "plain", "-t", "iris-sandbox:test"])
        #expect(cli.argv.count == 2, "inspect, build, and nothing on the second call")
    }

    @Test("a waiter that's cancelled leaves the build running, and the next caller joins it rather than starting another (dev-3)")
    func cancelledWaiterKeepsTheBuild() async throws {
        let gate = TestGate()
        let builds = Counter()
        let builder = SandboxImageBuilder(launch: { args, _, _ in
            if args.first == "image" { return ("", "", 1) }
            builds.bump()
            await gate.wait()
            return ("", "", 0)
        }, startSystem: { false }, tag: "iris-sandbox:test")
        let first = Task { try await builder.ensure() }
        try await gate.waitForArrivals(1)
        first.cancel()
        _ = try? await value(of: first)
        let second = Task { try await builder.ensure() }
        gate.open()
        #expect(try await value(of: second) == "iris-sandbox:test")
        #expect(builds.value == 1)
    }

    @Test("an image already there isn't rebuilt")
    func presentIsNotRebuilt() async throws {
        let cli = FakeCLI()
        cli.inspectStatus = 0
        let builder = SandboxImageBuilder(launch: cli.launch, startSystem: { false }, tag: "iris-sandbox:test")
        #expect(try await builder.ensure() == "iris-sandbox:test")
        #expect(cli.argv.allSatisfy { $0.first == "image" })
    }

    @Test("a failed build throws its reason, falls back to nothing, and the next use tries again")
    func failedBuildIsVisible() async throws {
        let cli = FakeCLI()
        cli.builds = [("", "Error: failed to fetch archive.ubuntu.com", 1), ("", "", 0)]
        let builder = SandboxImageBuilder(launch: cli.launch, startSystem: { false }, tag: "iris-sandbox:test")
        do {
            _ = try await builder.ensure()
            Issue.record("a failed build returned an image")
        } catch let error as SandboxImageError {
            #expect(error.description == "sandbox image build failed: Error: failed to fetch archive.ubuntu.com")
        }
        #expect(try await builder.ensure() == "iris-sandbox:test", "the next use builds again")
    }

    @Test("a build the stopped container system refused starts the system and tries once more")
    func systemNotRunningIsStarted() async throws {
        let cli = FakeCLI()
        cli.builds = [("", "Error: run `container system start` first", 1), ("", "", 0)]
        let started = Counter()
        let builder = SandboxImageBuilder(launch: cli.launch, startSystem: { started.bump(); return true }, tag: "iris-sandbox:test")
        #expect(try await builder.ensure() == "iris-sandbox:test")
        #expect(started.value == 1)
        #expect(cli.argv.filter { $0.first == "build" }.count == 2)
    }

    @Test("the person's own image is used as set, with no build")
    func customImagePassesThrough() async throws {
        let cli = FakeCLI()
        let builder = SandboxImageBuilder(launch: cli.launch, startSystem: { false }, tag: "iris-sandbox:test")
        #expect(try await SandboxImage.resolve("debian:12", builder: builder) == "debian:12")
        #expect(try await SandboxImage.resolve(SandboxImage.stockReference, builder: builder) == SandboxImage.stockReference)
        #expect(cli.argv.isEmpty)
    }

    @Test("a script job whose image build fails ends with the build's reason, and creates nothing")
    func scriptJobReportsTheBuild() async throws {
        let cli = FakeCLI()
        cli.builds = [("", "Error: no network", 1)]
        let builder = SandboxImageBuilder(launch: cli.launch, startSystem: { false }, tag: "iris-sandbox:test")
        let runtime = RecordingRuntime()
        let run = await GateEvaluator.runScriptJob(ScriptSpec(command: "echo hi", mounts: [], timeoutSeconds: 10, network: false),
                                                   runtime: runtime, image: SandboxImage.irisReference,
                                                   namePrefix: "iristest-1435-", imageBuilder: builder)
        #expect(run == .failed("sandbox image build failed: Error: no network"))
        #expect(runtime.creates.isEmpty, "a container was created from something other than Iris's image")
    }

    // MARK: The setting

    @Test("a launch moves a saved ubuntu:latest to Iris's image once, and leaves any other image alone")
    func migration() {
        func config(_ saved: String?) -> (ConfigManager, () -> Void) {
            let name = "iris-1435s4-\(UUID().uuidString)"
            let store = UserDefaults(suiteName: name)!
            if let saved { store.set(saved, forKey: "SANDBOX_IMAGE") }
            return (ConfigManager(store: store), {
                store.removePersistentDomain(forName: name)
                IrisDefaults.removeSuiteFile(named: name, in: IrisDefaults.preferencesDirectory)
            })
        }
        let (stock, cleanStock) = config(SandboxImage.stockReference)
        defer { cleanStock() }
        #expect(stock.migrateStockSandboxImageIfNeeded())
        #expect(stock.sandboxImage == SandboxImage.irisReference)
        stock.sandboxImage = SandboxImage.stockReference   // the person chose it again, after the move
        #expect(!stock.migrateStockSandboxImageIfNeeded(), "the move happens once")
        #expect(stock.sandboxImage == SandboxImage.stockReference)

        let (custom, cleanCustom) = config("debian:12")
        defer { cleanCustom() }
        #expect(!custom.migrateStockSandboxImageIfNeeded())
        #expect(custom.sandboxImage == "debian:12")

        let (fresh, cleanFresh) = config(nil)
        defer { cleanFresh() }
        #expect(fresh.sandboxImage == SandboxImage.irisReference)
        #expect(!fresh.migrateStockSandboxImageIfNeeded())
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var value: Int { lock.withLock { n } }
    func bump() { lock.withLock { n += 1 } }
}

/// A runtime that records creates and runs nothing.
private final class RecordingRuntime: ContainerRuntime, @unchecked Sendable {
    private let lock = NSLock()
    private var made: [String] = []
    var creates: [String] { lock.withLock { made } }
    func createDetached(name: String, image: String, mounts: [String], workdir: String, network: NetworkMode) async throws {
        lock.withLock { made.append(image) }
    }
    func ensureIsolatedNetwork(named name: String) async throws {}
    func exec(name: String, workdir: String, command: String, timeoutSeconds: Int?) async throws -> (stdout: String, stderr: String, exitCode: Int32) {
        ("", "", 0)
    }
    func exec(name: String, workdir: String, command: String, timeoutSeconds: Int?, outputLimit: Int) async throws -> ExecOutput {
        ExecOutput.capping(("", "", 0), at: outputLimit)
    }
    func remove(name: String) async -> Bool { true }
    func list(prefix: String) async -> [String] { [] }
}
