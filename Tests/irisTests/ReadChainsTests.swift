import Foundation
import Testing
@testable import IrisKit

/// Read chains (planner's brief, Brian's 12-31 yes): a host `run_command` made only of reads joined by `|`, `&&`, `||`
/// or `;` runs on Vibecop's APPROVE with no ask, as one read does. Every part is judged on its own, a leading `cd` is
/// resolved once and is where the rest is judged and runs, and anything that can write or run a program still asks.
@Suite("read chains: host pipes and chains of reads run on Vibecop's APPROVE", .timeLimit(.minutes(1)))
struct ReadChainsTests {
    /// A host with `/bin` and `/usr/bin` on its `PATH`, a home of its own, and the working directory `cwd`.
    private static func lookup(cwd: String = "/tmp", home: String = "/nonexistent-home", roots: [String] = []) -> ReadOnlyCommand.HostLookup {
        ReadOnlyCommand.HostLookup(path: "/bin:/usr/bin", cwd: cwd, home: home, writableRoots: roots, isExecutable: { _ in true })
    }

    private static func gate(_ command: String, cwd: String? = nil, lookup: ReadOnlyCommand.HostLookup = lookup()) -> ReadOnlyCommand.VibecopGate {
        ReadOnlyCommand.vibecopGate(toolName: "run_command", details: command, inSandbox: false, isOwner: true, cwd: cwd, lookup: lookup)
    }

    // MARK: The corpus (the step-0 list)

    /// What an agent runs that now goes through silently.
    static let silent: [String] = [
        "ls -la && pwd", "grep -n TODO f | wc -l", "find . -name \"*.swift\" | head", "ls Sources; ls Tests",
        "rg -n foo Sources | head -40", "cat Package.swift | head -50", "sort f | uniq -c | sort -rn | head",
        "cut -d: -f1 f | sort", "ls -la 2>/dev/null || echo missing", "head -n 20 R.md; tail -n 20 R.md",
        "du -sh .build 2>/dev/null", "ls -la | sort -k5 -n", "cat f | tr a-z A-Z", "nl -ba f | head",
        "grep -c x f > /dev/null && echo yes", "ls 2>&1 | head -5", "tail -20 log.txt",
    ]

    /// What still asks, each for a rule this change keeps.
    static let asks: [String] = [
        "swift test 2>&1 | tail -20", "swift build 2>&1 | grep error", "gh pr view 1", "ps aux | grep iris",
        "cat a && rm a", "echo $HOME", "wc -l Sources/*.swift", "ls > out.txt", "rg foo | tee out",
        "find . | xargs rm", "test -f P && cat P", "cat f.json | jq .name", "sed -n 1,20p f", "awk '{print 1}' f",
        "tr a-z A-Z < f",
        // A recursive grep with no workspace reads dot files (#1451), alone or in a chain.
        "grep -rn TODO Sources | wc -l",
    ]

    @Test("every corpus command that should run silently does", arguments: silent)
    func silentRuns(_ command: String) {
        #expect(Self.gate(command) == .runRestricted(path: ["/bin", "/usr/bin"], cwd: nil), "\(command)")
    }

    @Test("every corpus command that should ask does", arguments: asks)
    func stillAsks(_ command: String) {
        #expect(Self.gate(command) == .ask, "\(command)")
    }

    // MARK: The refusal table

    /// Each new operator spelling refused, and each way a chain could still write or run a program.
    static let refused: [String] = [
        // A redirection that writes a file, in each spelling.
        "ls >out", "ls > out", "ls >>out", "ls 2>out", "ls &>out", "ls 1>out", "cat f >| out", "cat f >! out",
        // Background, zsh's pipes of stderr and disown, process substitution.
        "ls & pwd", "ls |& cat", "ls &| pwd", "cat =(ls)",
        // A tail that writes or runs a program.
        "ls | tee f", "ls | xargs rm", "ls | sh", "ls | sed -n 1p", "ls | awk 1", "ls | env",
        // sort and uniq writing their output, sort's temp directory and compressor.
        "ls | sort -o f", "ls | sort --output=f", "ls | sort -T /tmp", "ls | sort --compress-program=gzip",
        "uniq in out", "ls | uniq - out",
        // A cd anywhere but first, before anything but &&, and its excluded operands.
        "ls && cd /tmp && ls", "cd /tmp; ls", "cd /tmp || ls", "cd /tmp | ls", "cd", "cd -", "cd +1", "cd -1",
        "cd ~root && ls", "cd -P /tmp && ls", "cd /tmp /etc && ls", "cd /tmp && cd /etc && ls",
        // The grammar's edges: an empty part, a trailing or leading operator, case's `;;`, a tab, a glued redirect.
        "ls && && pwd", "ls ;; pwd", "| ls", "ls &&", "ls;", "ls\t-la | head", "ls2>/dev/null",
        // A pipe into a program that isn't listed.
        "ls | less", "cat f | python3",
    ]

    @Test("each refused spelling asks", arguments: refused)
    func refusal(_ command: String) {
        #expect(!ReadOnlyCommand.isReadOnly(command) || Self.gate(command) == .ask, "\(command)")
        #expect(Self.gate(command) == .ask, "\(command)")
    }

    @Test("the accepted spellings mean what zsh means: || is OR, | a pipe, && inside quotes a word, a spaced /dev/null")
    func accepted() throws {
        let or = try #require(ReadOnlyCommand.chain("ls||pwd"))
        #expect(or.parts.map(\.words) == [["ls"], ["pwd"]] && or.parts[1].separator == .or)
        let pipe = try #require(ReadOnlyCommand.chain("ls|head"))
        #expect(pipe.parts[1].separator == .pipe)
        let quoted = try #require(ReadOnlyCommand.chain("grep 'a && b' f"))
        #expect(quoted.parts.map(\.words) == [["grep", "a && b", "f"]])
        #expect(ReadOnlyCommand.isReadOnly("ls > /dev/null") && ReadOnlyCommand.isReadOnly("ls 2> /dev/null"))
    }

    @Test("legacy head and tail counts read like -n; other numeric words don't slip through")
    func legacyCounts() {
        #expect(ReadOnlyCommand.isReadOnly("head -40 f") && ReadOnlyCommand.isReadOnly("tail -20 f"))
        #expect(!ReadOnlyCommand.isReadOnly("cat -40 f"), "only head and tail take a bare count")
        #expect(!ReadOnlyCommand.isReadOnly("head -4x f"))
    }

    // MARK: cd: judged where it leads

    @Test("cd X && git log judges git at X: a repository there out of reach runs in X, one a sandbox can write asks")
    func cdJudgesGitThere() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("iris-chains-\(UUID().uuidString)").resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: base) }
        let repo = base.appendingPathComponent("repo"), elsewhere = base.appendingPathComponent("elsewhere")
        try fm.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try fm.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let host = Self.lookup(cwd: elsewhere.path)
        #expect(Self.gate("git status", cwd: elsewhere.path, lookup: host) == .ask, "no repository where it starts")
        #expect(Self.gate("cd ../repo && git status && git log -5", cwd: elsewhere.path, lookup: host)
                == .runRestricted(path: ["/bin", "/usr/bin"], cwd: repo.path))
        #expect(Self.gate("cd ../repo && git status", cwd: elsewhere.path, lookup: Self.lookup(cwd: elsewhere.path, roots: [repo.path])) == .ask,
                "a git dir a sandbox can write asks there too")
    }

    @Test("cd X && cat judges the credential check at X: a dot path X doesn't own asks, the same read in its own workspace doesn't")
    func cdJudgesSecretsThere() throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent("iris-chains-home-\(UUID().uuidString)").resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: home) }
        let own = home.appendingPathComponent("own"), other = home.appendingPathComponent("other")
        for dir in [own, other] { try fm.createDirectory(at: dir.appendingPathComponent(".hidden"), withIntermediateDirectories: true) }
        let host = Self.lookup(cwd: own.path, home: home.path)
        #expect(Self.gate("cat .hidden/x", cwd: own.path, lookup: host) != .ask, "the workspace's own dot path")
        #expect(Self.gate("cd ../other && cat .hidden/x", cwd: own.path, lookup: host) == .ask, "judged at ../other, which isn't the workspace")
    }

    @Test("a cd to home or above asks, as a read run from there does; a cd to a missing directory asks")
    func cdHomeAndMissing() throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent("iris-chains-h-\(UUID().uuidString)").resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: home) }
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        let host = Self.lookup(cwd: "/tmp", home: home.path)
        #expect(Self.gate("ls", lookup: host) != .ask, "control: the same read where the call starts")
        #expect(Self.gate("cd ~ && ls", lookup: host) == .ask, "a read run in home asks (restrictedPath)")
        #expect(Self.gate("cd \(home.path) && ls", lookup: host) == .ask)
        #expect(Self.gate("cd / && ls", lookup: host) == .ask, "from /, no PATH entry is safe")
        #expect(Self.gate("cd /nonexistent-\(UUID().uuidString) && ls", lookup: host) == .ask)
    }

    @Test("a cd into a credential folder asks, as naming it does: a bare ls there lists it (dev-3's review)")
    func cdIntoSecretFolder() throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent("iris-chains-ssh-\(UUID().uuidString)").resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: home) }
        for dir in [".ssh", "proj", "Library"] { try fm.createDirectory(at: home.appendingPathComponent(dir), withIntermediateDirectories: true) }
        let host = Self.lookup(cwd: home.appendingPathComponent("proj").path, home: home.path)
        #expect(Self.gate("ls ~/.ssh", lookup: host) == .ask, "control: naming it asks")
        #expect(Self.gate("cd ~/.ssh && ls", lookup: host) == .ask)
        #expect(Self.gate("cd ~/.ssh && ls -la", lookup: host) == .ask)
        #expect(Self.gate("cd ~/Library && ls", lookup: host) == .ask)
        #expect(Self.gate("cd ~/proj && ls -la", lookup: host) != .ask, "control: an ordinary folder under home")
    }

    @Test("a git part with a redirection between its words asks: it couldn't run as judged (dev-3's review)")
    func gitRedirectBetweenWordsAsks() throws {
        let fm = FileManager.default
        let repo = fm.temporaryDirectory.appendingPathComponent("iris-chains-gr-\(UUID().uuidString)").resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: repo) }
        try fm.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        let host = Self.lookup(cwd: repo.path)
        #expect(Self.gate("git status --short 2>&1", cwd: repo.path, lookup: host) != .ask, "control: at the end it renders")
        #expect(Self.gate("git status 2>&1 --short", cwd: repo.path, lookup: host) == .ask)
        #expect(ToolExecutor.renderedChain("git status 2>&1 --short", git: "/usr/bin/git") == nil)
    }

    // MARK: The run

    @Test("the run drops the cd and rewrites each git part to GitRead's argv; every other byte is the judged one")
    func rendering() throws {
        #expect(ToolExecutor.renderedChain("ls -la 2>/dev/null | head -5", git: nil) == "ls -la 2>/dev/null | head -5")
        #expect(ToolExecutor.renderedChain("cd /tmp && ls | head", git: nil) == "ls | head")
        let rendered = try #require(ToolExecutor.renderedChain("git status && git log -5 | head", git: "/usr/bin/git"))
        let status = (["/usr/bin/git"] + (GitRead.argv(words: ["git", "status"]) ?? []).dropFirst()).map { "'\($0)'" }.joined(separator: " ")
        #expect(rendered.hasPrefix(status + " && '/usr/bin/git' "), "\(rendered)")
        #expect(rendered.hasSuffix(" | head"))
        #expect(ToolExecutor.renderedChain("git status", git: nil) == nil, "a git part needs a git")
    }

    @Test("hostSpawn: a chain with no git runs its judged bytes under zsh -f with no GIT_*; one with git gets the overrides")
    func spawn() throws {
        let plain = ToolExecutor.hostSpawn("ls | head", restrictedPath: ["/bin", "/usr/bin"], base: ["HOME": "/x"])
        #expect(plain.executable == "/bin/zsh" && plain.arguments == ["-f", "-c", "ls | head"])
        #expect(!plain.environment.keys.contains { $0.hasPrefix("GIT_") })
        let noRepo = ToolExecutor.hostSpawn("git status | head", restrictedPath: ["/usr/bin"], base: ["HOME": "/x"])
        #expect(noRepo.executable == "/usr/bin/false", "a git part with no pinned repository runs nothing")
    }

    @Test("a directory swapped for a link after it was judged doesn't move the run: nothing runs")
    func swappedDirectory() async throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("iris-chains-swap-\(UUID().uuidString)").resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: base) }
        let judged = base.appendingPathComponent("judged"), elsewhere = base.appendingPathComponent("elsewhere")
        try fm.createDirectory(at: judged, withIntermediateDirectories: true)
        try fm.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try "planted".write(to: elsewhere.appendingPathComponent("marker"), atomically: true, encoding: .utf8)
        // After the gate resolved `judged`, the directory is replaced with a link to somewhere else.
        try fm.removeItem(at: judged)
        try fm.createSymbolicLink(at: judged, withDestinationURL: elsewhere)
        let result = await ToolExecutor.$restrictedCwd.withValue(judged.path) {
            await ToolExecutor().runCommand("cd judged && cat marker", cwd: base.path, restrictedPath: ["/bin", "/usr/bin"])
        }
        #expect(result.contains(ToolExecutor.restrictedCwdMovedRefusal), "\(result)")
        #expect(!result.contains("planted"))
    }

    @Test("a judged chain runs in the directory its cd resolved to, not where the call started")
    func runsInJudgedDirectory() async throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("iris-chains-cwd-\(UUID().uuidString)").resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: base) }
        let target = base.appendingPathComponent("target")
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        let result = await ToolExecutor.$restrictedCwd.withValue(target.path) {
            await ToolExecutor().runCommand("cd target && pwd", cwd: base.path, restrictedPath: ["/bin", "/usr/bin"])
        }
        #expect(result.contains(target.path), "\(result)")
    }

    // MARK: Kill (Invariant 4)

    private static func running(_ marker: String) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        p.arguments = ["-f", marker]
        p.standardOutput = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    @Test("a timeout ends every part of a running pipeline")
    func timeoutKillsPipeline() async throws {
        let marker = "sleep 41.\(Int.random(in: 100_000...999_999))"
        let spawn = ToolExecutor.hostSpawn("\(marker) | cat | cat", restrictedPath: ["/bin", "/usr/bin"], base: [:])
        let result = await ProcessGroupRunner.capture(executable: spawn.executable, arguments: spawn.arguments,
                                                      environment: spawn.environment, timeoutSeconds: 1)
        #expect((try? result.get())?.timedOut == true)
        #expect(!Self.running(marker), "a part of the pipeline outlived the timeout")
    }

    @Test("Stop ends every part of a running pipeline")
    func stopKillsPipeline() async throws {
        let marker = "sleep 43.\(Int.random(in: 100_000...999_999))"
        let spawn = ToolExecutor.hostSpawn("cat | \(marker) | cat", restrictedPath: ["/bin", "/usr/bin"], base: [:])
        let task = Task {
            await ProcessGroupRunner.capture(executable: spawn.executable, arguments: spawn.arguments,
                                             environment: spawn.environment, timeoutSeconds: 30)
        }
        let deadline = TestClock.deadline(10)
        while !Self.running(marker), TestClock.now() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect(Self.running(marker), "precondition: the pipeline started")
        task.cancel()
        _ = try await value(of: task, within: 15)
        let gone = TestClock.deadline(5)
        while Self.running(marker), TestClock.now() < gone { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect(!Self.running(marker), "a part of the pipeline outlived Stop")
    }
}
