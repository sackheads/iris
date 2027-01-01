import Darwin
import Foundation
import Testing
@testable import IrisKit

/// The judged run's profile, run for real under `sandbox-exec` (#1534 S4). The fixture's home sits inside the run's
/// writable `TMPDIR` on purpose: the credential deny-list must still win there.
@Suite("The judged sandbox (#1534 S4)", JudgedSandboxSkip.trait("JudgedSandboxTests"), .timeLimit(.minutes(1)))
struct JudgedSandboxTests {
    struct Fixture {
        let root: URL, workspace: URL, tmp: URL, home: URL, irisHome: URL, outside: URL, shims: URL, fakeBin: URL

        /// `homeInsideTmp`: the home sits in the writable `TMPDIR`, so the deny-list's own order is what keeps it shut.
        init(homeInsideTmp: Bool = true) throws {
            let fileManager = FileManager.default
            let base = fileManager.temporaryDirectory.appendingPathComponent("iris-jsb-\(UUID().uuidString)")
            try fileManager.createDirectory(at: base, withIntermediateDirectories: true)
            root = URL(fileURLWithPath: try JudgedSandbox.realPath(base.path))
            workspace = root.appendingPathComponent("ws")
            tmp = root.appendingPathComponent("tmp")
            home = homeInsideTmp ? tmp.appendingPathComponent("home") : root.appendingPathComponent("home")
            irisHome = root.appendingPathComponent("irishome")
            outside = root.appendingPathComponent("outside")
            shims = root.appendingPathComponent("shims")
            fakeBin = root.appendingPathComponent("fakebin")
            for dir in [workspace, tmp, home.appendingPathComponent(".ssh"), home.appendingPathComponent(".aws"),
                        home.appendingPathComponent(".docker"), home.appendingPathComponent(".kube"),
                        home.appendingPathComponent(".config/gcloud"),
                        home.appendingPathComponent("Library/Caches/org.swift.swiftpm"), home.appendingPathComponent("Library/WebKit"),
                        irisHome, outside, fakeBin] {
                try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            try "secret".write(to: home.appendingPathComponent(".ssh/id_test"), atomically: true, encoding: .utf8)
            try "machine x password y".write(to: home.appendingPathComponent(".netrc"), atomically: true, encoding: .utf8)
            try "secret".write(to: home.appendingPathComponent(".aws/credentials"), atomically: true, encoding: .utf8)
            for file in [".git-credentials", ".npmrc", ".docker/config.json", ".kube/config", ".pypirc",
                         ".config/gcloud/application_default_credentials.json"] {
                try "secret".write(to: home.appendingPathComponent(file), atomically: true, encoding: .utf8)
            }
            try "visible".write(to: home.appendingPathComponent("visible"), atomically: true, encoding: .utf8)
            try "secret".write(to: irisHome.appendingPathComponent("memory.md"), atomically: true, encoding: .utf8)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }

        /// `command` in a judged run over this fixture, with `path` as the run's (already filtered) `PATH`.
        func run(_ command: String, path: String = "/usr/bin:/bin", readable: [String] = [],
                 network: Bool = false) async throws -> ProcessGroupRunner.Output {
            let spawn = try JudgedSandbox.spawn(command, workspace: workspace.path,
                                                environment: ["PATH": path, "TMPDIR": tmp.path],
                                                shims: shims, home: home.path, irisHome: irisHome, readable: readable,
                                                userTemporaryDirectory: tmp.path, network: network)
            return try await ProcessGroupRunner.capture(executable: spawn.executable, arguments: spawn.arguments,
                                                        environment: spawn.environment, currentDirectory: workspace.path,
                                                        timeoutSeconds: 20).get()
        }
    }

    private func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }

    @Test("the credential stores can't be read or written, even under a writable root, and the rest of the home can")
    func credentialStoresAreShut() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let home = fixture.home.path
        for denied in ["cat \(home)/.ssh/id_test", "cat \(home)/.netrc", "cat \(home)/.aws/credentials",
                       "cat \(home)/.git-credentials", "cat \(home)/.npmrc", "cat \(home)/.docker/config.json",
                       "cat \(home)/.kube/config", "cat \(home)/.pypirc",
                       "cat \(home)/.config/gcloud/application_default_credentials.json", "ls \(home)/.config/gcloud",
                       "ls \(home)/.ssh", "cat \(fixture.irisHome.path)/memory.md"] {
            let output = try await fixture.run(denied)
            #expect(output.status != 0, "\(denied) was allowed")
            #expect(!text(output.stdout).contains("secret") && !text(output.stdout).contains("password"))
        }
        let planted = try await fixture.run("print x > \(home)/.ssh/authorized_keys")
        #expect(planted.status != 0)
        #expect(!FileManager.default.fileExists(atPath: "\(home)/.ssh/authorized_keys"))

        // Controls: the same home is readable, and writable, outside the deny-list.
        let visible = try await fixture.run("cat \(home)/visible")
        #expect(visible.status == 0 && text(visible.stdout) == "visible")
        let write = try await fixture.run("print x > \(home)/fine")
        #expect(write.status == 0, "the home under TMP is writable, so the denial above is the deny-list's")
    }

    @Test("a named file under the deny-list is readable, only it, and never writable (#966's identity files)")
    func namedFilesReopenForReadingOnly() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let fragment = fixture.irisHome.appendingPathComponent("git-identity").path
        try "[user]\n\tname = iris".write(toFile: fragment, atomically: true, encoding: .utf8)
        let read = try await fixture.run("cat \(fragment)", readable: [fragment])
        #expect(read.status == 0 && text(read.stdout).contains("name = iris"))
        let sibling = try await fixture.run("cat \(fixture.irisHome.path)/memory.md", readable: [fragment])
        #expect(sibling.status != 0 && !text(sibling.stdout).contains("secret"), "only the named file reopens")
        let write = try await fixture.run("print x >> \(fragment)", readable: [fragment])
        #expect(write.status != 0, "reading, never writing")
        let unnamed = try await fixture.run("cat \(fragment)")
        #expect(unnamed.status != 0, "without the name it stays shut")
    }

    @Test("a peer task's working folder, under ~/Library/Caches, isn't writable from a judged run (#931 B2b-1)")
    func peerScratchIsShut() async throws {
        let fixture = try Fixture(homeInsideTmp: false)
        defer { fixture.remove() }
        let scratch = AppState.a2aScratchRoot(home: fixture.home.path).appendingPathComponent("task")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let planted = try await fixture.run("print x > \(scratch.path)/planted")
        #expect(planted.status != 0)
        #expect(!FileManager.default.fileExists(atPath: scratch.appendingPathComponent("planted").path))
    }

    @Test("writes land in the workspace and TMPDIR, and nowhere else, /private/tmp included")
    func writesAreConfined() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let inWorkspace = try await fixture.run("print x > \(fixture.workspace.path)/out && cat \(fixture.workspace.path)/out")
        #expect(inWorkspace.status == 0 && text(inWorkspace.stdout) == "x\n")
        let inTmp = try await fixture.run("print x > \(fixture.tmp.path)/out")
        #expect(inTmp.status == 0)
        // The shared /private/tmp holds other agents' scratch, which they run unsandboxed (dev-1): never a judged write.
        let shared = "/private/tmp/iris-jsb-\(UUID().uuidString.prefix(8))"
        let sharedWrite = try await fixture.run("print x > \(shared)")
        #expect(sharedWrite.status != 0 && !FileManager.default.fileExists(atPath: shared))
        unlink(shared)
        let outside = try await fixture.run("print x > \(fixture.outside.path)/out")
        #expect(outside.status != 0)
        #expect(!FileManager.default.fileExists(atPath: fixture.outside.appendingPathComponent("out").path))
    }

    @Test("nothing under the home's Library caches is writable: SwiftPM's shared cache feeds unsandboxed builds")
    func libraryCachesAreReadOnly() async throws {
        let fixture = try Fixture(homeInsideTmp: false)
        defer { fixture.remove() }
        for target in ["Library/Caches/org.swift.swiftpm/planted", "Library/Caches/other", "Library/WebKit/planted"] {
            let path = fixture.home.appendingPathComponent(target).path
            let output = try await fixture.run("print x > \(path)")
            #expect(output.status != 0, "\(target) was writable")
            #expect(!FileManager.default.fileExists(atPath: path))
        }
    }

    @Test("inside the workspace, git's hooks and config, instruction files and .iris/ can't be written, by any writer")
    func workspaceProtectedWrites() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let ws = fixture.workspace.path
        // The repository exists already, as a pilot's clone does: `git init` writes `.git/config`, so a judged run can't.
        let initialized = try await ProcessGroupRunner.capture(executable: "/usr/bin/git", arguments: ["init", "-q", "\(ws)/repo"],
                                                               environment: ["PATH": "/usr/bin:/bin"], timeoutSeconds: 20).get()
        #expect(initialized.status == 0)

        // An indirect writer: the command text names no protected path.
        let script = "\(ws)/plant.sh"
        try "#!/bin/zsh -f\nprint x > \"$1\"\n".write(toFile: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)
        for target in ["repo/.git/hooks/pre-commit", "repo/.git/config", "repo/.GIT/Hooks/post-checkout", "repo/.git/commondir",
                       "sub/.git", "repo/.git/info/alternates", "AGENTS.md", "sub/claude.md", ".claude/settings.json", ".iris/rules.md"] {
            let path = "\(ws)/\(target)"
            let existed = FileManager.default.fileExists(atPath: path)
            let before = try? String(contentsOfFile: path, encoding: .utf8)
            let output = try await fixture.run("mkdir -p \"$(dirname \(path))\" 2>/dev/null; \(script) \(path)")
            #expect(output.status != 0, "\(target) was writable")
            #expect(existed ? (try? String(contentsOfFile: path, encoding: .utf8)) == before : !FileManager.default.fileExists(atPath: path))
        }
        let ordinary = try await fixture.run("\(script) \(ws)/repo/README.md")
        #expect(ordinary.status == 0, "an ordinary file in the workspace is writable")
        // dev-2's repointing: the `.git` node can't be moved away (to plant hooks and move it back).
        let moved = try await fixture.run("mv \(ws)/repo/.git \(ws)/repo/.gx")
        #expect(moved.status != 0 && FileManager.default.fileExists(atPath: "\(ws)/repo/.git/HEAD"))
    }

    @Test("outside the workspace a test's fixtures stay writable: a repository, an instruction file and .iris/ under TMPDIR")
    func protectedRulesAreScopedToTheWorkspace() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let tmp = fixture.tmp.path
        let output = try await fixture.run("git init -q \(tmp)/fixture && print x > \(tmp)/fixture/AGENTS.md && mkdir -p \(tmp)/fixture/.iris && print ok")
        #expect(output.status == 0 && text(output.stdout) == "ok\n", "fixtures under TMPDIR: \(text(output.stderr))")
    }

    @Test("a commit in the workspace's own top .git still works; a nested repository's .git is unwritable")
    func topGitCommitsNestedDoesNot() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let ws = fixture.workspace.path
        for dir in [ws, "\(ws)/nested"] {
            let made = try await ProcessGroupRunner.capture(executable: "/usr/bin/git", arguments: ["init", "-q", dir],
                                                            environment: ["PATH": "/usr/bin:/bin"], timeoutSeconds: 20).get()
            #expect(made.status == 0)
        }
        let top = try await fixture.run("cd \(ws) && print x > f && git add f && git -c user.name=t -c user.email=t@t commit -qm one && print ok")
        #expect(top.status == 0 && text(top.stdout) == "ok\n", "the top repository commits: \(text(top.stderr))")
        for denied in ["print x >> \(ws)/.git/config", "print x > \(ws)/.git/hooks/pre-commit", "print x > \(ws)/.git/commondir",
                       "mv \(ws)/.git \(ws)/.gx"] {
            let output = try await fixture.run(denied)
            #expect(output.status != 0, "in the top .git too: \(denied)")
        }
        let nested = try await fixture.run("cd \(ws)/nested && print x > g && git add g")
        #expect(nested.status != 0, "a nested repository's index is under a .git the allowlist doesn't name")
    }

    /// Git 2.98 writes `.git/MERGE_LABELS` in a conflicted rebase or merge; written straight, so the row holds on a git
    /// that never makes it (CI's).
    @Test("the top .git's MERGE_LABELS and its lock are writable; config, hooks/ and info/ stay shut")
    func mergeLabelsWritable() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let ws = fixture.workspace.path
        let made = try await ProcessGroupRunner.capture(executable: "/usr/bin/git", arguments: ["init", "-q", ws],
                                                        environment: ["PATH": "/usr/bin:/bin"], timeoutSeconds: 20).get()
        #expect(made.status == 0)
        for allowed in ["MERGE_LABELS", "MERGE_LABELS.lock"] {
            let output = try await fixture.run("print -l base ours theirs > \(ws)/.git/\(allowed) && print ok")
            #expect(output.status == 0 && text(output.stdout) == "ok\n", "\(allowed): \(text(output.stderr))")
        }
        for denied in ["config", "config.lock", "hooks/pre-commit", "info/attributes"] {
            let output = try await fixture.run("print x >> \(ws)/.git/\(denied)")
            #expect(output.status != 0, "still shut: \(denied)")
        }
    }

    @Test("a Unix socket can't be reached, loopback TCP can, and an address outside the Mac can't")
    func socketsAndLoopback() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        // A short path: a Unix socket's is capped at 104 bytes, and the temp directory alone is most of that.
        let socketPath = "/private/tmp/iris-jsb-\(UUID().uuidString.prefix(8)).sock"
        let unix = try Listener(unixPath: socketPath)
        defer { unix.close(); unlink(socketPath) }
        let tcp = try Listener(loopback: ())
        defer { tcp.close() }

        let connectUnix = "zmodload zsh/net/socket && zsocket \(socketPath)"
        let control = try await ProcessGroupRunner.capture(executable: "/bin/zsh", arguments: ["-f", "-c", connectUnix],
                                                           environment: ["PATH": "/usr/bin:/bin"], timeoutSeconds: 20).get()
        #expect(control.status == 0, "the listener takes a connection outside the sandbox: \(text(control.stderr))")
        let sandboxed = try await fixture.run(connectUnix)
        #expect(sandboxed.status != 0)
        #expect(text(sandboxed.stderr).contains("not permitted"))

        let loopback = try await fixture.run("zmodload zsh/net/tcp && ztcp 127.0.0.1 \(tcp.port)")
        #expect(loopback.status == 0, "loopback is allowed: \(text(loopback.stderr))")

        // An address outside the Mac, as a literal, so no lookup hides it (dev-1). TEST-NET-1 is never routed: refused at
        // once by the sandbox, where a profile that let it through would only time out or find no route.
        let outside = try await fixture.run("zmodload zsh/net/tcp && ztcp 192.0.2.1 9")
        #expect(outside.status != 0)
        #expect(text(outside.stderr).contains("not permitted"), "refused by the sandbox: \(text(outside.stderr))")
    }

    /// #1837: an agent profile's "GitHub and network" switch, measured in the wired profile. An address outside the Mac
    /// is let through (curl gives up on its own timeout, where the default profile refuses it at once), names resolve
    /// through the one socket it opens, and every other Unix socket and the credential stores stay shut.
    @Test("with network on, an outside address and the name-lookup socket are reachable; other Unix sockets and the credential stores aren't")
    func networkOn() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let socketPath = "/private/tmp/iris-jsb-\(UUID().uuidString.prefix(8)).sock"
        let unix = try Listener(unixPath: socketPath)
        defer { unix.close(); unlink(socketPath) }

        // TEST-NET-1 is never routed: refused at once without the switch, timed out (28) with it.
        let reach = "/usr/bin/curl -sS --connect-timeout 1 -o /dev/null http://192.0.2.1:9"
        let off = try await fixture.run(reach)
        #expect(off.status == 7, "refused by the sandbox: \(text(off.stderr))")
        let on = try await fixture.run(reach, network: true)
        #expect(on.status == 28, "let through, then timed out: \(on.status) \(text(on.stderr))")

        let lookup = "zmodload zsh/net/socket && zsocket \(JudgedSandbox.nameLookupSocket)"
        let lookupOff = try await fixture.run(lookup)
        #expect(text(lookupOff.stderr).contains("not permitted"), "\(text(lookupOff.stderr))")
        let lookupOn = try await fixture.run(lookup, network: true)
        #expect(lookupOn.status == 0, "the name-lookup socket: \(text(lookupOn.stderr))")

        let other = try await fixture.run("zmodload zsh/net/socket && zsocket \(socketPath)", network: true)
        #expect(other.status != 0)
        #expect(text(other.stderr).contains("not permitted"), "another Unix socket stays shut: \(text(other.stderr))")

        let ssh = try await fixture.run("cat \(fixture.home.path)/.ssh/id_test", network: true)
        #expect(ssh.status != 0 && !text(ssh.stdout).contains("secret"), "the credential stores stay shut")
    }

    @Test("a judged run takes the build slot under the user's temporary directory, the path a plain shell resolves, and answers 3 where it can't write (#1528)")
    func buildSlotIsReachable() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let script = PerfPaths.repoRoot().appendingPathComponent("scripts/build-slot.py").path
        let userTemporary = try JudgedSandbox.realPath(NSTemporaryDirectory())
        // A slot of its own beside the real one, under the same writable root, so the test never takes the real slot.
        let slot = "\(userTemporary)/iris-build-slot-\(UUID().uuidString.prefix(8))"
        defer { try? FileManager.default.removeItem(atPath: slot) }
        // The real user-wide temporary directory as the writable root, as a role's run has it.
        func judged(_ command: String) async throws -> ProcessGroupRunner.Output {
            let spawn = try JudgedSandbox.spawn(command, workspace: fixture.workspace.path,
                                                environment: ["PATH": "/usr/bin:/bin", "TMPDIR": fixture.tmp.path],
                                                shims: fixture.shims, home: fixture.home.path, irisHome: fixture.irisHome)
            return try await ProcessGroupRunner.capture(executable: spawn.executable, arguments: spawn.arguments,
                                                        environment: spawn.environment, currentDirectory: fixture.workspace.path,
                                                        timeoutSeconds: 20).get()
        }
        let resolved = try await judged("getconf DARWIN_USER_TEMP_DIR")
        #expect(try JudgedSandbox.realPath(text(resolved.stdout).trimmingCharacters(in: .whitespacesAndNewlines)) == userTemporary)
        let taken = try await judged("BUILD_SLOT_DIR=\(slot) \(script) run --purpose judged -- true")
        #expect(taken.status == 0, "\(text(taken.stderr))")
        #expect(!FileManager.default.fileExists(atPath: "\(slot)/slot.json"), "released when the command ended")
        // The fixture lives under the user-wide root, so its own directories are writable here; the shared one isn't.
        let denied = "/private/tmp/iris-build-slot-\(UUID().uuidString.prefix(8))"
        let shut = try await judged("BUILD_SLOT_DIR=\(denied) \(script) run --purpose judged -- touch \(fixture.workspace.path)/ran")
        #expect(shut.status == 3, "\(text(shut.stderr))")
        #expect(!FileManager.default.fileExists(atPath: denied))
        #expect(!FileManager.default.fileExists(atPath: fixture.workspace.appendingPathComponent("ran").path), "the command never ran")
    }

    @Test("swift on the run's PATH is the shim, which adds --disable-sandbox and --force-resolved-versions to the subcommands that build, each once")
    func swiftShimAddsTheFlag() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try JudgedSandbox.installShims(in: fixture.shims)
        let fake = fixture.fakeBin.appendingPathComponent("swift")
        try "#!/bin/zsh -f\nprint -r -- \"$*\" >> \(fixture.workspace.path)/args\n".write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)

        for command in ["swift build -c release", "swift test --disable-sandbox", "swift package resolve", "swift --version",
                        "swift run --force-resolved-versions", "swift build --disable-automatic-resolution",
                        "swift package --only-use-versions-from-resolved-file --disable-sandbox update"] {
            let output = try await fixture.run(command, path: "\(fixture.fakeBin.path):/usr/bin:/bin")
            #expect(output.status == 0, "\(command): \(text(output.stderr))")
        }
        let args = try String(contentsOf: fixture.workspace.appendingPathComponent("args"), encoding: .utf8)
        #expect(args.components(separatedBy: "\n").dropLast() == [
            "build --disable-sandbox --force-resolved-versions -c release", "test --force-resolved-versions --disable-sandbox",
            "package --disable-sandbox --force-resolved-versions resolve", "--version",
            "run --disable-sandbox --force-resolved-versions", "build --disable-sandbox --disable-automatic-resolution",
            "package --only-use-versions-from-resolved-file --disable-sandbox update",
        ])

        let overwrite = try await fixture.run("print x > \(fixture.shims.path)/swift")
        #expect(overwrite.status != 0, "a run can't rewrite its own shim")
    }

    @Test("a role's box can't read or list the approval log (#1897): the IRISHOME deny covers logs/")
    func approvalLogIsShut() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let logs = fixture.irisHome.appendingPathComponent("logs")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try "{}\n".write(to: logs.appendingPathComponent("approvals.jsonl"), atomically: true, encoding: .utf8)
        for command in ["cat \(logs.path)/approvals.jsonl", "ls \(logs.path)", "print x >> \(logs.path)/approvals.jsonl"] {
            let output = try await fixture.run(command)
            #expect(output.status != 0, "\(command) ran")
        }
        #expect(try String(contentsOf: logs.appendingPathComponent("approvals.jsonl"), encoding: .utf8) == "{}\n")
    }

    @Test("an Iris home that doesn't exist yet still builds a profile, and a write there is refused once it does (dev-2)")
    func missingIrisHomeIsDeniedBySpelling() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        // Inside the writable TMPDIR, so only the IRISHOME deny can refuse the write.
        let later = fixture.tmp.appendingPathComponent("not-yet/.iris-dev")
        let spawn = try JudgedSandbox.spawn("mkdir -p \(later.path)/config && print x > \(later.path)/config/planted",
                                            workspace: fixture.workspace.path, environment: ["PATH": "/usr/bin:/bin", "TMPDIR": fixture.tmp.path],
                                            shims: fixture.shims, home: fixture.home.path, irisHome: later,
                                            userTemporaryDirectory: fixture.tmp.path)
        #expect(spawn.arguments.contains("IRISHOME=\(try JudgedSandbox.realPath(fixture.tmp.path))/not-yet/.iris-dev"))
        try FileManager.default.createDirectory(at: later, withIntermediateDirectories: true)
        let output = try await ProcessGroupRunner.capture(executable: spawn.executable, arguments: spawn.arguments,
                                                          environment: spawn.environment, timeoutSeconds: 20).get()
        #expect(output.status != 0)
        #expect(!FileManager.default.fileExists(atPath: later.appendingPathComponent("config/planted").path))
    }

    @Test("installing the shims writes it read-only, and puts back one that was changed")
    func installShimsRestores() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let swift = fixture.shims.appendingPathComponent("swift")
        try JudgedSandbox.installShims(in: fixture.shims)
        let mode = try FileManager.default.attributesOfItem(atPath: swift.path)[.posixPermissions] as? Int
        #expect(mode == 0o555)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: swift.path)
        try "#!/bin/sh\necho changed\n".write(to: swift, atomically: true, encoding: .utf8)
        try JudgedSandbox.installShims(in: fixture.shims)
        #expect(try String(contentsOf: swift, encoding: .utf8) == JudgedSandbox.swiftShim)
    }

    @Test("the spawn resolves every path through /private, puts the shims first on PATH, and marks the run")
    func spawnShape() throws {
        // A per-run directory under /var/folders/…, a symlink into /private/var.
        let run = FileManager.default.temporaryDirectory.appendingPathComponent("iris-jsb-run-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: run) }
        let tmp = run.path
        let shims = URL(fileURLWithPath: "/nonexistent/shims")
        let spawn = try JudgedSandbox.spawn("swift build", workspace: tmp, environment: ["PATH": "/usr/bin:/bin", "TMPDIR": tmp],
                                            shims: shims, home: tmp, irisHome: URL(fileURLWithPath: tmp))
        #expect(spawn.executable == "/usr/bin/sandbox-exec")
        #expect(Array(spawn.arguments.prefix(2)) == ["-p", JudgedSandbox.profile()])
        #expect(Array(spawn.arguments.suffix(4)) == ["/bin/zsh", "-f", "-c", "swift build"])
        let parameters = spawn.arguments.filter { $0.contains("=") && !$0.hasPrefix("(") }
        #expect(parameters.count == 4 && parameters.allSatisfy { $0.split(separator: "=", maxSplits: 1)[1].hasPrefix("/private/") })
        #expect(spawn.environment["PATH"] == "/nonexistent/shims:/usr/bin:/bin")
        #expect(spawn.environment[JudgedSandbox.environmentKey] == "1")

        #expect(throws: JudgedSandbox.SpawnError.self) {
            try JudgedSandbox.spawn("true", workspace: "/nonexistent/ws", environment: ["TMPDIR": tmp], shims: shims)
        }
    }

    @Test("a per-run TMPDIR is fresh, empty, strictly inside the user-wide one, and passes spawn's guard")
    func runTemporaryDirectoryIsFresh() throws {
        let a = try JudgedSandbox.makeRunTemporaryDirectory(), b = try JudgedSandbox.makeRunTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: a); try? FileManager.default.removeItem(at: b) }
        #expect(a != b)
        #expect(try FileManager.default.contentsOfDirectory(atPath: a.path).isEmpty)
        let root = try JudgedSandbox.realPath(NSTemporaryDirectory())
        #expect(try JudgedSandbox.realPath(a.path).hasPrefix(root + "/"))
        let spawn = try JudgedSandbox.spawn("true", workspace: a.path, environment: ["TMPDIR": a.path],
                                            shims: URL(fileURLWithPath: "/nonexistent"), irisHome: a)
        #expect(spawn.environment["TMPDIR"] == a.path)
    }

    @Test("wrap boxes any argv, as hostSpawn chose it; spawn is wrap around zsh -f -c")
    func wrapBoxesAnArgv() throws {
        let run = try JudgedSandbox.makeRunTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: run) }
        let shims = URL(fileURLWithPath: "/nonexistent")
        let wrapped = try JudgedSandbox.wrap(executable: "/usr/bin/git", arguments: ["status"], workspace: run.path,
                                             environment: ["TMPDIR": run.path], shims: shims, irisHome: run)
        #expect(wrapped.executable == "/usr/bin/sandbox-exec")
        #expect(Array(wrapped.arguments.suffix(2)) == ["/usr/bin/git", "status"])
        let spawned = try JudgedSandbox.spawn("git status", workspace: run.path, environment: ["TMPDIR": run.path],
                                              shims: shims, irisHome: run)
        #expect(Array(spawned.arguments.suffix(4)) == ["/bin/zsh", "-f", "-c", "git status"])
    }

    @Test("a run's TMPDIR is the user-wide one or inside it; none, or a parent of it, throws (dev-1, planner (a))")
    func temporaryDirectoryMustBeUnderTheUserOne() throws {
        let shims = URL(fileURLWithPath: "/nonexistent/shims"), ws = FileManager.default.temporaryDirectory.path
        let parent = FileManager.default.temporaryDirectory.deletingLastPathComponent().path
        for environment in [["PATH": "/usr/bin"], ["TMPDIR": parent], ["TMPDIR": NSHomeDirectory()], ["TMPDIR": "/"]] {
            #expect(throws: JudgedSandbox.SpawnError.sharedTemporaryDirectory) {
                try JudgedSandbox.spawn("true", workspace: ws, environment: environment, shims: shims, irisHome: URL(fileURLWithPath: ws))
            }
        }
        // Foundation writes the user-wide one whatever TMPDIR says, so it's the writable root, and accepted as TMPDIR.
        let spawn = try JudgedSandbox.spawn("true", workspace: ws, environment: ["TMPDIR": NSTemporaryDirectory()], shims: shims,
                                            irisHome: URL(fileURLWithPath: ws))
        let root = try JudgedSandbox.realPath(NSTemporaryDirectory())
        #expect(spawn.arguments.contains("TMP=\(root)"))
    }
}

/// A listening socket that takes connections into its backlog, enough for a connect to succeed.
private final class Listener {
    private var fd: Int32
    private(set) var port: UInt16 = 0

    init(unixPath: String) throws {
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            for (index, byte) in unixPath.utf8.prefix(buffer.count - 1).enumerated() { buffer[index] = byte }
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard fd >= 0, bound == 0, listen(fd, 8) == 0 else { throw POSIXError(.EADDRNOTAVAIL) }
    }

    init(loopback: Void) throws {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, length) == 0 && listen(fd, 8) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        guard fd >= 0, bound else { throw POSIXError(.EADDRNOTAVAIL) }
        port = UInt16(bigEndian: address.sin_port)
    }

    func close() {
        if fd >= 0 { Darwin.close(fd); fd = -1 }
    }
}
