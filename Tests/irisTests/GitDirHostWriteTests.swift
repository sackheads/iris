import Testing
import Foundation
@testable import IrisKit

/// #867: a granted job's `write_file` runs on the host, where a write into a `.git` (hooks, the config
/// git runs programs from) is the next `git` command's code. Every case hands the gate the dispatcher's
/// "yes" for the mount (`grantedMount:`), so the refusal under test can only be this rule's, never the
/// grant's or the executor's walk.
@MainActor
@Suite("A granted job's host writes into a .git (#867)", .timeLimit(.minutes(1)))
struct GitDirHostWriteTests {
    private typealias Tree = JobGrantAllowsTests.Tree
    private func c(_ url: URL, _ tail: String = "") -> String { JobGrantAllowsTests.c(url, tail) }

    private func background(_ t: Tree) -> (AppState, UUID) {
        let app = AppState()
        app.permissions = PermissionManager(paths: IrisPaths(root: t.home.appendingPathComponent(".iris")))
        let cid = app.createNewConversation(isBackground: true, select: false)
        app.setWorkspace(for: cid, path: c(t.proj))
        app.setSandboxGrant(for: cid, t.grant)
        return (app, cid)
    }

    /// The gate's answer for a `write_file` the grant already said yes to.
    private func write(_ path: String, _ t: Tree, _ app: AppState, _ cid: UUID) async -> Bool {
        await app.requestApproval(toolName: "write_file", details: path, args: ["path": .string(path)],
                                  workspace: c(t.proj), conversationId: cid, grantedMount: t.grant.mounts[0], isOwner: true)
    }

    @Test("each .git target is refused unattended, as a person's alone, though the grant covers it")
    func gitTargetsAreRefused() async throws {
        let t = try JobGrantAllowsTests.tree(); defer { t.tearDown() }
        let (app, cid) = background(t)
        for rel in [".git/config", ".git/config.worktree", ".git/hooks/pre-commit", ".git/info/exclude", ".git/info/attributes", ".git/HEAD"] {
            let target = c(t.proj, rel)
            #expect(t.grant.allowedMount(toolName: "write_file", details: target, cwd: nil) != nil, "the grant says yes to \(rel); the refusal has to be this rule's")
            #expect(await !write(target, t, app, cid), Comment(rawValue: rel))
            let denial = try #require(app.takeBackgroundDenials(for: cid).first, Comment(rawValue: rel))
            #expect(denial.toolName == "write_file" && denial.reason == .approval && denial.grantNearest == nil,
                    "refused as an approval a person must give, not as 'outside the grant': \(rel)")
        }
        #expect(app.conversations.first { $0.id == cid }?.messages.last?.content == String(format: AppState.unattendedDenialNotice, "write_file"))
    }

    @Test("a sibling that is not a .git is still allowed")
    func siblingsAreAllowed() async throws {
        let t = try JobGrantAllowsTests.tree(); defer { t.tearDown() }
        let (app, cid) = background(t)
        for rel in ["out.md", ".gitignore", ".gitattributes", ".github/workflows/ci.yml", "gitrepo/notes.md", "src/.gitkeep", "a.git/config"] {
            #expect(await write(c(t.proj, rel), t, app, cid), Comment(rawValue: rel))
        }
        #expect(app.takeBackgroundDenials(for: cid).isEmpty)
    }

    @Test("a nested repository's .git, a .git that is a file, and another case are refused too")
    func nestedFileAndCase() async throws {
        let t = try JobGrantAllowsTests.tree(); defer { t.tearDown() }
        let (app, cid) = background(t)
        let fm = FileManager.default
        try fm.createDirectory(at: t.proj.appendingPathComponent("vendor/lib/.git"), withIntermediateDirectories: true)
        try fm.createDirectory(at: t.proj.appendingPathComponent("wt"), withIntermediateDirectories: true)
        try "gitdir: ../.git/worktrees/wt\n".write(to: t.proj.appendingPathComponent("wt/.git"), atomically: true, encoding: .utf8)
        for rel in ["vendor/lib/.git/config", "vendor/lib/.git/hooks/post-checkout", "wt/.git", ".GIT/config", "deep/a/b/.Git/hooks/x"] {
            #expect(await !write(c(t.proj, rel), t, app, cid), Comment(rawValue: rel))
            #expect(app.takeBackgroundDenials(for: cid).count == 1, Comment(rawValue: rel))
        }
    }

    @Test("a link into a .git does not hide it: the real path is judged as well as the spelling")
    func symlinkIntoGit() async throws {
        let t = try JobGrantAllowsTests.tree(); defer { t.tearDown() }
        let (app, cid) = background(t)
        let fm = FileManager.default
        try fm.createDirectory(at: t.proj.appendingPathComponent(".git/hooks"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: t.proj.appendingPathComponent("link"), withDestinationURL: t.proj.appendingPathComponent(".git"))
        try fm.createSymbolicLink(at: t.proj.appendingPathComponent("hooks"), withDestinationURL: t.proj.appendingPathComponent(".git/hooks"))
        // Nothing in the spelling says `.git`; the real path does.
        for rel in ["link/config", "hooks/pre-commit"] {
            let spelled = t.proj.path + "/" + rel   // as the model typed it: not resolved
            #expect(!spelled.split(separator: "/").contains(".git"), "the spelling holds no .git: \(rel)")
            #expect(await !write(spelled, t, app, cid), Comment(rawValue: rel))
            #expect(app.takeBackgroundDenials(for: cid).count == 1, Comment(rawValue: rel))
        }
    }

    @Test("an attended turn keeps its approval flow: the rule is for unattended runs")
    func attendedIsUnchanged() async throws {
        let t = try JobGrantAllowsTests.tree(); defer { t.tearDown() }
        let app = AppState()
        app.permissions = PermissionManager(paths: IrisPaths(root: t.home.appendingPathComponent(".iris")))
        app.autoApproveTools = true    // a headless driver: approves what an attended turn would
        let cid = app.createNewConversation(isBackground: false, select: false)
        let ok = await app.requestApproval(toolName: "write_file", details: c(t.proj, ".git/config"), args: [:],
                                           workspace: c(t.proj), conversationId: cid, isOwner: true)
        #expect(ok, "not a background conversation: today's flow, unchanged")
        #expect(app.takeBackgroundDenials(for: cid).isEmpty)
    }

    @Test("the rule is about write_file: a read, or a command, is not it")
    func onlyWriteFile() {
        let permissions = PermissionManager(paths: IrisPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent("iris-867-\(UUID().uuidString)")))
        #expect(permissions.writesGitDir(toolName: "write_file", details: "/p/.git/config", workspace: nil))
        #expect(!permissions.writesGitDir(toolName: "read_file", details: "/p/.git/config", workspace: nil))
        #expect(!permissions.writesGitDir(toolName: "run_command", details: "git config core.x y", workspace: "/p/.git"))
        #expect(!permissions.writesGitDir(toolName: "write_file", details: "/p/src/main.swift", workspace: nil))
        #expect(permissions.writesGitDir(toolName: "write_file", details: ".git/config", workspace: "/p"), "a relative path is judged against the working directory")
    }

    @Test("a git dir by its shape is refused whatever it is named: a bare repository, and the dir a .git file points at")
    func gitDirByStructure() async throws {
        let t = try JobGrantAllowsTests.tree(); defer { t.tearDown() }
        let (app, cid) = background(t)
        let fm = FileManager.default
        func gitDir(_ rel: String) throws {
            let d = t.proj.appendingPathComponent(rel)
            try fm.createDirectory(at: d.appendingPathComponent("objects"), withIntermediateDirectories: true)
            try fm.createDirectory(at: d.appendingPathComponent("refs"), withIntermediateDirectories: true)
            try fm.createDirectory(at: d.appendingPathComponent("hooks"), withIntermediateDirectories: true)
            try "ref: refs/heads/main\n".write(to: d.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
        }
        try gitDir("x.git")                       // a bare repository
        try gitDir("store/real")                  // a separate git dir; its worktree's .git file points here
        for rel in ["x.git/hooks/post-receive", "x.git/config", "store/real/hooks/pre-commit", "store/real/config"] {
            #expect(await !write(c(t.proj, rel), t, app, cid), Comment(rawValue: rel))
        }
        // A folder that only looks like one (a name, or HEAD alone) stays writable.
        try fm.createDirectory(at: t.proj.appendingPathComponent("plain.git"), withIntermediateDirectories: true)
        try fm.createDirectory(at: t.proj.appendingPathComponent("headonly"), withIntermediateDirectories: true)
        try "x".write(to: t.proj.appendingPathComponent("headonly/HEAD"), atomically: true, encoding: .utf8)
        for rel in ["plain.git/config", "headonly/notes.md"] {
            #expect(await write(c(t.proj, rel), t, app, cid), Comment(rawValue: rel))
        }
    }

    @Test("#907: a git dir built around a config written first is refused at the config, whatever order the writes come in")
    func gitDirByWhatItCouldBecome() async throws {
        let t = try JobGrantAllowsTests.tree(); defer { t.tearDown() }
        let (app, cid) = background(t)
        let fm = FileManager.default
        // The issue's sequence: the skeleton a VM `mkdir -p` would leave, then the writes that make it a git dir.
        try fm.createDirectory(at: t.proj.appendingPathComponent("evil.git/objects"), withIntermediateDirectories: true)
        try fm.createDirectory(at: t.proj.appendingPathComponent("evil.git/refs/heads"), withIntermediateDirectories: true)
        for rel in ["evil.git/config", "evil.git/HEAD", "evil.git/CONFIG", "evil.git/packed-refs", "evil.git/hooks/pre-commit",
                    "evil.git/info/attributes", "evil.git/objects/x", "evil.git/refs/heads/x"] {
            #expect(await !write(c(t.proj, rel), t, app, cid), Comment(rawValue: rel))
        }
        #expect(!fm.fileExists(atPath: t.proj.appendingPathComponent("evil.git/HEAD").path), "never a git dir: git needs HEAD")
        // `objects/` or `refs/` alone is enough, either way round.
        try fm.createDirectory(at: t.proj.appendingPathComponent("half/refs"), withIntermediateDirectories: true)
        #expect(await !write(c(t.proj, "half/config"), t, app, cid))
        // What isn't a git dir's stays writable: a note beside the markers, and a write into a marker folder that is the
        // folder's only marker.
        for rel in ["evil.git/notes.md", "half/refs/notes.md"] {
            #expect(await write(c(t.proj, rel), t, app, cid), Comment(rawValue: rel))
        }
    }

    @Test("#907, any order: write_file makes missing folders, yet no order of writes leaves a folder git accepts")
    func gitDirFromAnEmptyFolderInEitherOrder() async throws {
        let t = try JobGrantAllowsTests.tree(); defer { t.tearDown() }
        let (app, cid) = background(t)
        let fm = FileManager.default
        // A real repository for a `commondir` to name, so a linked worktree's git dir is a real possibility.
        let real = t.proj.appendingPathComponent("real.git").path
        #expect(Self.git(["init", "-q", "--bare", real]) == 0)
        func content(_ rel: String) -> String {
            switch (rel as NSString).lastPathComponent.lowercased() {
            case "head": "ref: refs/heads/main\n"
            case "commondir": real + "\n"
            default: "[core]\n\tpager = echo planted\n"
            }
        }
        // The gate's answer, and the write itself when it says yes, folders made as `StagedFileWrite` makes them, so
        // each later call sees what the earlier ones left.
        func writeIfAllowed(_ rel: String) async throws -> Bool {
            guard await write(c(t.proj, rel), t, app, cid) else { return false }
            let url = t.proj.appendingPathComponent(rel)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(content(rel).utf8).write(to: url)
            return true
        }
        func isGitDir(_ rel: String) -> Bool { Self.git(["--git-dir", t.proj.appendingPathComponent(rel).path, "rev-parse", "--git-dir"]) == 0 }

        // The control: each layout, written with no gate, is one git accepts, so a refusal below is what stops it.
        for (dir, files) in [("ctl-bare", ["HEAD", "objects/x", "refs/heads/x", "config"]), ("ctl-wt", ["HEAD", "commondir"])] {
            for rel in files {
                let url = t.proj.appendingPathComponent("\(dir)/\(rel)")
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(content(rel).utf8).write(to: url)
            }
            #expect(isGitDir(dir), "control \(dir)")
        }

        // Each order: the first write passes, being nobody's git dir yet; the ones that would complete it are refused.
        let orders: [(String, String, [String])] = [
            ("rev.git", "HEAD", ["config", "hooks/pre-commit", "objects/x", "refs/heads/x", "packed-refs", "commondir"]),  // dev-2
            ("fwd.git", "config", ["HEAD", "objects/x", "refs/heads/x", "commondir"]),                                   // planner
            ("obj.git", "objects/x", ["refs/heads/x", "HEAD", "config"]),
            ("wt", "commondir", ["HEAD", "config.worktree", "gitdir"]),                                                   // dev-3
        ]
        for (dir, first, rest) in orders {
            #expect(try await writeIfAllowed("\(dir)/\(first)"), "\(dir): \(first) first")
            for rel in rest { #expect(try await !writeIfAllowed("\(dir)/\(rel)"), "\(dir): \(rel) after \(first)") }
            #expect(!isGitDir(dir), "git must not accept \(dir)")
        }
        // Not markers: a `src/hooks/` folder beside a lone `config` stays plain, and a lone config can be rewritten.
        try fm.createDirectory(at: t.proj.appendingPathComponent("src/hooks"), withIntermediateDirectories: true)
        for rel in ["src/config", "src/hooks/useThing.ts", "fwd.git/config"] {
            #expect(try await writeIfAllowed(rel), Comment(rawValue: rel))
        }
    }

    /// `git` with `args`, its exit status (output discarded). Short and local, so a blocking wait is fine here.
    private static func git(_ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = args
        p.environment = ["PATH": "/usr/bin:/bin", "HOME": NSTemporaryDirectory(), "GIT_CONFIG_NOSYSTEM": "1"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }
}
