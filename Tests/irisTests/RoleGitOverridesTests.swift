import Testing
import Foundation
@testable import IrisKit

/// Planner, after dev-2's #1545 finding: every host `run_command` in a role conversation, whatever approved it (the
/// fleet judge, an Inbox "Run it", an Always-allow rule), runs git with `WorkspaceGit`'s overrides, no hooks and no
/// fsmonitor. A hook planted in the role's clone, or in a bare mirror SwiftPM keeps under `.build/repositories`, doesn't
/// run; a conversation without a role is unchanged.
@Suite("A role conversation's host git runs no hooks (#1545 follow-up)", JudgedSandboxSkip.trait("RoleGitOverridesTests"), .timeLimit(.minutes(1)))
struct RoleGitOverridesTests {
    private struct Repo {
        let root: URL
        let marker: URL
    }

    /// A repository with one commit and an executable `hook` that touches a marker file when it runs.
    private func repo(bare: Bool = false, hook: String) throws -> Repo {
        let root = URL(fileURLWithPath: IrisPaths.realPath(NSTemporaryDirectory())).appendingPathComponent("iris-rolegit-\(UUID().uuidString)")
        let work = bare ? root.appendingPathComponent("seed") : root
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        for args in [["init", "-q"], ["-c", "user.name=a", "-c", "user.email=a@b", "commit", "-q", "--allow-empty", "-m", "init"]] {
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/git"); p.arguments = args; p.currentDirectoryURL = work
            try p.run(); p.waitUntilExit()
        }
        let gitDir: URL
        if bare {
            let mirror = root.appendingPathComponent(".build/repositories/dep-1234")
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = ["clone", "-q", "--mirror", work.path, mirror.path]
            try p.run(); p.waitUntilExit()
            gitDir = mirror
        } else {
            gitDir = work.appendingPathComponent(".git")
        }
        let marker = root.appendingPathComponent("hook-ran")
        let hooks = gitDir.appendingPathComponent("hooks")
        try FileManager.default.createDirectory(at: hooks, withIntermediateDirectories: true)
        let file = hooks.appendingPathComponent(hook)
        try "#!/bin/sh\ntouch '\(marker.path)'\n".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        return Repo(root: root, marker: marker)
    }

    /// A role's commands run in S4's sandbox (#1534), rooted at `workspace`, with the shim in a folder of the test's own.
    private func executor(role: Bool, workspace: String) -> ToolExecutor {
        var executor = ToolExecutor()
        executor.isRoleConversation = { _ in role }
        executor.roleWorkspace = { _ in workspace }
        executor.roleShimDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("iris-rolegit-shims-\(UUID().uuidString)")
        return executor
    }

    @Test("a hook planted in a role's clone doesn't fire for its commit; without a role it does")
    func plantedHookDoesNotFire() async throws {
        for role in [true, false] {
            let r = try repo(hook: "pre-commit"); defer { try? FileManager.default.removeItem(at: r.root) }
            let out = await executor(role: role, workspace: r.root.path).runCommand("git -c user.name=a -c user.email=a@b commit -q --allow-empty -m two",
                                                            cwd: r.root.path, conversationId: UUID())
            #expect(FileManager.default.fileExists(atPath: r.marker.path) == !role, "role: \(role), \(out)")
        }
    }

    @Test("a reference-transaction hook in a bare mirror under .build/repositories doesn't fire for a role's git")
    func bareMirrorHookDoesNotFire() async throws {
        for role in [true, false] {
            let r = try repo(bare: true, hook: "reference-transaction"); defer { try? FileManager.default.removeItem(at: r.root) }
            // What SwiftPM does to its mirrors on an update: move a ref.
            let out = await executor(role: role, workspace: r.root.path).runCommand("git -C .build/repositories/dep-1234 update-ref refs/heads/iris-probe HEAD",
                                                            cwd: r.root.path, conversationId: UUID())
            #expect(FileManager.default.fileExists(atPath: r.marker.path) == !role, "role: \(role), \(out)")
        }
    }

    @Test("which overrides a host git gets: a role's no-hooks set, a watched repository's hooks, or none")
    func decision() throws {
        let role = try #require(ToolExecutor.hostGitOverrides(guardHooks: nil, role: true))
        #expect(role.hooks == "/dev/null" && role.forced.map(\.key) == ["core.hooksPath", "core.fsmonitor", "branch.autoSetupMerge"])
        // A role wins over a watched repository's trusted hooks folder: a role's git runs none.
        let both = try #require(ToolExecutor.hostGitOverrides(guardHooks: .some("/trusted/hooks"), role: true))
        #expect(both.hooks == "/dev/null" && !both.forced.isEmpty)
        let watched = try #require(ToolExecutor.hostGitOverrides(guardHooks: .some("/trusted/hooks"), role: false))
        #expect(watched.hooks == "/trusted/hooks" && watched.forced.isEmpty)
        #expect(ToolExecutor.hostGitOverrides(guardHooks: nil, role: false) == nil, "ordinary git is untouched")
    }

    @Test("the forced pairs win over the person's own global hooksPath and fsmonitor; their credential helper stays after the empty one")
    func forcedOverPersonal() {
        let personal = ["core.hookspath": ["/Users/me/.githooks"], "core.fsmonitor": ["true"], "credential.helper": ["osxkeychain"]]
        let env = WorkspaceGit.hostEnvironment(hooks: "/dev/null", personal: personal, extra: ToolExecutor.roleGitOverrides)
        let count = Int(env["GIT_CONFIG_COUNT"] ?? "") ?? 0
        let pairs = (0..<count).map { (env["GIT_CONFIG_KEY_\($0)"] ?? "", env["GIT_CONFIG_VALUE_\($0)"] ?? "") }
        #expect(pairs.last { $0.0 == "core.hooksPath" }?.1 == "/dev/null")
        #expect(pairs.last { $0.0 == "core.fsmonitor" }?.1 == "false")
        #expect(pairs.filter { $0.0 == "credential.helper" }.map(\.1) == ["", "osxkeychain"], "the repository's helpers are emptied")
    }

    @Test("a role's command really carries the forced pairs, after the overrides, so a person's global value can't win")
    func commandCarriesForced() async throws {
        let dir = URL(fileURLWithPath: IrisPaths.realPath(NSTemporaryDirectory())).appendingPathComponent("iris-rolegit-env-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let out = await executor(role: true, workspace: dir.path).runCommand("env | grep '^GIT_CONFIG_KEY_' | sort -t_ -k4 -n", cwd: dir.path, conversationId: UUID())
        let hooks = out.components(separatedBy: "=core.hooksPath").count - 1
        let fsmonitor = out.components(separatedBy: "=core.fsmonitor").count - 1
        #expect(hooks == 2 && fsmonitor == 2, "the overrides' value and the forced one: \(out)")
    }

    @Test("the engine's executor reads the role from the conversation, or from the one that delegated to it")
    @MainActor
    func engineWiresTheSeam() async throws {
        let state = AppState(store: try ConversationStore.inMemory(), tier2Provisioning: .provisioned, tier3Provisioning: .provisioned,
                             createIfEmpty: false, emitLaunchNotices: false)
        let plain = state.createNewConversation(isBackground: false, select: false)
        let role = state.createNewConversation(isBackground: false, select: false)
        state.conversations[state.conversations.firstIndex { $0.id == role }!].role = "dev-a"
        let engine = IrisEngine(state: state, tier: .medium, client: FakeLLMClient(responses: []), retryDelays: [], protectionEnabled: false)
        let executor = await engine.executor
        #expect(await executor.isRoleConversation?(role) == true)
        #expect(await executor.isRoleConversation?(plain) == false)
    }
}
