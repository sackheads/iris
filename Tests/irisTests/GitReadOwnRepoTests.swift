import Foundation
import Testing
@testable import IrisKit

/// A git read in a workspace repository runs without asking once the owner has approved one there, while its git dir is a
/// `.git` no role box can write, no live container mounts it, and nothing has changed it since (planner's rulings on the
/// git-reads brief, Brian 12-31). Outside the role box, the box's own folders are never the person's.
@MainActor
@Suite("Git reads in a workspace's own repository (#607, the git-reads brief)", .serialized, .timeLimit(.minutes(1)))
struct GitReadOwnRepoTests {
    private struct Fixture {
        let base: URL
        let ws: URL
        let baselines: GitReadBaselines
        func remove() { try? FileManager.default.removeItem(at: base) }
        var gitDir: String { ws.appendingPathComponent(".git").path }
        func repo() -> GitRead.Repository { GitRead.repository(from: ws.path)! }
    }

    /// A workspace with a real repository, made outside any sandbox, as a person's clone is.
    private func fixture() throws -> Fixture {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("iris-gitread-\(UUID().uuidString)").resolvingSymlinksInPath()
        let ws = base.appendingPathComponent("ws")
        try fm.createDirectory(at: ws, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["init", "-q", ws.path]
        p.environment = ["PATH": "/usr/bin:/bin", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"]
        try p.run(); p.waitUntilExit()
        #expect(p.terminationStatus == 0)
        return Fixture(base: base, ws: ws, baselines: GitReadBaselines(file: base.appendingPathComponent("baselines.json")))
    }

    private func own(_ f: Fixture, cwd: String? = nil, roots: [String]? = nil, unsafe: [String] = [], live: [String] = []) -> Bool {
        GitRead.repositoryOutOfReach(cwd: cwd ?? f.ws.path, writableRoots: roots ?? [f.ws.path], unsafe: unsafe, liveMounts: live,
                                     baselines: f.baselines)
    }

    @Test("a workspace repository asks until the owner's approval records it, then reads silently")
    func baselineThenSilent() throws {
        let f = try fixture(); defer { f.remove() }
        #expect(!own(f), "no baseline: it asks, as today")
        #expect(f.baselines.record(f.repo()))
        #expect(own(f), "as the owner's approved read found it: silent")
        #expect(own(f, cwd: f.ws.appendingPathComponent(".").path))
    }

    @Test("anything that changes the git dir after the baseline makes it ask, and the next approval records it again",
          arguments: ["config", "info/attributes", "hooks/post-checkout", "info/new"])
    func changeAsks(_ relative: String) throws {
        let f = try fixture(); defer { f.remove() }
        #expect(f.baselines.record(f.repo()))
        let path = (f.gitDir as NSString).appendingPathComponent(relative)
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let old = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        try (old + "[core]\n\tfsmonitor = /usr/bin/true\n").write(toFile: path, atomically: true, encoding: .utf8)
        #expect(!own(f), "\(relative) changed since the approval: it asks")
        #expect(f.baselines.record(f.repo()), "re-baselined on the next approval")
        #expect(own(f))
    }

    @Test("a git dir replaced by another (renamed away and back) asks: the baseline holds the dir's identity")
    func replacedDirAsks() throws {
        let f = try fixture(); defer { f.remove() }
        #expect(f.baselines.record(f.repo()))
        let fm = FileManager.default
        try fm.copyItem(atPath: f.gitDir, toPath: f.gitDir + ".copy")
        try fm.removeItem(atPath: f.gitDir)
        try fm.moveItem(atPath: f.gitDir + ".copy", toPath: f.gitDir)
        #expect(!own(f), "same bytes, another directory")
    }

    @Test("a live container mounting the folder asks even when the baseline matches")
    func liveContainerAsks() throws {
        let f = try fixture(); defer { f.remove() }
        #expect(f.baselines.record(f.repo()))
        #expect(!own(f, live: [f.ws.path]))
        #expect(!own(f, live: [f.base.path]), "a mount above it too")
        #expect(own(f, live: [f.base.appendingPathComponent("elsewhere").path]), "the control: a mount of another folder")
    }

    @Test("a git dir a box made under any other name asks, baseline or not: only a .git is shut to it")
    func bareRepoAsks() throws {
        let f = try fixture(); defer { f.remove() }
        let fm = FileManager.default
        let bare = f.ws.appendingPathComponent("bare")
        for dir in ["objects", "refs"] { try fm.createDirectory(at: bare.appendingPathComponent(dir), withIntermediateDirectories: true) }
        try "ref: refs/heads/main\n".write(to: bare.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
        let repo = try #require(GitRead.repository(from: bare.path))
        #expect(repo.gitDir == bare.path && !GitRead.isDotGit(repo.gitDir))
        #expect(f.baselines.record(repo))
        #expect(!own(f, cwd: bare.path))
        #expect(GitRead.isDotGit("/a/.GIT/worktrees/x") && !GitRead.isDotGit("/a/x.git") && !GitRead.isDotGit("/a/.gitx"))
    }

    @Test("a config that pulls in another file, or a symlink in what's covered, can't be fingerprinted, so it asks")
    func unfingerprintableAsks() throws {
        let f = try fixture(); defer { f.remove() }
        try "[include]\n\tpath = /tmp/elsewhere.cfg\n".write(toFile: f.gitDir + "/config", atomically: true, encoding: .utf8)
        #expect(GitReadBaselines.fingerprint(f.repo()) == nil && !f.baselines.record(f.repo()) && !own(f))
        try "[core]\n\tbare = false\n".write(toFile: f.gitDir + "/config", atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: f.gitDir + "/info/link", withDestinationPath: "/tmp")
        #expect(GitReadBaselines.fingerprint(f.repo()) == nil && !own(f))
    }

    /// dev-3's #1960 review: a filter driver the repository names runs on `git status` and `git diff` even under GitRead's
    /// prefix, environment and forced flags (probed on git 2.54), so one approved read mustn't vouch for it.
    @Test("a config naming a program of the repository's choosing is never fingerprinted, so every read there asks", arguments: [
        "[filter \"x\"]\n\tclean = /usr/bin/touch RAN\n",
        "[filter \"x\"]\n\tprocess = /usr/bin/true\n",
        "[diff \"x\"]\n\ttextconv = /usr/bin/true\n",
        "[merge \"x\"]\n\tdriver = /usr/bin/true\n",
        "[core]\n\tbare = true\n",
        "[filter \"lfs\"]\n\tclean = git-lfs clean -- %f --evil\n",
    ])
    func programKeysAsk(_ config: String) throws {
        let f = try fixture(); defer { f.remove() }
        try config.write(toFile: f.gitDir + "/config", atomically: true, encoding: .utf8)
        #expect(GitReadBaselines.fingerprint(f.repo()) == nil, "\(config)")
        #expect(!f.baselines.record(f.repo()) && !own(f))
    }

    @Test("the controls: git-lfs's own values and an alias are fingerprinted, since a silent read runs neither")
    func lfsAndAliasFingerprint() throws {
        let f = try fixture(); defer { f.remove() }
        let lfs = WorkspaceGit.lfsValues.sorted { $0.key < $1.key }.map { "\t\($0.key.split(separator: ".").last!) = \($0.value)" }
        try ("[core]\n\tbare = false\n[filter \"lfs\"]\n" + lfs.joined(separator: "\n") + "\n[alias]\n\tst = status\n")
            .write(toFile: f.gitDir + "/config", atomically: true, encoding: .utf8)
        #expect(GitReadBaselines.fingerprint(f.repo()) != nil)
        #expect(f.baselines.record(f.repo()) && own(f))
    }

    @Test("outside the role box, a repository in the box's own folders asks; inside the box it reads as today")
    func boxFoldersUnboxedAsk() throws {
        let f = try fixture(); defer { f.remove() }
        // Not a recorded root at all, as a role's #1837 checkout under the user temporary folder isn't.
        #expect(own(f, roots: []), "the control, boxed: unchanged")
        #expect(!own(f, roots: [], unsafe: [f.base.path]), "unboxed: the box can write it at any moment")
        #expect(f.baselines.record(f.repo()))
        #expect(!own(f, unsafe: [f.base.path]), "no baseline makes the box's own folder the person's")
    }

    @Test("through the gate: the baseline turns the ask into a restricted run")
    func gate() throws {
        let f = try fixture(); defer { f.remove() }
        func lookup() -> ReadOnlyCommand.HostLookup {
            ReadOnlyCommand.HostLookup(path: "/usr/bin", cwd: f.ws.path, home: "/nonexistent-home", writableRoots: [f.ws.path],
                                       isExecutable: { $0 == "/usr/bin/git" }, gitBaselines: f.baselines)
        }
        func decide(_ command: String) -> ReadOnlyCommand.VibecopGate {
            ReadOnlyCommand.vibecopGate(toolName: "run_command", details: command, inSandbox: false, isOwner: true, cwd: f.ws.path,
                                        lookup: lookup())
        }
        #expect(decide("git show HEAD") == .ask)
        #expect(f.baselines.record(f.repo()))
        #expect(decide("git show HEAD") == .runRestricted(path: ["/usr/bin"]))
        #expect(decide("git log --oneline -n 5") == .runRestricted(path: ["/usr/bin"]))
        #expect(decide("git push") == .ask, "GitRead's allowlist is unchanged")
        #expect(decide("git -c core.pager=x log") == .ask)
    }

    // MARK: the owner's approval

    private final class Vibecop: AuxiliaryInferenceEngine, @unchecked Sendable {
        func loadModel(config: AuxiliaryModelConfig) async throws {}
        func unloadModel() async {}
        func generate(prompt: String, jsonSchema: String?) async throws -> String { #"{"decision":"APPROVE","reason":"a read"}"# }
    }

    private func approval(_ state: AppState, _ f: Fixture, _ cid: UUID, answer: AppState.ApprovalResolution?) async throws
        -> AppState.ApprovalSource? {
        let ws = f.ws.path
        let task = Task { @MainActor in
            await AuxiliaryModelManager.$scopedEngines.withValue(["vibecop": Vibecop()]) {
                await state.requestApprovalSource(toolName: "run_command", details: "git show HEAD", workspace: ws, conversationId: cid,
                                                  vibecopEnabled: true, isOwner: true)
            }
        }
        if let answer {
            let deadline = TestClock.deadline(5)
            while state.pendingApprovals.isEmpty, TestClock.now() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
            if let request = state.pendingApprovals.first { state.resolveApproval(id: request.id, answer) }
        }
        return try await value(of: task)
    }

    @Test("the owner's approval records the baseline, and the next identical read runs restricted with no ask")
    func ownerApprovalRecords() async throws {
        let f = try fixture(); defer { f.remove() }
        let state = AppState(store: try ConversationStore.inMemory(), tier2Provisioning: .provisioned, tier3Provisioning: .provisioned,
                             createIfEmpty: false, emitLaunchNotices: false)
        state.permissions = PermissionManager(paths: IrisPaths(root: f.base.appendingPathComponent("iris-home")))
        state.hostLookupOverride = {
            ReadOnlyCommand.HostLookup(path: "/usr/bin:/bin", cwd: f.ws.path, home: f.base.appendingPathComponent("home").path,
                                       writableRoots: [f.ws.path], isExecutable: { FileManager.default.isExecutableFile(atPath: $0) },
                                       gitBaselines: f.baselines)
        }
        let cid = state.createNewConversation(isBackground: false, select: true)
        state.setWorkspace(for: cid, path: f.ws.path)
        let first = try await approval(state, f, cid, answer: .approve)
        guard case .person? = first else { Issue.record("the first read asks the person: \(String(describing: first))"); return }
        #expect(f.baselines.matches(f.repo()), "the approval recorded it")
        let second = try await approval(state, f, cid, answer: nil)
        guard case .vibecopRestricted? = second else { Issue.record("the second runs restricted: \(String(describing: second))"); return }
        #expect(state.pendingApprovals.isEmpty, "no ask")
    }

    @Test("a denied ask records nothing")
    func denialRecordsNothing() async throws {
        let f = try fixture(); defer { f.remove() }
        let state = AppState(store: try ConversationStore.inMemory(), tier2Provisioning: .provisioned, tier3Provisioning: .provisioned,
                             createIfEmpty: false, emitLaunchNotices: false)
        state.permissions = PermissionManager(paths: IrisPaths(root: f.base.appendingPathComponent("iris-home")))
        state.hostLookupOverride = {
            ReadOnlyCommand.HostLookup(path: "/usr/bin:/bin", cwd: f.ws.path, home: f.base.appendingPathComponent("home").path,
                                       writableRoots: [f.ws.path], isExecutable: { FileManager.default.isExecutableFile(atPath: $0) },
                                       gitBaselines: f.baselines)
        }
        let cid = state.createNewConversation(isBackground: false, select: true)
        state.setWorkspace(for: cid, path: f.ws.path)
        #expect(try await approval(state, f, cid, answer: .deny) == nil)
        #expect(!f.baselines.matches(f.repo()))
    }
}
