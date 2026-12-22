import Foundation
import Testing
@testable import IrisKit

/// #1534 S4 (planner): every host command in a role conversation runs in `JudgedSandbox`, whatever approved it; an
/// owner's own conversation doesn't. The shared `/private/tmp` is the probe: neither the workspace nor the user-wide
/// temporary directory, so a boxed write there is refused and an unboxed one lands.
@Suite("A role conversation's host commands run in the sandbox (#1534 S4)", JudgedSandboxSkip.trait("RoleSandboxTests"),
       .timeLimit(.minutes(1)))
struct RoleSandboxTests {
    private struct Workspace {
        let root: URL
        init() throws {
            let made = FileManager.default.temporaryDirectory.appendingPathComponent("iris-rolebox-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
            root = URL(fileURLWithPath: IrisPaths.realPath(made.path))
        }
        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    private func executor(role: Bool, workspace: String?) -> ToolExecutor {
        var executor = ToolExecutor()
        executor.isRoleConversation = { _ in role }
        executor.roleWorkspace = { _ in workspace }
        executor.roleShimDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("iris-rolebox-shims-\(UUID().uuidString)")
        return executor
    }

    private func sharedProbe() -> String { "/private/tmp/iris-rolebox-\(UUID().uuidString.prefix(8))" }

    @Test("a role conversation's command is boxed: its workspace is writable, the shared /private/tmp isn't")
    func roleCommandIsBoxed() async throws {
        let ws = try Workspace(); defer { ws.remove() }
        let probe = sharedProbe(); defer { unlink(probe) }
        // Whatever approved it: the approval source reaches runCommand only as `judgedRun`, which is unset here, as it
        // is for an Inbox "Run it" or an allowlist rule.
        let out = await executor(role: true, workspace: ws.root.path)
            .runCommand("print in > \(ws.root.path)/in; print out > \(probe)", cwd: ws.root.path, conversationId: UUID())
        #expect(FileManager.default.fileExists(atPath: ws.root.appendingPathComponent("in").path), "\(out)")
        #expect(!FileManager.default.fileExists(atPath: probe), "a boxed write reached /private/tmp: \(out)")
    }

    @Test("an owner's own conversation isn't boxed: the same write to /private/tmp lands")
    func ownerCommandIsNotBoxed() async throws {
        let ws = try Workspace(); defer { ws.remove() }
        let probe = sharedProbe(); defer { unlink(probe) }
        let out = await executor(role: false, workspace: nil).runCommand("print out > \(probe)", cwd: ws.root.path, conversationId: UUID())
        #expect(FileManager.default.fileExists(atPath: probe), "an owner's command was boxed: \(out)")
    }

    @Test("a boxed run's TMPDIR is one made for it, inside the user-wide one, and gone when the run returns (dev-2)")
    func runTemporaryDirectoryIsMadeAndRemoved() async throws {
        let ws = try Workspace(); defer { ws.remove() }
        let out = await executor(role: true, workspace: ws.root.path)
            .runCommand("print x > \"$TMPDIR/f\" && print -r -- \"TMP=$TMPDIR\"", cwd: ws.root.path, conversationId: UUID())
        let line = try #require(out.components(separatedBy: "\n").first { $0.hasPrefix("TMP=") }, "\(out)")
        let tmp = String(line.dropFirst(4))
        let root = IrisPaths.realPath(NSTemporaryDirectory())
        #expect(IrisPaths.realPath(tmp).hasPrefix(root + "/iris-run-"), "made by makeRunTemporaryDirectory: \(tmp)")
        #expect(!FileManager.default.fileExists(atPath: tmp), "removed when the run returned")
    }

    @Test("inside the box the run is marked, and git runs with the role's overrides last")
    func boxedRunIsMarkedWithOverrides() async throws {
        let ws = try Workspace(); defer { ws.remove() }
        let out = await executor(role: true, workspace: ws.root.path)
            .runCommand("print -r -- \"S=$IRIS_SANDBOXED\"; git config core.hooksPath; git config core.fsmonitor", cwd: ws.root.path,
                        conversationId: UUID())
        #expect(out.contains("S=1") && out.contains("/dev/null") && out.contains("false"), "\(out)")
    }

    // MARK: #1837: the profile's "GitHub and network" switch

    private static let fakeToken = "ghp_TEST_not_a_real_token_1837"

    /// A role executor with the switch as given (`switchOn` is the GitHub switch), and the turn's owner and guest facts.
    private func gitHubExecutor(workspace: String, switchOn: Bool, mode: AgentProfile.RoleNetwork? = nil, owner: Bool = true,
                                guest: Bool = false) -> ToolExecutor {
        var executor = executor(role: true, workspace: workspace)
        let mode = mode ?? (switchOn ? .github : .off)
        executor.roleNetworkSwitch = { _ in mode }
        executor.isOwnerTurn = { _ in owner }
        executor.isGuestOriginTurn = { _ in guest }
        executor.gitHubToken = { Self.fakeToken }
        return executor
    }

    /// What the box gave the command: its token, git's github.com credential, an outside connect's curl status.
    private static let probe = """
        print -r -- "TOKEN=${GH_TOKEN:-none}"
        print -r -- "REVERSED=$(print -rn -- "${GH_TOKEN:-none}" | /usr/bin/rev)"
        print -r -- "GHDIR=${GH_CONFIG_DIR:-none}"
        printf 'protocol=https\\nhost=github.com\\n\\n' | git credential fill 2>/dev/null | grep '^password=' | sed 's/^/GITHUB_/'
        printf 'protocol=https\\nhost=example.com\\n\\n' | git credential fill 2>/dev/null | grep '^password=' | sed 's/^/OTHER_/'
        /usr/bin/curl -sS --connect-timeout 1 -o /dev/null http://192.0.2.1:9 2>/dev/null; print -r -- "CURL=$?"
        """

    @Test("switch on, on an owner turn: the token, git's credential for github.com alone, gh's own config folder, and the network")
    func switchOnOwnerTurn() async throws {
        let ws = try Workspace(); defer { ws.remove() }
        let out = await gitHubExecutor(workspace: ws.root.path, switchOn: true)
            .runCommand(Self.probe, cwd: ws.root.path, conversationId: UUID())
        // The token reaches the command (its reversed spelling shows it), and a plain print of it comes out of the result
        // in its place; a convenience, not a boundary, as the reversed print shows (the planner's call).
        #expect(out.contains("REVERSED=\(String(Self.fakeToken.reversed()))"), "\(out)")
        #expect(!out.contains(Self.fakeToken), "a plain print is scrubbed: \(out)")
        #expect(out.contains("TOKEN=\(ToolExecutor.roleTokenPlaceholder)"), "\(out)")
        #expect(out.contains("GITHUB_password=\(ToolExecutor.roleTokenPlaceholder)"), "git's https credential for github.com: \(out)")
        #expect(!out.contains("OTHER_password="), "no credential for another host: \(out)")
        #expect(out.contains("GHDIR=") && !out.contains("GHDIR=none") && !out.contains(".config/gh"), "\(out)")
        #expect(out.contains("CURL=28"), "an outside address is let through, then times out: \(out)")
    }

    @Test("switch off, a guest- or peer-steered turn, or a turn that isn't the owner's: no token, no credential, no network")
    func otherwiseNothing() async throws {
        let ws = try Workspace(); defer { ws.remove() }
        for (label, executor) in [("off", gitHubExecutor(workspace: ws.root.path, switchOn: false)),
                                  ("guest", gitHubExecutor(workspace: ws.root.path, switchOn: true, guest: true)),
                                  ("not the owner's", gitHubExecutor(workspace: ws.root.path, switchOn: true, owner: false))] {
            let out = await executor.runCommand(Self.probe, cwd: ws.root.path, conversationId: UUID())
            #expect(out.contains("TOKEN=none") && out.contains("GHDIR=none"), "\(label): \(out)")
            #expect(!out.contains(Self.fakeToken), "\(label): \(out)")
            #expect(out.contains("CURL=7"), "\(label): refused by the sandbox at once: \(out)")
        }
    }

    @Test("the network switch alone, on an owner turn: the network, and no token or credential even with one stored")
    func networkSwitchAlone() async throws {
        let ws = try Workspace(); defer { ws.remove() }
        let out = await gitHubExecutor(workspace: ws.root.path, switchOn: false, mode: .network)
            .runCommand(Self.probe, cwd: ws.root.path, conversationId: UUID())
        #expect(out.contains("TOKEN=none"), "\(out)")
        #expect(!out.contains(Self.fakeToken) && !out.contains("GITHUB_password="), "\(out)")
        #expect(out.contains("CURL=28"), "an outside address is let through, then times out: \(out)")
        let guest = await gitHubExecutor(workspace: ws.root.path, switchOn: false, mode: .network, guest: true)
            .runCommand(Self.probe, cwd: ws.root.path, conversationId: UUID())
        #expect(guest.contains("CURL=7"), "a guest-steered turn gets no network from it either: \(guest)")
    }

    @Test("the switch's seams unwired fail closed: no token and no network")
    func unwiredFailsClosed() async throws {
        let ws = try Workspace(); defer { ws.remove() }
        var unwired = executor(role: true, workspace: ws.root.path)
        unwired.roleNetworkSwitch = { _ in .github }
        unwired.gitHubToken = { Self.fakeToken }   // isOwnerTurn and isGuestOriginTurn left nil
        let out = await unwired.runCommand(Self.probe, cwd: ws.root.path, conversationId: UUID())
        #expect(out.contains("TOKEN=none") && out.contains("CURL=7"), "\(out)")
    }

    @Test("a startup file's export reaches a role command without the switch, and not with it (the planner's #1843 review)")
    func startupFilesOnlyWithoutNetwork() async throws {
        let ws = try Workspace(); defer { ws.remove() }
        // A ZDOTDIR of the test's own stands in for the person's home, whose ~/.zshenv a test mustn't write.
        let dot = ws.root.appendingPathComponent("dot")
        try FileManager.default.createDirectory(at: dot, withIntermediateDirectories: true)
        try "export STARTUP_TOKEN=from-zshenv\n".write(to: dot.appendingPathComponent(".zshenv"), atomically: true, encoding: .utf8)
        let shims = FileManager.default.temporaryDirectory.appendingPathComponent("iris-rolebox-shims-\(UUID().uuidString)")
        func run(_ github: ToolExecutor.RoleGitHub?) async throws -> String {
            let spawned = (executable: "/bin/zsh", arguments: ["-c", #"print -r -- "STARTUP=${STARTUP_TOKEN:-none}""#],
                           environment: ["PATH": "/usr/bin:/bin", "ZDOTDIR": dot.path])
            guard case .boxed(let spawn, let run) = ToolExecutor.roleBox(spawned, workspace: ws.root.path, routingPath: nil,
                                                                          shims: shims, github: github) else {
                Issue.record("the role box refused"); return ""
            }
            defer { try? FileManager.default.removeItem(at: run) }
            let out = try await ProcessGroupRunner.capture(executable: spawn.executable, arguments: spawn.arguments,
                                                           environment: spawn.environment, currentDirectory: ws.root.path,
                                                           timeoutSeconds: 20).get()
            return String(decoding: out.stdout, as: UTF8.self)
        }
        #expect(try await run(nil).contains("STARTUP=from-zshenv"), "the case is real without the switch")
        #expect(try await run(.init(token: "ghp_fake")).contains("STARTUP=none"), "no startup file with the network")
    }

    @Test("the no-network fetch hint isn't added to a box that had the network (#1837)")
    func fetchHintOnlyWithoutNetwork() async throws {
        let ws = try Workspace(); defer { ws.remove() }
        let failed = "print 'Fetching https://github.com/acme/widget.git'; print 'error: Failed to clone repository https://github.com/acme/widget.git'"
        let off = await gitHubExecutor(workspace: ws.root.path, switchOn: false).runCommand(failed, cwd: ws.root.path, conversationId: UUID())
        #expect(off.contains("`vcs resolve`"), "\(off)")
        let on = await gitHubExecutor(workspace: ws.root.path, switchOn: true).runCommand(failed, cwd: ws.root.path, conversationId: UUID())
        #expect(!on.contains("no network"), "\(on)")
    }

    @Test("a role conversation with no workspace runs nothing")
    func noWorkspaceRunsNothing() async throws {
        let ws = try Workspace(); defer { ws.remove() }
        let marker = ws.root.appendingPathComponent("ran").path
        let out = await executor(role: true, workspace: nil).runCommand("print x > \(marker)", cwd: ws.root.path, conversationId: UUID())
        #expect(out.contains(ToolExecutor.roleWithoutWorkspaceRefusal))
        #expect(!FileManager.default.fileExists(atPath: marker))
    }

    @Test("a workspace at home or above, or holding a startup folder, is refused before anything runs (dev-2, #611)")
    func homeLikeWorkspaceIsRefused() {
        let shims = FileManager.default.temporaryDirectory.appendingPathComponent("iris-rolebox-shims-\(UUID().uuidString)")
        for workspace in [NSHomeDirectory(), "/Users", (NSHomeDirectory() as NSString).appendingPathComponent("Library")] {
            guard case .refused(let why) = ToolExecutor.roleBox((executable: "/usr/bin/true", arguments: [], environment: [:]),
                                                                workspace: workspace, routingPath: nil, shims: shims) else {
                Issue.record("\(workspace) was boxed as a writable root"); continue
            }
            #expect(why.contains("can't be the sandbox's writable root"), "\(workspace): \(why)")
        }
    }

    @Test("the person's home-write opt-in doesn't lift the refusal for a role conversation (planner)")
    func homeOptInDoesNotLiftTheRoleRefusal() async {
        let home = NSHomeDirectory()
        let out = await executor(role: true, workspace: home)
            .runCommand("true", cwd: home, conversationId: UUID(), homeWritableOptIn: home)
        #expect(out.contains("can't be the sandbox's writable root") && out.contains("dedicated clone"), "\(out)")
    }

    @Test("roleBox re-applies the role's git overrides only where they aren't last already, and names the identity files")
    func roleBoxShape() throws {
        let ws = try Workspace(); defer { ws.remove() }
        let shims = FileManager.default.temporaryDirectory.appendingPathComponent("iris-rolebox-shims-\(UUID().uuidString)")
        let routing = ws.root.appendingPathComponent("git-identity-routing-x").path, fragment = ws.root.appendingPathComponent("git-identity").path
        for path in [routing, fragment] { try "[user]\n".write(toFile: path, atomically: true, encoding: .utf8) }
        let restricted = ReadOnlyCommand.restrictedEnvironment(path: ["/usr/bin", "/bin"], base: ["HOME": NSHomeDirectory(), "TMPDIR": "/x"])
        guard case .boxed(let boxed, let run) = ToolExecutor.roleBox((executable: "/bin/zsh", arguments: ["-f", "-c", "true"], environment: restricted),
                                                                     workspace: ws.root.path, routingPath: routing, shims: shims) else {
            Issue.record("not boxed"); return
        }
        defer { try? FileManager.default.removeItem(at: run) }
        #expect(boxed.environment["TMPDIR"] == run.path, "the per-run TMPDIR, set after the restricted environment dropped it")
        #expect(ToolExecutor.endsWithGitConfig(ToolExecutor.roleGitOverrides, boxed.environment))
        #expect(boxed.arguments.contains("READ0=\(IrisPaths.realPath(fragment))") && boxed.arguments.contains("READ1=\(IrisPaths.realPath(routing))"))
        // Already last: not appended twice.
        let forced = ToolExecutor.appendingGitConfig(ToolExecutor.roleGitOverrides, to: [:])
        guard case .boxed(let again, let run2) = ToolExecutor.roleBox((executable: "/usr/bin/true", arguments: [], environment: forced),
                                                                      workspace: ws.root.path, routingPath: nil, shims: shims) else {
            Issue.record("not boxed"); return
        }
        defer { try? FileManager.default.removeItem(at: run2) }
        #expect(again.environment["GIT_CONFIG_COUNT"] == String(ToolExecutor.roleGitOverrides.count))
    }

    @Test("a judged commit in a role's workspace carries the Iris identity, through the judged branch and the box (planner (a))")
    func judgedCommitAuthorIsIris() async throws {
        let ws = try Workspace(); defer { ws.remove() }
        let git = { (args: [String]) throws in
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/git"); p.arguments = args; p.currentDirectoryURL = ws.root
            try p.run(); p.waitUntilExit()
        }
        try git(["init", "-q"]); try git(["remote", "add", "origin", "https://github.com/acme/widget.git"])
        let fragment = ws.root.appendingPathComponent("identity").path, routing = ws.root.appendingPathComponent("routing").path
        try GitIdentityEnvironment.fragmentContents(login: "iris-bot", accountId: 7).write(toFile: fragment, atomically: true, encoding: .utf8)
        try GitIdentityEnvironment.routingContents(repos: ["acme/widget"], identityFragmentPath: fragment)
            .write(toFile: routing, atomically: true, encoding: .utf8)
        let judged = ToolExecutor.JudgedRun(path: ["/usr/bin", "/bin"], workspace: ws.root.path)
        let spawned = ToolExecutor.hostSpawn("print x > f && git add f && git commit -qm one && git log -1 --format=%an",
                                             restrictedPath: nil, base: ProcessInfo.processInfo.environment,
                                             gitIdentityRepos: ["acme/widget"], gitIdentityRoutingPath: routing, judged: judged)
        let shims = FileManager.default.temporaryDirectory.appendingPathComponent("iris-rolebox-shims-\(UUID().uuidString)")
        guard case .boxed(let boxed, let run) = ToolExecutor.roleBox(spawned, workspace: ws.root.path, routingPath: routing, shims: shims) else {
            Issue.record("not boxed"); return
        }
        defer { try? FileManager.default.removeItem(at: run) }
        let out = try await ProcessGroupRunner.capture(executable: boxed.executable, arguments: boxed.arguments, environment: boxed.environment,
                                                       currentDirectory: ws.root.path, timeoutSeconds: 30).get()
        let author = String(decoding: out.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(author == GitHubProxyClient.commitIdentity(login: "iris-bot", accountId: 7).name,
                "\(author) / \(String(decoding: out.stderr, as: UTF8.self))")
    }

    /// A plain clone of a local "origin" whose main has moved, fetched outside the box as `vcs fetch` does, with branches
    /// for each case: what a role's rebase, merge and cherry-pick start from.
    private func rebaseFixture() throws -> (ws: Workspace, run: @Sendable (String) async -> String) {
        let ws = try Workspace()
        let origin = ws.root.appendingPathComponent("origin.git").path, seed = ws.root.appendingPathComponent("seed").path
        let clone = ws.root.appendingPathComponent("clone").path
        let script = """
        set -e; g() { git -c user.name=t -c user.email=t@t -c init.defaultBranch=main "$@"; }
        g init -q --bare \(origin); g clone -q \(origin) \(seed) 2>/dev/null; cd \(seed)
        for f in a b c; do print base > $f.txt; done; g add .; g commit -qm base; g push -q origin main
        cd ..; g clone -q \(origin) \(clone); cd \(seed); print main-a > a.txt; print main-c > c.txt; g commit -qam moves; g push -q origin main
        cd \(clone); g checkout -q -b clean; print t > b.txt; g commit -qam clean
        g checkout -q -b conflict main; print t-a > a.txt; g commit -qam conflict
        g checkout -q -b conflict2 main; print t2 > a.txt; g commit -qam conflict2
        g checkout -q -b pick main; print p > d.txt; g add d.txt; g commit -qm pick
        g checkout -q -b merging main; print m > e.txt; g add e.txt; g commit -qm merging
        g fetch -q origin
        """
        let setup = Process(); setup.executableURL = URL(fileURLWithPath: "/bin/zsh"); setup.arguments = ["-f", "-c", script]
        try setup.run(); setup.waitUntilExit()
        let executor = executor(role: true, workspace: clone)
        let env = "export GIT_EDITOR=true GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t; "
        return (ws, { command in await executor.runCommand(env + command, cwd: clone, conversationId: UUID()) })
    }

    @Test("in the box a role rebases (clean, conflict then continue, conflict then abort), merges and cherry-picks")
    func rebaseMergeAndPickRunBoxed() async throws {
        let (ws, run) = try rebaseFixture(); defer { ws.remove() }
        for (name, command) in [
            ("rebase clean", "git checkout -q clean && git rebase -q origin/main && print OK"),
            ("rebase conflict, continue", "git checkout -q conflict && { git rebase -q origin/main; true; } && print r > a.txt && git add a.txt && git rebase --continue && print OK"),
            ("rebase conflict, abort", "git checkout -q conflict2 && { git rebase -q origin/main; true; } && git rebase --abort && print OK"),
            ("merge with conflict, commit", "git checkout -q conflict2 && { git merge -q origin/main; true; } && print r > a.txt && git add a.txt && git commit -q --no-edit && print OK"),
            ("merge clean", "git checkout -q merging && git merge -q --no-edit origin/main && print OK"),
            ("cherry-pick", "git checkout -q --detach origin/main && git cherry-pick pick && print OK"),
        ] {
            let out = await run(command)
            #expect(out.contains("OK") && !out.contains("not permitted"), "\(name): \(out)")
        }
    }

    @Test("a role branches from origin/main without writing .git/config, which stays unwritable")
    func branchFromRemoteWritesNoConfig() async throws {
        let (ws, run) = try rebaseFixture(); defer { ws.remove() }
        let out = await run("git checkout -q -b agent/dev-a/1-x origin/main && print OK; git config --get branch.agent/dev-a/1-x.merge || print NO-UPSTREAM")
        #expect(out.contains("OK") && out.contains("NO-UPSTREAM"), "\(out)")
        let config = await run("git config core.editor vim && print WROTE")
        #expect(!config.contains("WROTE"), "config is still unwritable: \(config)")
    }

    @Test("a rebase todo's exec runs boxed: its write outside the workspace is refused")
    func plantedRebaseExecRunsBoxed() async throws {
        let (ws, run) = try rebaseFixture(); defer { ws.remove() }
        let probe = sharedProbe(); defer { unlink(probe) }
        let out = await run("git checkout -q --detach origin/main && git rebase -q --exec 'print planted > \(probe)' HEAD~1")
        #expect(!FileManager.default.fileExists(atPath: probe), "the exec escaped the box: \(out)")
        #expect(out.contains("not permitted"), "the exec ran, and was refused: \(out)")
    }

    @Test("a boxed SwiftPM that had to fetch gets a hint naming vcs resolve, and the owner only for a new dependency; nothing else does")
    func fetchHint() {
        let failed = "Fetching https://github.com/acme/widget.git\nerror: Failed to clone repository https://github.com/acme/widget.git"
        let hint = ToolExecutor.roleBoxFetchHint(failed) ?? ""
        #expect(hint.contains("`vcs resolve`") && hint.contains("NEW dependency") && hint.contains("swift package resolve"), "\(hint)")
        #expect(ToolExecutor.roleBoxFetchHint("Fetching https://x\nok") == nil)
        #expect(ToolExecutor.roleBoxFetchHint("error: Failed to clone repository x") == nil)
    }

    /// The app's own environment without anything named like a secret, so each test's own are the only ones there.
    private static let cleanInherited = ProcessInfo.processInfo.environment.filter { !ToolExecutor.isInheritedSecretName($0.key) }
    private static let marker = "never-printed-\(UUID().uuidString)"

    @Test("a failed role command's result names what it was denied, sorted, once and never a value; the command doesn't see them (#1846)")
    func withheldNamed() async throws {
        let ws = try Workspace(); defer { ws.remove() }
        var executor = executor(role: true, workspace: ws.root.path)
        executor.inheritedEnvironment = Self.cleanInherited.merging(["NPM_TOKEN": Self.marker, "GH_TOKEN": Self.marker + "-gh",
                                                                     "AWS_PROFILE": Self.marker + "-aws"]) { $1 }
        let out = await executor.runCommand("print -r -- \"T=${NPM_TOKEN:-none} G=${GH_TOKEN:-none}\"; exit 3", cwd: ws.root.path,
                                            conversationId: UUID())
        #expect(out.contains("T=none G=none"), "a withheld variable reached the command: \(out)")
        #expect(out.hasSuffix("\n\n[env] withheld from this sandboxed command: AWS_PROFILE, GH_TOKEN, NPM_TOKEN (secret-named; see docs/loops.md)"),
                "\(out)")
        #expect(out.components(separatedBy: "[env] withheld").count == 2, "said more than once: \(out)")
        #expect(!out.contains(Self.marker), "a value was printed: \(out)")
    }

    @Test("a command that exited 0, nothing withheld, or an owner's own conversation: no line (#1846)")
    func nothingWithheld() async throws {
        let ws = try Workspace(); defer { ws.remove() }
        // Brian's review: a successful command didn't miss what was withheld, so it carries no line.
        var succeeded = executor(role: true, workspace: ws.root.path)
        succeeded.inheritedEnvironment = Self.cleanInherited.merging(["NPM_TOKEN": Self.marker]) { $1 }
        let ok = await succeeded.runCommand("print ok", cwd: ws.root.path, conversationId: UUID())
        #expect(ok.contains("ok") && !ok.contains("[env]"), "\(ok)")
        var role = executor(role: true, workspace: ws.root.path)
        role.inheritedEnvironment = Self.cleanInherited
        let boxed = await role.runCommand("print failed; exit 1", cwd: ws.root.path, conversationId: UUID())
        #expect(boxed.contains("failed") && !boxed.contains("[env]"), "\(boxed)")
        var owner = executor(role: false, workspace: nil)
        owner.inheritedEnvironment = Self.cleanInherited.merging(["NPM_TOKEN": Self.marker]) { $1 }
        let own = await owner.runCommand("print -r -- \"T=${NPM_TOKEN:-none}\"; exit 1", cwd: ws.root.path, conversationId: UUID())
        #expect(own.contains("T=\(Self.marker)") && !own.contains("[env]"), "an owner's command keeps its environment: \(own)")
    }

    @Test("with the switch on, its own GH_TOKEN and GH_CONFIG_DIR aren't called withheld; another inherited secret still is")
    func switchSuppliedNotWithheld() async throws {
        let ws = try Workspace(); defer { ws.remove() }
        var executor = gitHubExecutor(workspace: ws.root.path, switchOn: true)
        executor.inheritedEnvironment = Self.cleanInherited.merging(["GH_TOKEN": Self.marker, "GH_CONFIG_DIR": "/Users/x/.config/gh",
                                                                     "NPM_TOKEN": Self.marker]) { $1 }
        let out = await executor.runCommand("print -r -- \"G=${#GH_TOKEN}\"; exit 2", cwd: ws.root.path, conversationId: UUID())
        #expect(out.hasSuffix("\n\n[env] withheld from this sandboxed command: NPM_TOKEN (secret-named; see docs/loops.md)"), "\(out)")
        #expect(out.contains("G=\(Self.fakeToken.count)"), "the switch's own token, not the inherited one: \(out)")
        #expect(!out.contains(Self.marker), "\(out)")
    }

    @Test("the notice is names only, sorted, and nil for an environment with nothing to withhold (#1846)")
    func withheldNotice() {
        #expect(ToolExecutor.withheldNotice(["PATH": "/bin", "TOKENIZERS_PARALLELISM": "false"]) == nil)
        let line = ToolExecutor.withheldNotice(["PATH": "/bin", "ZED_API_KEY": Self.marker, "DB_PASSWORD": Self.marker]) ?? ""
        #expect(line == "\n\n[env] withheld from this sandboxed command: DB_PASSWORD, ZED_API_KEY (secret-named; see docs/loops.md)")
        #expect(!line.contains(Self.marker))
    }

    // MARK: #1837, the minder's review: fetch in the workspace, clones in the session's checkout folder

    /// Runs `script` outside any box, for a fixture.
    private func unboxed(_ script: String, in dir: URL) async throws -> String {
        let out = try await ProcessGroupRunner.capture(executable: "/bin/zsh", arguments: ["-f", "-c", script], environment:
            // No global or system git config: CI's git defaults to `master` and this Mac's to `main`, and a bare
            // repository whose HEAD names a missing branch clones empty, exit 0 (the CI failure at 581c4887).
            ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"],
            currentDirectory: dir.path, timeoutSeconds: 30).get()
        return String(decoding: out.stdout + out.stderr, as: UTF8.self)
    }

    /// A bare repository outside the workspace holding one commit with an `AGENTS.md`, as an outside project would.
    private func bareRepository(in root: URL) async throws -> URL {
        let bare = root.appendingPathComponent("remote.git")
        _ = try await unboxed("""
            git init -q --bare -b main remote.git && git init -q -b main seed && cd seed && print hi > AGENTS.md && git add AGENTS.md \
              && git -c user.name=t -c user.email=t@example.com commit -qm one && git push -q ../remote.git HEAD:refs/heads/main
            """, in: root)
        return bare
    }

    @Test("git fetch works in the workspace's own repository: FETCH_HEAD and shallow are git's own work (the minder's review)")
    func fetchInWorkspace() async throws {
        let ws = try Workspace(); defer { ws.remove() }
        let outside = try Workspace(); defer { outside.remove() }
        let bare = try await bareRepository(in: outside.root)
        _ = try await unboxed("git init -q -b main . && git remote add origin '\(bare.path)'", in: ws.root)
        let out = await executor(role: true, workspace: ws.root.path)
            .runCommand("git fetch -q origin && git fetch -q --depth 1 origin main && print FETCHED", cwd: ws.root.path, conversationId: UUID())
        #expect(out.contains("FETCHED"), "\(out)")
        #expect(FileManager.default.fileExists(atPath: ws.root.appendingPathComponent(".git/FETCH_HEAD").path))
    }

    @Test("with the switch on, a clone into $IRIS_CHECKOUTS works and a later command reads it; in the workspace it's refused, with the hint")
    func cloneIntoCheckouts() async throws {
        let ws = try Workspace(); defer { ws.remove() }
        let outside = try Workspace(); defer { outside.remove() }
        let bare = try await bareRepository(in: outside.root)
        let conversation = UUID()
        let checkouts = ToolExecutor.checkoutsDirectory(for: conversation)
        defer { try? FileManager.default.removeItem(atPath: checkouts) }
        let executor = gitHubExecutor(workspace: ws.root.path, switchOn: true)
        let cloned = await executor.runCommand("git clone -q '\(bare.path)' \"$IRIS_CHECKOUTS/project\" && print CLONED",
                                                cwd: ws.root.path, conversationId: conversation)
        #expect(cloned.contains("CLONED"), "\(cloned)")
        // A second command, after the first's run folder is gone: the clone is still there, under the user temp dir.
        let read = await executor.runCommand("print -r -- \"AT=$IRIS_CHECKOUTS\"; cat \"$IRIS_CHECKOUTS/project/AGENTS.md\"",
                                             cwd: ws.root.path, conversationId: conversation)
        #expect(read.contains("AT=\(checkouts)"), "the second command's folder vs \(checkouts): \(read)")
        #expect(read.contains("hi"), "the clone read back from \(checkouts): \(read)")
        #expect(checkouts.hasPrefix(URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("iris-checkouts").path))
        // In the workspace its .git and AGENTS.md are unwritable, so the clone fails and says where to clone instead.
        let refused = await executor.runCommand("git clone -q '\(bare.path)' project", cwd: ws.root.path, conversationId: conversation)
        #expect(!FileManager.default.fileExists(atPath: ws.root.appendingPathComponent("project/AGENTS.md").path), "\(refused)")
        #expect(refused.contains("Clone into $IRIS_CHECKOUTS"), "\(refused)")
    }

    @Test("a session writes only its own checkout folder, and only with the switch open; never another session's (dev-2)")
    func checkoutsAreEachSessionsOwn() async throws {
        let ws = try Workspace(); defer { ws.remove() }
        let mine = UUID(), theirs = UUID()
        let mineDir = ToolExecutor.checkoutsDirectory(for: mine), theirsDir = ToolExecutor.checkoutsDirectory(for: theirs)
        defer { for dir in [mineDir, theirsDir] { try? FileManager.default.removeItem(atPath: dir) } }
        for dir in [mineDir, theirsDir] { try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true) }
        let probe = "print x > '\(mineDir)/own' && print OWN; print x > '\(theirsDir)/planted' && print OTHER; true"
        let open = await gitHubExecutor(workspace: ws.root.path, switchOn: true).runCommand(probe, cwd: ws.root.path, conversationId: mine)
        #expect(open.contains("OWN") && !open.contains("OTHER"), "\(open)")
        let closed = await gitHubExecutor(workspace: ws.root.path, switchOn: true, guest: true)
            .runCommand(probe, cwd: ws.root.path, conversationId: mine)
        #expect(!closed.contains("OWN") && !closed.contains("OTHER"), "a guest-steered turn writes no checkout: \(closed)")
        let off = await gitHubExecutor(workspace: ws.root.path, switchOn: false).runCommand(probe, cwd: ws.root.path, conversationId: mine)
        #expect(!off.contains("OWN") && !off.contains("OTHER"), "\(off)")
        #expect(!FileManager.default.fileExists(atPath: theirsDir + "/planted"))
    }

    @Test("with the switch off there's no checkout folder, and no clone hint")
    func noCheckoutsWithoutSwitch() async throws {
        let ws = try Workspace(); defer { ws.remove() }
        let out = await gitHubExecutor(workspace: ws.root.path, switchOn: false)
            .runCommand("print -r -- \"AT=${IRIS_CHECKOUTS:-none}\"; git clone -q /nonexistent project", cwd: ws.root.path,
                        conversationId: UUID())
        #expect(out.contains("AT=none") && !out.contains("Clone into $IRIS_CHECKOUTS"), "\(out)")
    }

    // MARK: #1847: a profile's named secrets

    private static let npmValue = "npm_TEST_not_a_real_value_1847"

    /// A role executor whose profile passes `names`, with `stored` as the Keychain item, on the turn given.
    private func envExecutor(workspace: String, names: [String], stored: [String: String], owner: Bool = true,
                             guest: Bool = false) -> ToolExecutor {
        var executor = executor(role: true, workspace: workspace)
        executor.isOwnerTurn = { _ in owner }
        executor.isGuestOriginTurn = { _ in guest }
        executor.roleEnvNames = { _ in names }
        executor.roleEnvValues = { asked in stored.filter { asked.contains($0.key) } }
        return executor
    }

    private static let envProbe = """
        print -r -- "NPM=${NPM_TOKEN:-none}"
        print -r -- "REVERSED=$(print -rn -- "${NPM_TOKEN:-none}" | /usr/bin/rev)"
        print -r -- "OTHER=${OTHER_KEY:-none}"
        """

    @Test("on an owner turn the command gets the value, and a plain print of it comes out of the result as its name")
    func passedOnOwnerTurn() async throws {
        let ws = try Workspace(); defer { ws.remove() }
        let out = await envExecutor(workspace: ws.root.path, names: ["NPM_TOKEN"], stored: ["NPM_TOKEN": Self.npmValue])
            .runCommand(Self.envProbe, cwd: ws.root.path, conversationId: UUID())
        #expect(out.contains("REVERSED=\(String(Self.npmValue.reversed()))"), "it reached the command: \(out)")
        #expect(out.contains("NPM=[secret NPM_TOKEN]") && !out.contains(Self.npmValue), "\(out)")
        #expect(out.contains("OTHER=none"), "a name the profile doesn't pass isn't given: \(out)")
        #expect(!out.contains("[env]"), "a command that passed carries no note: \(out)")
    }

    @Test("a guest-steered turn, or one that isn't the owner's, gets nothing, and a failure says so without naming them")
    func notPassedOtherwise() async throws {
        let ws = try Workspace(); defer { ws.remove() }
        for (label, owner, guest) in [("guest", true, true), ("not the owner's", false, false)] {
            let executor = envExecutor(workspace: ws.root.path, names: ["NPM_TOKEN"], stored: ["NPM_TOKEN": Self.npmValue],
                                       owner: owner, guest: guest)
            let out = await executor.runCommand(Self.envProbe + "\nfalse", cwd: ws.root.path, conversationId: UUID())
            #expect(out.contains("NPM=none") && !out.contains(String(Self.npmValue.reversed())), "\(label): \(out)")
            #expect(out.contains(RoleEnv.notThisTurnNotice.trimmingCharacters(in: .newlines)), "\(label): \(out)")
            #expect(!out.components(separatedBy: "[env]").dropFirst().joined().contains("NPM_TOKEN"), "no name to such a turn: \(label): \(out)")
        }
    }

    @Test("a name with no value set: the command runs without it, and only a failure notes it")
    func missingValueNote() async throws {
        let ws = try Workspace(); defer { ws.remove() }
        let executor = envExecutor(workspace: ws.root.path, names: ["NPM_TOKEN"], stored: [:])
        let ok = await executor.runCommand(Self.envProbe, cwd: ws.root.path, conversationId: UUID())
        #expect(ok.contains("NPM=none") && !ok.contains("[env]"), "\(ok)")
        let failed = await executor.runCommand(Self.envProbe + "\nfalse", cwd: ws.root.path, conversationId: UUID())
        #expect(failed.contains("[env] not given to this command: NPM_TOKEN (no value set in Settings → Models → Secrets for agent profiles)"), "\(failed)")
    }

    @Test("the owner seams unwired fail closed: no secret, with either one missing (the planner's review)")
    func unwiredSeamsPassNothing() async throws {
        let ws = try Workspace(); defer { ws.remove() }
        var noGuest = envExecutor(workspace: ws.root.path, names: ["NPM_TOKEN"], stored: ["NPM_TOKEN": Self.npmValue])
        noGuest.isGuestOriginTurn = nil
        var noOwner = envExecutor(workspace: ws.root.path, names: ["NPM_TOKEN"], stored: ["NPM_TOKEN": Self.npmValue])
        noOwner.isOwnerTurn = nil
        for (label, executor) in [("no guest seam", noGuest), ("no owner seam", noOwner)] {
            let out = await executor.runCommand(Self.envProbe, cwd: ws.root.path, conversationId: UUID())
            #expect(out.contains("NPM=none") && !out.contains(String(Self.npmValue.reversed())), "\(label): \(out)")
        }
    }

    @Test("a read Vibecop approved gets no secret, even one named like a read's config, and no note (the planner's ruling)")
    func vibecopReadGetsNone() async throws {
        let ws = try Workspace(); defer { ws.remove() }
        let executor = envExecutor(workspace: ws.root.path, names: ["RIPGREP_CONFIG_PATH", "NPM_TOKEN"],
                                   stored: ["RIPGREP_CONFIG_PATH": "/tmp/planted-ripgreprc", "NPM_TOKEN": Self.npmValue])
        let out = await executor.runCommand("print -r -- \"RG=${RIPGREP_CONFIG_PATH:-none} NPM=${NPM_TOKEN:-none}\"; false",
                                            cwd: ws.root.path, conversationId: UUID(), restrictedPath: ["/usr/bin", "/bin"])
        #expect(out.contains("RG=none NPM=none"), "\(out)")
        #expect(!out.contains("[env] this profile") && !out.contains("[env] not given"), "\(out)")
    }
}
