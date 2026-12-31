import Foundation

/// What an "Always Allow" on a `run_command` saves, and what such a rule matches (#1102).
///
/// A rule used to be the whole command, byte for byte, so it never matched again: `cd /tmp &&`,
/// a `| tail -40`, a different `--filter` or a token in a header made each one unique. A *prefix*
/// rule names what the command actually does, its program and (for the tools that have them) its
/// subcommand, `git status` or `swift test`, and matches any later command whose parts each start
/// with a saved prefix.
///
/// Conservative like `ReadOnlyCommand`, for the same reason: a wrong "no match" costs a prompt; a
/// wrong match runs something nobody approved. The tokenizer refuses every shell feature it does
/// not model (substitution, redirection to a file, subshells, globs, variables, background `&`),
/// so the words after a prefix can only ever be plain arguments to that one program. A prefix is
/// never made for a program where "any arguments" means "any code" (`neverGeneralized`), for a
/// subcommand off its tool's list, or for a program spelled as a path other than a workspace script's
/// (`scripts/x.sh`, matched only from the workspace's root, since a `cd` would move it). Prefix rules apply to attended calls only: an unattended run keeps
/// its grant and exact rules (`PermissionManager.match`).
enum CommandPattern {
    /// One simple command of a chain or pipeline. `afterPipe` when its input is the previous
    /// command's output.
    struct Segment: Equatable {
        var words: [String]
        var afterPipe: Bool
    }

    // MARK: Tokenizer

    /// Splits `command` on `&&`, `||`, `;` and `|` into simple commands of plain words, or nil for
    /// anything outside that subset. Words are plain characters, and single or double quotes (no `$`, backtick,
    /// backslash or `!` inside double quotes), whose body may also hold a line feed and visible non-ASCII
    /// (`isQuotable`, #1919), where `ReadOnlyCommand.words` stays ASCII. Every word is `isFaithful`. The only
    /// redirections understood are the harmless ones (`2>&1`, `>/dev/null`, `2>/dev/null`,
    /// `&>/dev/null`), which are dropped; any other `<`, `>` or lone `&` refuses.
    static func segments(_ command: String) -> [Segment]? {
        chain(command)?.map { Segment(words: $0.words, afterPipe: $0.separator == .pipe) }
    }

    /// What joins a part to the one before it.
    enum Separator: Equatable { case and, or, semicolon, pipe }

    /// One simple command of a chain, as `segments` splits it, with where it stands in the command (read chains): the
    /// separator before it (nil for the first), the scalar range from its first word's start to its last word's end,
    /// and whether a harmless redirection sits inside that range, between its words.
    struct ChainPart: Equatable {
        var words: [String]
        var separator: Separator?
        var span: Range<Int>
        var redirectBetweenWords: Bool
    }

    /// `segments`' tokenizer, keeping each part's separator and span. The one grammar both an Always Allow rule and a
    /// silent host read judge a chain by (`ReadOnlyCommand.chain`), so the two can't disagree about what a chain is.
    static func chain(_ command: String) -> [ChainPart]? {
        let chars = Array(command.unicodeScalars)
        var parts: [ChainPart] = []
        var words: [String] = []
        var current = ""
        var inWord = false
        var separator: Separator?
        var firstStart: Int?
        var lastEnd = 0
        var redirects: [Int] = []

        func startWord(at i: Int) {
            if !inWord, firstStart == nil { firstStart = i }
            inWord = true
        }
        func endWord(at i: Int) {
            if inWord { words.append(current); current = ""; inWord = false; lastEnd = i }
        }
        func endPart(at i: Int, next: Separator?) -> Bool {
            endWord(at: i)
            guard !words.isEmpty, let start = firstStart else { return false }
            parts.append(ChainPart(words: words, separator: separator, span: start..<lastEnd,
                                   redirectBetweenWords: redirects.contains { $0 > start && $0 < lastEnd }))
            words = []
            separator = next
            firstStart = nil
            redirects = []
            return true
        }

        var i = 0
        while i < chars.count {
            if !inWord, let skip = harmlessRedirectLength(chars, at: i) {
                redirects.append(i)
                i += skip
                continue
            }
            let c = chars[i]
            switch c {
            case " ", "\t":
                endWord(at: i)
            case "&":
                guard i + 1 < chars.count, chars[i + 1] == "&", endPart(at: i, next: .and) else { return nil }
                i += 1
            case "|":
                if i + 1 < chars.count, chars[i + 1] == "|" {
                    guard endPart(at: i, next: .or) else { return nil }
                    i += 1
                } else {
                    guard endPart(at: i, next: .pipe) else { return nil }
                }
            case ";":
                guard endPart(at: i, next: .semicolon) else { return nil }
            case "'", "\"":
                guard let close = chars[(i + 1)...].firstIndex(of: c) else { return nil }
                let body = chars[(i + 1)..<close]
                let allowed = c == "'" ? body.allSatisfy(isQuotable)
                                       : body.allSatisfy { isQuotable($0) && !"$`\\!".unicodeScalars.contains($0) }
                guard allowed else { return nil }
                startWord(at: i)
                current.unicodeScalars.append(contentsOf: body)
                i = close
            case "=", "%":
                // zsh expands a word starting `=cmd`, and `%` starts a job spec: only after a real
                // character (`ReadOnlyCommand.words`).
                guard !current.isEmpty else { return nil }
                current.unicodeScalars.append(c)
            default:
                guard isPlain(c) else { return nil }
                startWord(at: i)
                current.unicodeScalars.append(c)
            }
            i += 1
        }
        guard endPart(at: chars.count, next: nil), parts.allSatisfy({ $0.words.allSatisfy(isFaithful) }) else { return nil }
        return parts
    }

    /// The length of a harmless redirection starting at `i` (at a word's start), or nil.
    private static func harmlessRedirectLength(_ chars: [Unicode.Scalar], at i: Int) -> Int? {
        func boundary(_ j: Int) -> Bool {
            j >= chars.count || [" ", "\t", ";", "|", "&"].contains(chars[j])
        }
        func matches(_ text: String, at j: Int) -> Bool {
            let scalars = Array(text.unicodeScalars)
            guard j + scalars.count <= chars.count else { return false }
            return Array(chars[j..<(j + scalars.count)]) == scalars
        }
        if matches("2>&1", at: i), boundary(i + 4) { return 4 }
        for op in ["&>", "2>", "1>", ">"] where matches(op, at: i) {
            var j = i + op.unicodeScalars.count
            while j < chars.count, chars[j] == " " { j += 1 }
            if matches("/dev/null", at: j), boundary(j + 9) { return j + 9 - i }
            return nil
        }
        return nil
    }

    /// What a quoted span may hold (#1919): printable ASCII, a line feed, and a non-ASCII character a reader can see.
    /// zsh takes each literally inside quotes, so a body with an em-dash or a second line stays one word. Never a
    /// control (a lone carriage return, U+0085), a format character (bidi, zero-width), a line or paragraph separator,
    /// private use, unassigned, or another character that draws blank: what `containsHiddenCharacters` and the guard's
    /// strip count as hidden, and a non-ASCII space or the braille blank, which a run of reads as spacing in the dialog
    /// (#334, dev-1's review). A variation selector stays, so `✔️` is one.
    private static func isQuotable(_ c: Unicode.Scalar) -> Bool {
        if (0x20...0x7E).contains(c.value) || c == "\n" { return true }
        guard !c.isASCII, c != "\u{2800}" else { return false }
        switch c.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .spaceSeparator, .privateUse, .unassigned, .surrogate: return false
        default: return !c.properties.isDefaultIgnorableCodePoint || c.properties.isVariationSelector
        }
    }

    /// Whether Swift reads `word` as zsh hands it to the program (#1919). Swift compares strings by canonical
    /// equivalence and by character, while the program gets bytes, and the filesystem folds names
    /// (`FilesystemFold.foldsOntoASCII`): a non-ASCII character can equal or open an ASCII one, and a mark after a `-`
    /// or a `/` makes one character that `hasPrefix("-")` or `contains("/")` doesn't see. So a word canonical form would
    /// change, or holding a character that folds onto ASCII, is refused, and so is a mark or a grapheme extender (a
    /// variation selector too) on an ASCII character or at the word's start. Then a word matches a rule or a check
    /// exactly when its bytes do.
    private static func isFaithful(_ word: String) -> Bool {
        let scalars = Array(word.unicodeScalars)
        guard !scalars.allSatisfy(\.isASCII) else { return true }
        guard !scalars.contains(where: FilesystemFold.foldsOntoASCII) else { return false }
        guard Array(word.precomposedStringWithCanonicalMapping.unicodeScalars) == scalars else { return false }
        for (i, c) in scalars.enumerated() where c.properties.isGraphemeExtend || [.nonspacingMark, .spacingMark, .enclosingMark].contains(c.properties.generalCategory) {
            guard i > 0, !scalars[i - 1].isASCII else { return false }
        }
        return true
    }

    private static func isPlain(_ c: Unicode.Scalar) -> Bool {
        switch c {
        case "a"..."z", "A"..."Z", "0"..."9", "_", ".", "/", ",", ":", "@", "+", "-", "~": return true
        default: return false
        }
    }

    // MARK: Parts that need no rule

    /// A part that only rides along in a chain: `pwd`, `true`, `echo`, or a filter on the right of
    /// a pipe that reads nothing but its input. (`cd` is handled in `alwaysAllowPrefixes` and
    /// `matchedPrefixes`, where `matchedPrefixes` checks it stays inside the workspace.) On its
    /// own it is never enough: a command matches only when at least one part matched a rule
    /// (`matchedPrefixes`).
    static func isRideAlong(_ segment: Segment) -> Bool {
        let words = segment.words
        switch words[0] {
        case "cd": return !segment.afterPipe && (words.count == 1 || (words.count == 2 && !words[1].hasPrefix("-")))
        case "pwd", "true": return words.count == 1
        case "echo": return true
        default: return segment.afterPipe && isPipeFilter(words)
        }
    }

    private typealias Flags = ReadOnlyCommand.Flags

    /// Filters and how many operands each may take: none (anything more would be a file to read),
    /// or a grep's pattern. `-f` (a pattern file) is left off every grep.
    private static let filters: [String: (flags: Flags, operands: Int)] = {
        let grep = Flags(short: Set("ivnlLcwxEFhHoqs"), shortValued: Set("emABC"),
                         long: ["ignore-case", "invert-match", "line-number", "count", "word-regexp", "fixed-strings"],
                         longValued: ["color", "colour"])
        return [
            "head": (Flags(shortValued: Set("nc")), 0),
            "tail": (Flags(short: Set("q"), shortValued: Set("nc")), 0),
            "wc": (Flags(short: Set("lwcm")), 0),
            "sort": (Flags(short: Set("rnufbhV"), shortValued: Set("kt")), 0),
            "uniq": (Flags(short: Set("cdiu")), 0),
            "cut": (Flags(shortValued: Set("dfc")), 0),
            "grep": (grep, 1), "egrep": (grep, 1), "fgrep": (grep, 1),
            "rg": (Flags(short: Set("inlcwvFSsHNo"), shortValued: Set("eABCm")), 1),
        ]
    }()

    private static func isPipeFilter(_ words: [String]) -> Bool {
        guard let (flags, maxOperands) = filters[words[0]] else { return false }
        var operands = 0
        var patternFlag = false
        var i = 1
        while i < words.count {
            let arg = words[i]
            i += 1
            // `head -15`, `tail -40`: the old count form.
            if words[0] == "head" || words[0] == "tail", arg.count > 1, arg.hasPrefix("-"), arg.dropFirst().allSatisfy(\.isNumber) { continue }
            guard arg.hasPrefix("-"), arg != "-", arg != "--" else { operands += 1; continue }
            if arg.hasPrefix("--") {
                let body = arg.dropFirst(2)
                let name = String(body.prefix { $0 != "=" })
                if body.contains("=") {
                    guard flags.longValued.contains(name) else { return false }
                } else if flags.longValued.contains(name) {
                    guard i < words.count else { return false }
                    i += 1
                } else if !flags.long.contains(name) {
                    return false
                }
                continue
            }
            var cluster = Substring(arg.dropFirst())
            while let c = cluster.first {
                cluster = cluster.dropFirst()
                if flags.short.contains(c) { continue }
                guard flags.shortValued.contains(c) else { return false }
                if c == "e" { patternFlag = true }
                if cluster.isEmpty {
                    guard i < words.count else { return false }
                    i += 1
                }
                break
            }
        }
        return operands <= (patternFlag ? 0 : maxOperands)
    }

    // MARK: Prefixes

    /// Programs no prefix is ever made for: with any arguments they run any code, reach anywhere
    /// on the network, or destroy or rewrite files or settings. An Always Allow on one of these
    /// saves the exact command, as before.
    static let neverGeneralized: Set<String> = [
        "sh", "bash", "zsh", "fish", "dash", "ksh", "csh", "tcsh",
        "python", "python2", "python3", "node", "deno", "bun", "ruby", "perl", "php", "lua", "osascript",
        "awk", "gawk", "sed", "sqlite3", "jq", "make", "npx", "uvx", "pipx", "xcrun",
        "env", "xargs", "sudo", "doas", "su", "nohup", "exec", "eval", "command", "builtin", "time", "nice",
        "timeout", "watch", "find", "parallel",
        "curl", "wget", "ssh", "scp", "sftp", "rsync", "nc", "ncat", "telnet", "ftp",
        "rm", "rmdir", "mv", "cp", "ln", "chmod", "chown", "chgrp", "dd", "tee", "truncate", "shred",
        "open", "launchctl", "security", "kill", "killall", "pkill", "crontab", "at",
        "diskutil", "tccutil", "networksetup", "pmset", "shutdown", "reboot", "csrutil", "spctl", "dscl",
    ]

    /// Programs whose arguments carry no verb worth keeping: only programs with a flag allowlist in
    /// `ReadOnlyCommand`, which is also re-checked at match time so no write/exec flag slips in.
    private static let wholePrograms: Set<String> = Set(ReadOnlyCommand.programs.keys).subtracting(ReadOnlyCommand.pipeTails)
        .union(["date"])

    /// Read-only verbs for an unlisted tool (`tailscale status`, `diskutil list`): any other verb
    /// saves the exact command so nested CLIs (`gcloud compute ...`, `terraform apply`) don't widen.
    private static let unlistedReadVerbs: Set<String> = [
        "status", "list", "ls", "show", "get", "describe", "version", "info", "inspect", "logs", "help",
    ]

    /// Tools with subcommands: the subcommands a prefix may be made for, and how many words the
    /// prefix keeps (2: `swift test`; 3: `npm run build`, `gh pr view`). Any other subcommand saves
    /// the exact command. Destructive or program-running git subcommands (`branch`, `checkout`,
    /// `restore`, `stash`, `remote`, `reflog`, `tag`, `grep`) are left out; `rebase` is in, with only the options in
    /// `rebaseAllowedOptions`, and of `worktree` only `add` (`prefix(for:)`), placed beside the workspace.
    private static let subcommands: [String: [String: Int]] = [
        "git": Dictionary(uniqueKeysWithValues: [
            "status", "diff", "log", "show", "add", "commit", "switch", "fetch", "pull",
            "rev-parse", "ls-files", "blame", "merge-base", "describe", "shortlog", "rebase",
        ].map { ($0, 2) }),
        "swift": ["build": 2, "test": 2],
        "npm": ["test": 2, "run": 3, "ls": 2, "outdated": 2],
        "pnpm": ["test": 2, "run": 3, "ls": 2, "outdated": 2],
        "yarn": ["test": 2, "run": 3],
        "cargo": ["build": 2, "test": 2, "check": 2, "clippy": 2, "fmt": 2, "doc": 2, "tree": 2],
        "go": ["build": 2, "test": 2, "vet": 2, "list": 2],
        "gh": ["pr": 3, "issue": 3, "run": 3, "workflow": 3, "release": 3],
        "docker": ["ps": 2, "images": 2, "logs": 2, "inspect": 2, "version": 2, "info": 2],
        "container": ["list": 2, "ls": 2, "images": 2, "logs": 2, "inspect": 2],
        "kubectl": ["get": 2, "describe": 2, "logs": 2, "top": 2, "version": 2, "explain": 2],
        "brew": ["list": 2, "info": 2, "search": 2, "outdated": 2, "doctor": 2, "deps": 2],
        "pip": ["list": 2, "show": 2, "freeze": 2],
        "pip3": ["list": 2, "show": 2, "freeze": 2],
        "defaults": ["read": 2],
        "systemctl": ["status": 2, "is-active": 2, "list-units": 2],
    ]

    /// git long options a prefix never covers, wherever they stand (or any 3+ char abbreviation of
    /// one, since git accepts unambiguous prefixes): each runs a program or writes a file.
    private static let gitDeniedLongArgs = [
        "upload-pack", "receive-pack", "exec", "open-files-in-pager", "output", "ext-diff", "textconv",
    ]

    /// A word a saved prefix may hold: plain, no `=`, no quotes or spaces.
    private static func isRuleWord(_ word: String) -> Bool {
        !word.isEmpty && word.unicodeScalars.allSatisfy { c in
            switch c {
            case "a"..."z", "A"..."Z", "0"..."9", "_", ".", "/", ":", "@", "+", "-": return true
            default: return false
            }
        }
    }

    private static func resolvedInsideWorkspace(_ path: String, cwd: String, workspaceReal: String) -> String? {
        let resolved = ToolExecutor.resolvePath(path, cwd: cwd)
        let real = IrisPaths.realPath(resolved)
        guard real == workspaceReal || real.hasPrefix(workspaceReal == "/" ? "/" : workspaceReal + "/") else {
            return nil
        }
        return real
    }

    private static let nonPathWholePrograms: Set<String> = [
        "pwd", "whoami", "uname", "date", "which", "basename", "dirname", "echo",
    ]
    private static let searchWholePrograms: Set<String> = ["grep", "egrep", "fgrep", "rg"]

    /// Whether a bare-program (`wholePrograms`) command's file-reading paths all stay inside
    /// `workspaceReal`. Non-file programs (`pwd`, `uname`, `date`, `which`, ...) need no path
    /// check; file-reading programs (`cat`, `ls`, `rg`, `grep`, ...) require a workspace and
    /// resolve every path operand (plus `-f` pattern files) inside it.
    private static func bareProgramStaysInWorkspace(_ words: [String], cwd: String?, workspaceReal: String?) -> Bool {
        let program = words[0]
        if nonPathWholePrograms.contains(program) { return true }
        guard let ws = workspaceReal else { return false }
        let base = cwd ?? ws
        guard let flags = ReadOnlyCommand.programs[program] else { return false }

        var operands: [String] = []
        var pathFlagValues: [String] = []
        var hasPatternFlag = false
        let args = Array(words.dropFirst())
        var i = 0
        while i < args.count {
            let arg = args[i]
            i += 1
            if arg == "--" {
                operands.append(contentsOf: args[i...])
                break
            }
            guard arg.hasPrefix("-"), arg != "-" else {
                operands.append(arg)
                continue
            }
            if arg.hasPrefix("--") {
                let body = arg.dropFirst(2)
                let name = String(body.prefix { $0 != "=" })
                if program == "rg", name == "files" { hasPatternFlag = true }
                if !body.contains("="), flags.longValued.contains(name), i < args.count {
                    i += 1
                }
                continue
            }
            var cluster = Substring(arg.dropFirst())
            while let c = cluster.first {
                cluster = cluster.dropFirst()
                guard flags.shortValued.contains(c) else { continue }
                let value: String?
                if !cluster.isEmpty {
                    value = String(cluster)
                } else if i < args.count {
                    value = args[i]
                    i += 1
                } else {
                    value = nil
                }
                if c == "e" || c == "f" { hasPatternFlag = true }
                if c == "f", searchWholePrograms.contains(program), let value {
                    pathFlagValues.append(value)
                }
                break
            }
        }

        let operandPaths = searchWholePrograms.contains(program) && !hasPatternFlag && !operands.isEmpty
            ? Array(operands.dropFirst())
            : operands
        let paths = (operandPaths + pathFlagValues).filter { $0 != "-" }
        return paths.allSatisfy { resolvedInsideWorkspace($0, cwd: base, workspaceReal: ws) != nil }
    }

    /// The words a prefix is judged against: git's two harmless global options (`-C <dir>`,
    /// `--no-pager`) dropped, or nil when the part can't be matched by a prefix at all (any program
    /// spelled with a path `/`, since a `cd` moves relative paths and an explicit path could point
    /// anywhere; git with any other global option or a denied argument; or `-C <dir>` outside the
    /// workspace when matching).
    static func canonicalWords(_ segment: Segment, cwd: String? = nil, workspaceReal: String? = nil,
                               enforceWorkspace: Bool = false) -> [String]? {
        var words = segment.words
        let program = words[0]
        guard isRuleWord(program), !program.hasPrefix("-") else { return nil }
        // A rule names a program as the filesystem finds it, so only its folded spelling gets one (`FilesystemFold`): the
        // checks below (`neverGeneralized`, git's refusals) compare it exactly, and another spelling would step around them.
        guard FilesystemFold.fold(program) == program else { return nil }
        if program.contains("/") {
            // #1428: a script in the workspace, by its path there. Matched only from the workspace's root (a `cd`
            // would make the same spelling another file) and only when that path is the file itself, not a link out.
            guard let script = workspaceScript(program) else { return nil }
            if enforceWorkspace {
                guard let ws = workspaceReal, cwd == nil || cwd == ws else { return nil }
                let full = ws + "/" + script
                guard FileManager.default.fileExists(atPath: full), IrisPaths.realPath(full) == full else { return nil }
            }
            words[0] = script
            return words
        }
        guard program == "git" else { return words }
        var out = ["git"]
        var i = 1
        while i < words.count, words[i].hasPrefix("-") {
            switch words[i] {
            case "-C":
                guard i + 1 < words.count else { return nil }
                if enforceWorkspace {
                    guard let ws = workspaceReal,
                          resolvedInsideWorkspace(words[i + 1], cwd: cwd ?? ws, workspaceReal: ws) != nil else {
                        return nil
                    }
                }
                i += 2
            case "--no-pager":
                i += 1
            default:
                return nil
            }
        }
        out.append(contentsOf: words[i...])
        let denied = out.dropFirst().contains { arg in
            if arg.hasPrefix("-O") { return true }
            guard arg.hasPrefix("--") else { return false }
            let name = String(arg.dropFirst(2).prefix { $0 != "=" })
            return name.count >= 3 && gitDeniedLongArgs.contains { $0.hasPrefix(name) }
        }
        if denied { return nil }
        if out.count >= 2, out[1] == "rebase", rebaseRunsAProgram(out.dropFirst(2)) { return nil }
        if enforceWorkspace, out.count >= 3, out[1] == "worktree", out[2] == "add" {
            // #1428: a new worktree goes beside the workspace or inside it, never anywhere else.
            guard let ws = workspaceReal, let path = worktreeAddPath(out.dropFirst(3)),
                  worktreeTargetAllowed(path, cwd: cwd ?? ws, workspaceReal: ws) else { return nil }
        }
        return out
    }

    /// A workspace-relative script path in its one spelling (`./scripts/x.sh` is `scripts/x.sh`), or nil for an absolute,
    /// home-relative or `..` path, or one with an empty or `.` component.
    static func workspaceScript(_ program: String) -> String? {
        var path = Substring(program)
        while path.hasPrefix("./") { path = path.dropFirst(2) }
        guard !path.hasPrefix("/"), !path.hasPrefix("~") else { return nil }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 2, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        return String(path)
    }

    /// #1428 (planner's ruling on dev-1's #1434 review): the only options a covered `git rebase` may carry, each a whole
    /// token as written here. Everything else can run a program
    /// (`--exec`/`-x`, `--interactive`/`-i`, `--edit-todo` run a command or the sequence editor; `--strategy`/`-s` runs
    /// `git-merge-<name>` from PATH; `-S` runs the configured gpg) or might, and git accepts any unambiguous long
    /// abbreviation (`--in`), so a list of hazards can't be complete: an option off this list gets no prefix.
    static let rebaseAllowedOptions: Set<String> = ["--onto", "--continue", "--abort", "--skip"]

    private static func rebaseRunsAProgram(_ args: ArraySlice<String>) -> Bool {
        args.contains { arg in
            arg.hasPrefix("-") && !rebaseAllowedOptions.contains(arg)
        }
    }

    /// The planner's ruling on dev-2's #1434 review: a new worktree is a direct child of the workspace's parent named
    /// `<workspace's name>-…` (`~/src/iris-1434` beside `~/src/iris`), never when that parent is the home folder or above
    /// it; or a folder inside the workspace with no component starting with `.`. The target is resolved with `realPath`
    /// first, so a `..` or an existing link can't lead elsewhere. `home` is injectable so a test needs no real home.
    static func worktreeTargetAllowed(_ path: String, cwd: String, workspaceReal: String,
                                      home: String = IrisPaths.realPath(NSHomeDirectory())) -> Bool {
        let target = IrisPaths.realPath(ToolExecutor.resolvePath(path, cwd: cwd))
        let name = (target as NSString).lastPathComponent
        let container = (target as NSString).deletingLastPathComponent
        let parent = (workspaceReal as NSString).deletingLastPathComponent
        if container == parent {
            let sibling = (workspaceReal as NSString).lastPathComponent + "-"
            return name.hasPrefix(sibling) && name.count > sibling.count
                && parent != "/" && parent != home && !home.hasPrefix(parent + "/")
        }
        guard target.hasPrefix(workspaceReal + "/") else { return false }
        return !target.dropFirst(workspaceReal.count).split(separator: "/").contains { $0.hasPrefix(".") }
    }

    /// The path a covered `git worktree add` creates: only `[-b <name>] [--detach] <path> [<commit-ish>]` (planner's
    /// ruling, #1434), so nil for any other option, a value or positional starting with `-`, or more than two positionals.
    private static func worktreeAddPath(_ args: ArraySlice<String>) -> String? {
        var positionals: [String] = []
        var i = args.startIndex
        while i < args.endIndex {
            let arg = args[i]
            if arg == "-b" {
                guard i + 1 < args.endIndex, !args[i + 1].hasPrefix("-") else { return nil }
                i += 2
                continue
            }
            if arg == "--detach" { i += 1; continue }
            guard !arg.hasPrefix("-") else { return nil }
            positionals.append(arg)
            i += 1
        }
        return (1...2).contains(positionals.count) ? positionals[0] : nil
    }

    /// The prefix an Always Allow saves for one part, or nil when this part gets none.
    static func prefix(for segment: Segment) -> [String]? {
        guard let words = canonicalWords(segment) else { return nil }
        let program = words[0]
        guard !neverGeneralized.contains(program) else { return nil }
        if program.contains("/") { return [program] }
        if program == "git", words.count >= 3, words[1] == "worktree" {
            return words[2] == "add" ? ["git", "worktree", "add"] : nil
        }
        if let subs = subcommands[program] {
            guard words.count >= 2, let depth = subs[words[1]], words.count >= depth else { return nil }
            let prefix = Array(words.prefix(depth))
            return prefix.allSatisfy({ isRuleWord($0) && !$0.hasPrefix("-") }) ? prefix : nil
        }
        if wholePrograms.contains(program) { return [program] }
        // Unlisted tools: only a short read-only verb list, never the program alone or arbitrary verbs.
        guard words.count >= 2, unlistedReadVerbs.contains(words[1]) else { return nil }
        return [program, words[1]]
    }

    /// Why an edited Always Allow rule was refused (#1137), each with the sentence the dialog shows.
    enum EditRefusal: Error, Equatable {
        case empty
        case notPlainWords
        case mustStartWithProposed(String)
        case notFromTheCommand
        case wholeProgramCannotNarrow

        var message: String {
            switch self {
            case .empty: return "The rule can't be empty."
            case .notPlainWords: return "Use plain words separated by single spaces: letters, digits and _ . / : @ + - only (no quotes, '=', shell characters or hidden characters)."
            case .mustStartWithProposed(let proposed): return "The rule must start with `\(proposed)`: it can only be narrowed, never widened."
            case .notFromTheCommand: return "Each added word must be the next word of this command, in order."
            case .wholeProgramCannotNarrow: return "A rule for this program can't be narrowed; use the proposed rule or the exact command."
            }
        }
    }

    /// The words of an edited Always Allow rule, or why it was refused (#1137). An edit can only
    /// NARROW what the derivation already deemed safe (`prefix(for:)`: `neverGeneralized`, the
    /// subcommand tables), by construction: it is plain words (`isRuleWord`, which also refuses
    /// hidden and invisible characters), separated by single spaces, it extends `derived`, and it is
    /// a word-prefix of the words a match compares (`canonicalWords`) for the part of `command`
    /// that `derived` was made for. So it can never be broader than `derived`, never name another
    /// program or subcommand, and never hold a word the command did not.
    /// A one-word prefix (a read-only whole program: `ls`, `cat`, `grep`) is not narrowed: its
    /// match-time read-only and workspace checks (`matchedPrefixes`) key on the prefix being one
    /// word, so a longer one would skip them.
    static func validatedEdit(_ text: String, derived: [String], command: String) -> Result<[String], EditRefusal> {
        guard !text.isEmpty else { return .failure(.empty) }
        let words = text.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard words.allSatisfy(isRuleWord) else { return .failure(.notPlainWords) }
        if words == derived { return .success(derived) }
        guard derived.count >= 2 else { return .failure(.wholeProgramCannotNarrow) }
        guard words.starts(with: derived) else { return .failure(.mustStartWithProposed(derived.joined(separator: " "))) }
        guard let parts = segments(command),
              parts.contains(where: { part in
                  guard !isRideAlong(part), prefix(for: part) == derived, let canonical = canonicalWords(part) else { return false }
                  return canonical.starts(with: words)
              }) else { return .failure(.notFromTheCommand) }
        return .success(words)
    }

    /// #1428: a chain or a `cd`: more than one part that isn't a ride-along, or any `cd`. A compound's Always Allow saves
    /// the prefixes of its parts or nothing, never its exact text (Brian: "obvious one-offs ... just collects cruft").
    static func isCompound(_ command: String) -> Bool {
        guard let segments = segments(command) else { return false }
        return segments.contains { $0.words[0] == "cd" && !$0.afterPipe } || segments.filter { !isRideAlong($0) }.count > 1
    }

    /// The prefixes an Always Allow on `command` saves, one per part that is not a ride-along, or
    /// nil when any such part gets none (then the exact command is saved, as before) or there is
    /// no such part.
    static func alwaysAllowPrefixes(_ command: String) -> [[String]]? {
        guard let segments = segments(command) else { return nil }
        var out: [[String]] = []
        for segment in segments where !isRideAlong(segment) {
            guard let prefix = prefix(for: segment) else { return nil }
            if !out.contains(prefix) { out.append(prefix) }
        }
        return out.isEmpty ? nil : out
    }

    /// For each part that is not a ride-along, the index in `prefixes` of the first prefix it
    /// starts with; nil when any such part matches none, the command doesn't parse, a `cd` or
    /// `git -C` leaves `workspace`, a bare-program prefix fails `ReadOnlyCommand`'s flag check, or
    /// every part is a ride-along (`cd x && pwd` is not approved by a rule it never used).
    static func matchedPrefixes(_ command: String, prefixes: [[String]], workspace: String? = nil) -> [Int]? {
        guard !prefixes.isEmpty, let segments = segments(command) else { return nil }
        let workspaceReal = workspace.map { IrisPaths.realPath(IrisEngine.expandTilde($0)) }
        var currentCwd = workspaceReal
        var used: [Int] = []
        for segment in segments {
            if segment.words[0] == "cd", !segment.afterPipe {
                guard segment.words.count == 2, !segment.words[1].hasPrefix("-"),
                      let ws = workspaceReal, let cwd = currentCwd,
                      let nextDir = resolvedInsideWorkspace(segment.words[1], cwd: cwd, workspaceReal: ws) else {
                    return nil
                }
                currentCwd = nextDir
                continue
            }
            if isRideAlong(segment) { continue }
            guard let words = canonicalWords(segment, cwd: currentCwd, workspaceReal: workspaceReal, enforceWorkspace: true),
                  let index = prefixes.firstIndex(where: { !$0.isEmpty && words.starts(with: $0) }) else {
                return nil
            }
            if prefixes[index].count == 1, !prefixes[index][0].contains("/") {
                guard ReadOnlyCommand.isReadOnly(words: words),
                      bareProgramStaysInWorkspace(words, cwd: currentCwd, workspaceReal: workspaceReal) else {
                    return nil
                }
            }
            used.append(index)
        }
        return used.isEmpty ? nil : used
    }
}
