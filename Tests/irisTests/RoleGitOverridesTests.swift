import Testing
import Foundation
@testable import IrisKit

/// Planner, after dev-2's #1545 finding: every host `run_command` in a role conversation, whatever approved it (the
/// fleet judge, an Inbox "Run it", an Always-allow rule), runs git with `WorkspaceGit`'s overrides, no hooks and no
/// fsmonitor. A hook planted in the role's clone, or in a bare mirror SwiftPM keeps under `.build/repositories`, doesn't
/// run; a conversation without a role is unchanged.
@Suite("A role conversation's host git runs no hooks (#1545 follow-up)", .timeLimit(.minutes(1)))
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

    private func executor(role: Bool) -> ToolExecutor {
        var executor = ToolExecutor()
        executor.isRoleConversation = { _ in role }
        return executor
    }

    @Test("a hook planted in a role's clone doesn't fire for its commit; without a role it does")
    func plantedHookDoesNotFire() async throws {
        for role in [true, false] {
            let r = try repo(hook: "pre-commit"); defer { try? FileManager.default.removeItem(at: r.root) }
            let out = await executor(role: role).runCommand("git -c user.name=a -c user.email=a@b commit -q --allow-empty -m two",
                                                            cwd: r.root.path, conversationId: UUID())
            #expect(FileManager.default.fileExists(atPath: r.marker.path) == !role, "role: \(role), \(out)")
        }
    }

    @Test("a reference-transaction hook in a bare mirror under .build/repositories doesn't fire for a role's git")
    func bareMirrorHookDoesNotFire() async throws {
        for role in [true, false] {
            let r = try repo(bare: true, hook: "reference-transaction"); defer { try? FileManager.default.removeItem(at: r.root) }
            // What SwiftPM does to its mirrors on an update: move a ref.
            let out = await executor(role: role).runCommand("git -C .build/repositories/dep-1234 update-ref refs/heads/iris-probe HEAD",
                                                            cwd: r.root.path, conversationId: UUID())
            #expect(FileManager.default.fileExists(atPath: r.marker.path) == !role, "role: \(role), \(out)")
        }
    }

    @Test("a role's git is forced to no hooks and no fsmonitor, last, over the person's own and the repository's")
    func forcedLast() async {
        let env = await ToolExecutor.gitOverrideEnvironment(hooks: "/dev/null", base: ProcessInfo.processInfo.environment, vmWritable: [],
                                                            extra: ToolExecutor.roleGitOverrides)
        let count = Int(env["GIT_CONFIG_COUNT"] ?? "") ?? 0
        let pairs = (0..<count).map { (env["GIT_CONFIG_KEY_\($0)"] ?? "", env["GIT_CONFIG_VALUE_\($0)"] ?? "") }
        #expect(pairs.last { $0.0 == "core.hooksPath" }?.1 == "/dev/null")
        #expect(pairs.last { $0.0 == "core.fsmonitor" }?.1 == "false")
        #expect(pairs.contains { $0.0 == "credential.helper" && $0.1.isEmpty }, "the repository's credential helpers are emptied")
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
