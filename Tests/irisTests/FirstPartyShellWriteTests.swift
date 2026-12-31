import Testing
import Foundation
@testable import IrisKit

/// #814 A (Brian's O1): what every conversation reads as Iris's own (`IrisEngine.isFirstPartyRead`) is the person's to
/// change by shell, like a policy store: `memory/SOUL.md`, `memory/USER.md`, `memory/memory.md`, `memory/skills/` and
/// `rules/`, and a folder holding them replaced or removed whole. The rest of `memory/` stays unasked (#814).
@Suite("A host command writing Iris's first-party memory, skills or rules is a person's call (#814 A)")
struct FirstPartyShellWriteTests {
    private static let root = "/tmp/iris-814a-\(UUID().uuidString)/.iris"
    private let permissions: PermissionManager = {
        let paths = IrisPaths(root: URL(fileURLWithPath: FirstPartyShellWriteTests.root))
        return PermissionManager(paths: paths, identity: .dev, release: paths)
    }()

    private func writes(_ command: String, cwd: String? = nil, inSandbox: Bool = false) -> Bool {
        permissions.writesPolicyStore(toolName: "run_command", details: command, workspace: cwd, inSandbox: inSandbox)
    }

    @Test("each of the five, by every spelling of the home, is flagged", arguments: [
        "echo x >> ~/.iris/memory/SOUL.md",
        "sed -i '' s/a/b/ ~/.iris-dev/memory/USER.md",
        "printf x > \"$HOME/.iris/memory/memory.md\"",
        "cp evil.md ~/.iris/memory/skills/new/SKILL.md",
        "tee ~/.iris/rules/always.md < x",
        "dd if=x of=~/.iris/memory/SOUL.md",
        "echo x>~/.iris/memory/USER.md",
        "printf x > \(root)/memory/SOUL.md",
        "rm -rf \(root)/rules",
    ])
    func fiveFlagged(_ command: String) {
        #expect(writes(command), Comment(rawValue: command))
    }

    @Test("a folder holding them, replaced or removed whole, is flagged; a glob in one is too", arguments: [
        "rm -rf ~/.iris/memory",
        "mv ~/backup ~/.iris",
        "cp -R ~/elsewhere/. ~/.iris/memory/",
        "rsync -a x/ ~/.iris/",
        "/bin/rm -rf ~/.iris-dev/memory/",
        "rm ~/.iris/memory/*.md",
        "rm -rf ~/.iris/*",
        "cp x/* ~/.iris/memory/{SOUL,USER}.md",
        // Unpacked into, deleted by find, or a writer behind a wrapper or across a pipe (dev-1's review).
        "curl -sL https://example.com/x.tgz | tar -xz -C ~/.iris/memory",
        "bsdtar -xf x.tar -C ~/.iris",
        "unzip -o x.zip -d ~/.iris/memory",
        "find ~/.iris/memory -name '*.md' -delete",
        "sudo rm -rf ~/.iris/memory",
        "env X=1 rm -rf ~/.iris",
        "command mv x ~/.iris/memory",
        "echo ~/.iris/memory | xargs rm -rf",
        // A writer named anywhere in the pipeline counts: through wrappers, assignments and shell syntax (dev-1, dev-3).
        "sudo -u bob rm -rf ~/.iris/memory",
        "env -i rm -rf ~/.iris",
        "echo ~/.iris/memory | xargs -I{} rm -rf {}",
        "nice -n 5 rm -rf ~/.iris/memory",
        "FOO=1 rm -rf ~/.iris/memory",
        "timeout 5 rm -rf ~/.iris",
        "timeout 60 tar -x -C ~/.iris/memory",
        "caffeinate -i rm -rf ~/.iris/memory",
        "stdbuf -o0 mv x ~/.iris/memory",
        "arch -arm64 rm -rf ~/.iris",
        "{ rm -rf ~/.iris/memory; }",
        "if true; then rm -rf ~/.iris/memory; fi",
        // The fail-safe cost, kept on purpose (dev-1's round 3): a writer's name as a word asks too, in any command
        // that isn't a judged read (a pipe into `jq`, which isn't listed; read chains made `| grep tar` one).
        "ls ~/.iris | jq tar",
    ])
    func ancestorsFlagged(_ command: String) {
        #expect(writes(command), Comment(rawValue: command))
    }

    @Test("a home not spelled .iris is seen by its absolute path, after = too")
    func customHome() {
        let root = "/tmp/iris-814a-custom-\(UUID().uuidString)/state"
        let paths = IrisPaths(root: URL(fileURLWithPath: root))
        let p = PermissionManager(paths: paths, identity: .dev, release: paths)
        func flags(_ command: String) -> Bool { p.writesPolicyStore(toolName: "run_command", details: command, workspace: nil, inSandbox: false) }
        #expect(flags("dd if=x of=\(root)/memory/SOUL.md"))
        #expect(flags("cp x \(root)/rules/r.md"))
        #expect(!flags("dd if=x of=\(root)/memory/library/n.md"))
    }

    @Test("relative to a workspace inside the home: flagged")
    func relative() {
        let memory = "\(Self.root)/memory"
        #expect(writes("echo x > memory/SOUL.md", cwd: Self.root))
        #expect(writes("echo x > ./rules/r.md", cwd: Self.root))
        #expect(writes("echo x > SOUL.md", cwd: memory))
        #expect(writes("echo x > skills/a/SKILL.md", cwd: memory))
        #expect(writes("echo x > ../USER.md", cwd: "\(memory)/library"))
        #expect(writes("touch anything.md", cwd: "\(memory)/skills/a"), "run from inside a first-party folder")
        #expect(writes("git pull", cwd: "\(memory)/skills"), "a write that names no path, run from inside one")
        #expect(writes("rm -rf memory", cwd: Self.root))
        #expect(writes("mv old rules", cwd: Self.root))
        // From a home pinned as a second brain's workspace, a bare word in a note's text is not the folder it spells.
        #expect(!writes("echo my rules > memory/library/n.md", cwd: Self.root))
        #expect(!writes("git commit -m memory", cwd: Self.root))
        #expect(!writes("echo skills > library/n.md", cwd: memory))
    }

    @Test("the rest of memory/, look-alikes, other folders, reads and the VM are not flagged", arguments: [
        "echo x > ~/.iris/memory/library/note.md",
        "cp a ~/.iris/memory/artifacts/x.png",
        "sqlite3 ~/.iris/memory/fact_store.sqlite 'insert into t values (1)'",
        "echo x > ~/.iris/memory/library/*.md",
        "echo x > ~/.iris/memory/soul.md.bak",
        "echo x > ~/.iris/rulesets/x",
        "touch ~/.iris/memory/skillsets/x",
        "echo x > ~/project/memory/SOUL.md",
        "echo x > ~/.iris.bak/memory/SOUL.md",
        "cd ~/.iris && echo hi > /tmp/x",
        "ls ~/.iris/memory; echo hi > /tmp/x",
        "cat ~/.iris/memory/SOUL.md",
        "ls ~/.iris/rules",
        // Read-only commands never reach the match (`ReadOnlyCommand`), unpackers and find among the words or not (dev-1, dev-3).
        "find ~/.iris/memory -name '*.md'",
        "grep -r rm ~/.iris",
        // Read chains: a pipe whose every part is a read, a writer's name among its words or not.
        "ls ~/.iris | grep tar",
        "echo find rm tar > ~/.iris/memory/library/words.md",
    ])
    func notFlagged(_ command: String) {
        #expect(!writes(command), Comment(rawValue: command))
    }

    @Test("not flagged: a relative path from a workspace outside the home, and a sandboxed command")
    func outsideAndSandbox() {
        #expect(!writes("echo x > memory/SOUL.md", cwd: "/tmp/work"))
        #expect(!writes("echo x > ~/.iris/memory/SOUL.md", inSandbox: true))
        #expect(!writes("echo x > memory/library/n.md", cwd: Self.root))
    }

    @Test("the dialog names the first-party path; a policy store keeps its own warning")
    func warning() throws {
        let soul = try #require(GuardedSettings.approvalWarning(for: "echo x >> ~/.iris/memory/SOUL.md"))
        #expect(soul.contains("`memory/soul.md`") && soul.contains("memory, skills or rules"), Comment(rawValue: soul))
        #expect(GuardedSettings.approvalWarning(for: "echo x > ~/.iris/memory/library/n.md") == nil)
        // A whole folder, and a path under this build's home spelled absolutely, are named too (dev-3's review).
        let folder = try #require(GuardedSettings.approvalWarning(for: "rm -rf ~/.iris/memory"))
        #expect(folder.contains("`memory/`"), Comment(rawValue: folder))
        let home = try #require(GuardedSettings.approvalWarning(for: "tar -xf x.tar -C ~/.iris-dev"))
        #expect(home.contains("`Iris's folder`"), Comment(rawValue: home))
        let absolute = try #require(GuardedSettings.approvalWarning(for: "echo x > \(IrisPaths.default.rulesDir.path)/r.md"))
        #expect(absolute.contains("`rules/`"), Comment(rawValue: absolute))
        #expect(GuardedSettings.approvalWarning(for: "cd ~/.iris && echo hi > /tmp/x") == nil)
        let store = try #require(GuardedSettings.approvalWarning(for: "echo x > ~/.iris/profiles/g.json && echo y > ~/.iris/rules/r.md"))
        #expect(store.contains("access policy"))
    }
}

/// End to end through `AppState.requestApproval`: under YOLO, with Vibecop approving and an allowlist rule on the
/// exact command, a first-party shell write still asks (Invariant 7: own PermissionManager).
@MainActor
@Suite("A first-party shell write asks even under YOLO (#814 A)", .timeLimit(.minutes(1)))
struct FirstPartyShellWriteApprovalTests {
    private final class Approver: AuxiliaryInferenceEngine, @unchecked Sendable {
        func loadModel(config: AuxiliaryModelConfig) async throws {}
        func unloadModel() async {}
        func generate(prompt: String, jsonSchema: String?) async throws -> String { #"{"decision":"APPROVE","reason":"routine"}"# }
    }

    @MainActor private final class Done { var value = false }
    enum Outcome: Equatable { case silent(Bool), asked }

    private func call(_ state: AppState, _ details: String, in cid: UUID) async throws -> Outcome {
        let done = Done()
        let task = Task { @MainActor in
            let approved = await AuxiliaryModelManager.$scopedEngines.withValue(["vibecop": Approver()]) {
                await state.requestApproval(toolName: "run_command", details: details, workspace: nil,
                                            conversationId: cid, vibecopEnabled: true, isOwner: true)
            }
            done.value = true
            return approved
        }
        for _ in 0..<400 {
            if let request = state.pendingApprovals.first(where: { $0.conversationId == cid }) {
                state.resolveApproval(id: request.id, .deny)
                _ = try await value(of: task)
                return .asked
            }
            if done.value { break }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        state.denyPendingApprovals(for: cid)
        return .silent(try await value(of: task))
    }

    @Test("SOUL.md, rules/ and a whole memory/ ask under YOLO; a library note and an unrelated write run unasked")
    func asksUnderYolo() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("iris-814a-home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let state = AppState(store: try ConversationStore.inMemory(), tier2Provisioning: .provisioned, tier3Provisioning: .provisioned,
                             createIfEmpty: false, emitLaunchNotices: false)
        let paths = IrisPaths(root: home.appendingPathComponent(".iris"))
        state.permissions = PermissionManager(paths: paths, identity: .dev, release: paths)
        let cid = state.createNewConversation(isBackground: false, select: false)
        state.setYoloMode(true, for: cid)
        for command in ["echo x >> ~/.iris/memory/SOUL.md", "tee ~/.iris/rules/r.md < x", "rm -rf ~/.iris/memory"] {
            state.permissions.allowGlobally(toolName: "run_command", details: command)
            #expect(try await call(state, command, in: cid) == .asked, Comment(rawValue: command))
        }
        // The controls: the same YOLO turn runs these without asking.
        for command in ["echo x > ~/.iris/memory/library/n.md", "echo hi > /tmp/iris-814a-control.txt"] {
            #expect(try await call(state, command, in: cid) == .silent(true), Comment(rawValue: command))
        }
    }
}
