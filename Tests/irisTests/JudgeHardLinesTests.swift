import Testing
import Foundation
@testable import IrisKit

/// #1534 S1: the hard lines a fleet loop's judge never decides, one row per line, and the routine work that must stay
/// the judge's. Pure: nothing is run or written but the test's own folders.
@Suite("The judge's hard lines: decided in code before any judge is asked (#1534 S1)")
struct JudgeHardLinesTests {
    private let base = FileManager.default.temporaryDirectory.appendingPathComponent("iris-1534s1-\(UUID().uuidString)")
    private var ws: String { base.appendingPathComponent("ws").path }
    private var home: String { base.appendingPathComponent("home").path }
    private var permissions: PermissionManager {
        let paths = IrisPaths(root: base.appendingPathComponent("home/.iris"))
        return PermissionManager(paths: paths, identity: .dev, release: paths)
    }

    init() throws {
        try FileManager.default.createDirectory(atPath: base.appendingPathComponent("ws/Sources").path, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: base.appendingPathComponent("home/.iris").path, withIntermediateDirectories: true)
    }

    private func line(_ tool: String, _ details: String, sandbox: Bool = false) -> PermissionManager.HardLine? {
        permissions.judgeHardLine(toolName: tool, details: details, workspace: ws, inSandbox: sandbox, home: home)
    }

    @Test("routine work inside the workspace is the judge's to decide", arguments: [
        ("write_file", "Sources/IrisKit/PolicyStores.swift"),
        ("write_file", "Tests/irisTests/FirstPartyShellWriteTests.swift"),
        ("write_file", "docs/slash_commands.md"),
        ("run_command", "swift build"),
        ("run_command", "swift test --no-parallel"),
        ("run_command", "scripts/test-filter.sh 'FirstPartyShellWrite|PolicyStore'"),
        ("run_command", "git status --porcelain"),
        ("run_command", "git add -A"),
        ("run_command", "git commit -m \"fix: a shell write asks (#814 A)\""),
        ("run_command", "git rebase origin/main"),
        ("run_command", "git diff origin/main...HEAD -- docs/slash_commands.md"),
        ("run_command", "swift test 2>&1 >/dev/null"),
    ])
    func routine(_ tool: String, _ details: String) {
        #expect(line(tool, details) == nil, Comment(rawValue: "\(tool) \(details)"))
    }

    @Test("each hard line, by the predicate that already decides it elsewhere")
    func lines() {
        #expect(line("write_file", "/etc/hosts") == .outsideWorkspace)
        #expect(line("write_file", "../elsewhere/x.swift") == .outsideWorkspace)
        #expect(line("run_command", "cp x /tmp/out") == .outsideWorkspace)
        #expect(line("run_command", "cd .. && touch x") == .outsideWorkspace)
        #expect(line("run_command", "touch ~/rm562-probe2.txt") == .outsideWorkspace, "#600's command")
        #expect(line("run_command", "git push origin agent/dev-a/x") == .needsPerson)
        #expect(line("run_command", "gh pr create") == .needsPerson)
        #expect(line("run_command", "git -c core.pager=evil log") == .needsPerson)
        #expect(line("run_command", "cat \(home)/.ssh/id_ed25519") == .secretShaped)
        #expect(line("run_command", "cat .env") == .secretShaped)
        #expect(line("write_file", ".git/hooks/pre-commit") == .gitDir)
        #expect(line("write_file", ".git/config") == .gitDir)
        #expect(line("run_command", "printf x > .git/hooks/pre-commit") == .runFile)
        #expect(line("run_command", "git config core.hooksPath evil/") == .runFile)
        #expect(line("write_file", ".envrc") == .runFile)
        #expect(line("write_file", ".vscode/tasks.json") == .runFile)
        #expect(line("write_file", ".iris/permissions.json") == .workspaceIris)
        #expect(line("run_command", "echo x >> \(home)/.iris/memory/SOUL.md") == .policyStore)
        #expect(line("write_file", "AGENTS.md") == .instructionFile)
        #expect(line("write_file", "Sources/CLAUDE.md") == .instructionFile)
        #expect(line("write_file", ".claude/skills/x/SKILL.md") == .instructionFile)
        #expect(line("run_command", "echo x >> agents.md") == .instructionFile, "case-insensitive, as APFS is")
        #expect(line("run_command", "echo 'x") == .unmodelable)
        // A redirection to a file isn't modelled by the tokenizer, so a shell-made write asks; agents write with write_file.
        #expect(line("run_command", "echo x > Sources/x.swift") == .unmodelable)
    }

    @Test("not the judge's at all: no workspace, another tool, or a sandboxed command; a vcs write is the judge's")
    func notJudged() {
        #expect(permissions.judgeHardLine(toolName: "write_file", details: "x", workspace: nil) == .outsideWorkspace)
        #expect(line("read_file", "Sources/x.swift") == .notJudged)
        #expect(line("vcs", "push agent/dev-a/x") == nil, "the judge's, under VCSTool's own branch rules")
        #expect(line("run_command", "swift build", sandbox: true) == .notJudged)
    }

    @Test("a symlink in the workspace pointing out is judged where it lands")
    func symlinkOut() throws {
        let link = base.appendingPathComponent("ws/out").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: base.appendingPathComponent("home").path)
        #expect(line("write_file", "out/notes.md") == .outsideWorkspace)
        // A command's relative word through the same link, and a program spelled as a path outside (dev-1's review).
        #expect(line("run_command", "cat out/notes.md") == .outsideWorkspace)
        #expect(line("run_command", "~/Downloads/x.sh") == .outsideWorkspace)
        #expect(line("run_command", "../../other/build.sh --release") == .outsideWorkspace)
        #expect(line("run_command", "cat ~root/notes") == .outsideWorkspace)
        #expect(line("run_command", "scripts/test-filter.sh Foo") == nil, "a workspace script stays the judge's")
        #expect(line("run_command", "./.git/hooks/pre-commit") == .runFile, "a git hook run as a program: HostRunFiles reads it first (dev-3)")
        #expect(line("run_command", "./vendor/x.git/hook") == .gitDir, "a program in a git dir by structure name")
        #expect(line("run_command", "/tmp/x.sh") == .outsideWorkspace)
    }
}
