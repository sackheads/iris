import Testing
import Foundation
@testable import IrisKit

/// #1919: a quoted body may hold a line feed and visible non-ASCII (an em-dash, an arrow, a check mark), since zsh takes
/// them literally there, so `CommandPattern.segments` models it instead of every caller's "can't model it" path. Outside
/// quotes nothing changed, and nothing hidden or canonically ambiguous is accepted anywhere.
@Suite("Quoted words may hold a newline and visible non-ASCII (#1919)", .timeLimit(.minutes(1)))
struct QuotedWordsTests {
    private func words(_ command: String) -> [[String]]? { CommandPattern.segments(command)?.map(\.words) }

    @Test("the issue's four gh bodies, and the like, are one word each")
    func widened() {
        #expect(words("gh pr comment 5 -b 'Fixed — see the test'") == [["gh", "pr", "comment", "5", "-b", "Fixed — see the test"]])
        #expect(words("gh issue create -t 'x' -b 'line one\nline two'") == [["gh", "issue", "create", "-t", "x", "-b", "line one\nline two"]])
        #expect(words("gh pr create --head b -t 'docs: → arrows' -b 'y'") == [["gh", "pr", "create", "--head", "b", "-t", "docs: → arrows", "-b", "y"]])
        #expect(words("gh issue comment 3 -b \"✔ 37 tests\"") == [["gh", "issue", "comment", "3", "-b", "✔ 37 tests"]])
        #expect(words("git commit -m \"fix: a line\nand a second, ✔️ café\"") == [["git", "commit", "-m", "fix: a line\nand a second, ✔️ café"]])
        // A newline inside quotes is part of the word, never a separator.
        #expect(words("echo 'a\n rm -rf x' && git status") == [["echo", "a\n rm -rf x"], ["git", "status"]])
    }

    @Test("still refused: a newline outside quotes, a quoted substitution or escape, and anything hidden or ambiguous",
          arguments: [
              "echo x\nrm -rf y", "git status\n", "echo a\n'b'",
              "echo \"$(whoami) — x\"", "echo \"`id` — x\"", "echo \"a\\\nb\"", "echo \"a — !b\"",
              "echo 'a\u{0}b'", "echo 'a\rb'", "echo 'a\r\nb'", "echo 'a\tb'", "echo 'a\u{85}b'", "echo 'a\u{2028}b'", "echo 'a\u{2029}b'",
              "echo 'a\u{202E}b'", "echo 'a\u{200B}b'", "echo 'a\u{200D}b'", "echo 'a\u{FEFF}b'", "echo 'a\u{2066}b'",
              "echo 'a\u{3164}b'", "echo 'a\u{E000}b'", "echo 'a\u{9F}b'",
              // A format character that isn't default-ignorable: U+0600 joins the character after it.
              "echo 'a\u{0600}-b'",
              // Blank but not hidden: a non-ASCII space and the braille blank read as spacing (dev-1's review).
              "echo 'a\u{A0}b'", "echo 'a\u{202F}b'", "echo 'a\u{2003}b'", "echo 'a\u{205F}b'", "echo 'a\u{3000}b'",
              "echo 'a\u{2800}b'",
              // Not in canonical form (a singleton canonical form replaces), or a mark on an ASCII character (a `-`
              // hasPrefix wouldn't see).
              "echo '\u{212B}'", "echo 'e\u{0301}'", "git log '-\u{0301}-output=x'", "ls '-\u{FE0F}la'", "cat '/\u{20DD}etc/passwd'", "echo x'\u{0301}'",
          ])
    func refused(_ command: String) {
        #expect(CommandPattern.segments(command) == nil, Comment(rawValue: command.debugDescription))
    }

    @Test("a quoted character the filesystem folds onto ASCII is refused, wherever it sits in the word")
    func foldsOntoASCII() {
        let derived = FilesystemFoldTests.derived
        #expect(!derived.isEmpty)
        for (scalar, _) in derived {
            let c = String(Character(scalar))
            for command in ["echo '\(c)'", "echo 'caf\u{E9} \(c)'", "git log '\(c)-output=x'"] {
                #expect(CommandPattern.segments(command) == nil, "scalar \(scalar.value)")
            }
        }
    }

    @Test("a saved prefix still names only the program and its verb, and matches the new forms only past it")
    func prefixes() {
        #expect(CommandPattern.alwaysAllowPrefixes("gh pr view 5 --comments -q 'x → y'") == [["gh", "pr", "view"]])
        #expect(CommandPattern.alwaysAllowPrefixes("git commit -m 'one\ntwo — ✔'") == [["git", "commit"]])
        // A program or verb only quoting could spell gets no prefix, as before.
        #expect(CommandPattern.alwaysAllowPrefixes("'gh' pr view 5") == [["gh", "pr", "view"]])
        #expect(CommandPattern.alwaysAllowPrefixes("'gh — x' pr view 5") == nil)
        #expect(CommandPattern.alwaysAllowPrefixes("'gh\nrm' pr view 5") == nil)
        #expect(CommandPattern.matchedPrefixes("gh pr view 5 -q 'x → y'", prefixes: [["gh", "pr", "view"]]) == [0])
        #expect(CommandPattern.matchedPrefixes("git commit -m 'a\nb'", prefixes: [["git", "commit"]]) == [0])
        #expect(CommandPattern.matchedPrefixes("gh pr merge 5 -b 'x → y'", prefixes: [["gh", "pr", "view"]]) == nil)
        #expect(CommandPattern.matchedPrefixes("gh pr 'view\nmerge' 5", prefixes: [["gh", "pr", "view"]]) == nil)
        #expect(CommandPattern.matchedPrefixes("gh pr 'view — ' 5", prefixes: [["gh", "pr", "view"]]) == nil)
    }

    @Test("a quoted newline is no chain: only a real separator makes a compound")
    func compound() {
        #expect(!CommandPattern.isCompound("git commit -m 'a\nb'"))
        #expect(!CommandPattern.isCompound("git commit -m 'a\ncd /tmp && rm x'"))
        #expect(CommandPattern.isCompound("git status; git commit -m 'a\nb'"))
    }

    @Test("host gh and git: a quoted body is read as words, so only what the words do decides")
    func hostVCS() {
        // On main every `gh` still asks; the words, not the text fallback, say so.
        #expect(HostVCSCommands.needsPerson("gh pr comment 5 -b 'Fixed — see the test'"))
        #expect(!HostVCSCommands.needsPerson("git commit -m 'one\ntwo — ✔'"))
        #expect(HostVCSCommands.needsPerson("git commit -m 'one\ntwo' && git push"))
        #expect(HostVCSCommands.needsPerson("echo 'x\n' && GIT_DIR=x git log"))
    }
}

/// #1919: the fleet judge's `.unmodelable` share drops only for a quoted newline or visible non-ASCII; the rest keep it.
@Suite("The judge models a quoted newline or em-dash, and nothing else new (#1919)")
struct QuotedWordsJudgeTests {
    private let base = FileManager.default.temporaryDirectory.appendingPathComponent("iris-1919-\(UUID().uuidString)")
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

    private func line(_ details: String) -> PermissionManager.HardLine? {
        permissions.judgeHardLine(toolName: "run_command", details: details, workspace: ws, inSandbox: false, home: home)
    }

    @Test("a commit message with an em-dash or a second line is the judge's now")
    func modelled() {
        #expect(line("git commit -m 'fix — the test'") == nil)
        #expect(line("git commit -m \"fix: one\n\nand two ✔\"") == nil)
    }

    @Test("what was unmodelable for another reason still is, and a quoted path is still a path")
    func stillLines() {
        #expect(line("git commit -m 'x — y' > Sources/x.swift") == .unmodelable)
        #expect(line("echo \"$(id) — x\"") == .unmodelable)
        #expect(line("echo 'a\u{202E}b'") == .unmodelable)
        #expect(line("echo x\ntouch y") == .unmodelable)
        #expect(line("cat '/etc/hosts\n'") == .outsideWorkspace)
        #expect(line("cat '\(home)/.ssh/id_ed25519'") == .secretShaped)
        #expect(line("cp 'x — y' '/tmp/out — z'") == .outsideWorkspace)
    }
}
