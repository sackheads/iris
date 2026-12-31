import Foundation

/// Whether a host `run_command` can only read (#600). On the host, a Vibecop APPROVE runs a call
/// with no prompt only when this says yes; anything else goes to the person.
///
/// Conservative by construction: an allowlist of programs with per-program argument rules, over a
/// tokenizer that refuses every shell feature it does not model. A wrong "may write" costs a
/// prompt; a wrong "read-only" is a silent host write, so anything unparsed, unknown or ambiguous
/// is "may write". It judges a string and never rewrites what runs, so a program is allowed only
/// if no file it reads can make it run another one. The sandbox VM writes the conversation's
/// workspace with no prompt, so a file there is planted as easily as a command: that's why a read
/// this approves runs restricted (`restrictedPath`): the run is the one judged. git is the one
/// exception (#607, `GitRead`): a repository's config and attributes run programs on reads, so a
/// git read runs only on a repository whose git dir no sandbox can write, as argv with Iris's
/// fixed prefix and overrides neutralising the worktree's half.
///
/// Read chains: a pipe or chain (`|`, `&&`, `||`, `;`) of such commands is one too, judged part by part on
/// `CommandPattern.chain`'s grammar, the one an Always Allow rule matches by, so the two can't disagree about what a
/// chain is. Every part must be a read on its own, pipe tails included; the harmless redirections that grammar drops
/// (`2>&1`, `>/dev/null`, `2>/dev/null`, `1>/dev/null`, `&>/dev/null`) are the only ones. A leading `cd <dir> &&`
/// is never run: the rest is judged in that directory, resolved once, and runs there (`ToolExecutor.restrictedCwd`).
/// So a chain's run differs from the judged bytes in two places, both Iris's own: that `cd` dropped, and each git part
/// rewritten to `GitRead`'s argv (`ToolExecutor.renderedChain`).
enum ReadOnlyCommand {
    static func isReadOnly(_ command: String) -> Bool {
        guard let chain = chain(command) else { return false }
        return chain.parts.allSatisfy { isReadOnly(words: $0.words) }
    }

    /// A command as read chains judge it: a leading `cd` operand, if any, and the parts after it.
    struct Chain: Equatable {
        var cdOperand: String?
        var parts: [CommandPattern.ChainPart]
    }

    /// `command` split into a chain this file can judge, or nil. Every word is printable ASCII, as `words` keeps them
    /// (`CommandPattern.chain` also takes non-ASCII inside quotes). A `cd` may only be the first part, exactly
    /// `cd <dir>`, and only before `&&`: after `;` or `||` a failed `cd` would run the rest where nothing judged it
    /// (planner). Its `<dir>` is a plain path: not an option, not `-`, not zsh's directory stack (`+N`, `-N`), and of
    /// `~` forms only `~` and `~/…` (zsh expands `~name` to a named directory or another user's home).
    static func chain(_ command: String) -> Chain? {
        // One space between words, as `words` takes them: a tab, which the chain grammar also reads as a gap, isn't.
        guard !command.unicodeScalars.contains("\t"), var parts = CommandPattern.chain(command),
              parts.allSatisfy({ $0.words.allSatisfy { $0.unicodeScalars.allSatisfy(isPrintable) } }) else { return nil }
        var operand: String?
        if parts[0].words.first == "cd" {
            guard parts.count > 1, parts[1].separator == .and, parts[0].words.count == 2 else { return nil }
            let dir = parts[0].words[1]
            guard !dir.isEmpty, !dir.hasPrefix("-"), !dir.hasPrefix("+"),
                  !dir.hasPrefix("~") || dir == "~" || dir.hasPrefix("~/") else { return nil }
            operand = dir
            parts.removeFirst()
        }
        guard !parts.contains(where: { $0.words.first == "cd" }) else { return nil }
        return Chain(cdOperand: operand, parts: parts)
    }

    /// Where a chain's `cd` operand leads from `cwd`, symlinks resolved, `~` as `home`.
    static func resolvedDirectory(_ operand: String, cwd: String, home: String) -> String {
        let expanded = operand == "~" ? home : operand.hasPrefix("~/") ? home + operand.dropFirst(1) : operand
        return real(expanded.hasPrefix("/") ? expanded : cwd + "/" + expanded)
    }

    static func isReadOnly(words: [String]) -> Bool {
        guard let program = words.first else { return false }
        let args = Array(words.dropFirst())
        // `echo` (a zsh builtin) prints its arguments and nothing else, whatever they are.
        if program == "echo" { return true }
        if program == "find" { return findIsReadOnly(args) }
        if program == "date" { return dateIsReadOnly(args) }
        if program == "git" { return GitRead.isReadOnly(args) }
        // `uniq`'s second operand is a file it writes.
        if program == "uniq" { return operands(args, uniqFlags).map { $0.count <= 1 } ?? false }
        guard let flags = programs[program] else { return false }
        // `head -40`, `tail -20`: the legacy count, read as `-n 40` (planner, read chains F3).
        let counted = program == "head" || program == "tail" ? args.filter { !isLegacyCount($0) } : args
        return flagsAllowed(counted, flags)
    }

    /// The programs read chains added for a pipe's tail. Judged for a silent read only: an Always Allow prefix is never
    /// made for one (`CommandPattern.wholePrograms`), since `sort -o` and the like write.
    static let pipeTails: Set<String> = ["sort", "cut", "tr", "nl"]

    private static func isLegacyCount(_ arg: String) -> Bool {
        arg.count > 1 && arg.hasPrefix("-") && arg.dropFirst().allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// `uniq`'s options; its operands are counted apart (one input at most, since a second is an output file).
    private static let uniqFlags = Flags(short: Set("cdiuDz"), shortValued: Set("fsw"),
                                         long: ["count", "repeated", "ignore-case", "unique", "zero-terminated"],
                                         longValued: ["skip-fields", "skip-chars", "check-chars"])

    /// The options a program may be given: an allowlist, never a blocklist (#606 review: one
    /// unlisted flag, `rg --hostname-bin`, runs any file). Each one listed reads and nothing else,
    /// on BSD and GNU builds both, and runs no other program: not `rg -z` or `file -z`, which fork
    /// decompressors from `PATH`. Small on purpose; a flag left out costs a prompt.
    struct Flags {
        var short: Set<Character> = []
        /// Short options that take a value, attached (`-n20`) or as the next word.
        var shortValued: Set<Character> = []
        var long: Set<String> = []
        /// Long options that take a value, as `--name=value` or the next word.
        var longValued: Set<String> = []
    }

    private static let grepFlags = Flags(short: Set("ivnrRlLcwxEFhHoqs"), shortValued: Set("efmABC"),
                                         long: ["ignore-case", "invert-match", "line-number", "recursive",
                                                "files-with-matches", "count", "word-regexp", "fixed-strings"],
                                         longValued: ["include", "exclude", "exclude-dir", "max-count"])

    static let programs: [String: Flags] = [
        "ls": Flags(short: Set("1aAdFhilnoprRsStT"), long: ["all", "almost-all", "human-readable", "recursive", "reverse"]),
        "cat": Flags(short: Set("nbsvet")),
        "head": Flags(shortValued: Set("nc")),
        "tail": Flags(short: Set("q"), shortValued: Set("nc")),
        "wc": Flags(short: Set("lwcm")),
        "pwd": Flags(short: Set("LP")),
        "which": Flags(short: Set("as")),
        "stat": Flags(short: Set("Llx"), shortValued: Set("fc")),
        "du": Flags(short: Set("shackm"), shortValued: Set("d")),
        "df": Flags(short: Set("hkil")),
        "grep": grepFlags, "egrep": grepFlags, "fgrep": grepFlags,
        "basename": Flags(), "dirname": Flags(), "whoami": Flags(),
        "uname": Flags(short: Set("amnrsp")),
        "file": Flags(short: Set("biLh")),
        // Read chains' pipe tails (`pipeTails`). Left out, each because it can write or run a program: `sed` (`w`, `e`), `awk`
        // (`system()`, `print > f`), `xargs` (runs one), `tee` (writes files), `env` (runs one). `sort` has no `-o` or
        // `--output` (writes a file), `-T`/`--temporary-directory` (writes into a directory), `--compress-program`
        // (runs one), `--files0-from` or `--random-source`.
        "sort": Flags(short: Set("bdfgiMhnrRsuVzcCm"), shortValued: Set("ktS"),
                      long: ["ignore-leading-blanks", "dictionary-order", "ignore-case", "general-numeric-sort",
                             "ignore-nonprinting", "month-sort", "human-numeric-sort", "numeric-sort", "reverse",
                             "random-sort", "stable", "unique", "version-sort", "zero-terminated", "merge"],
                      longValued: ["key", "field-separator", "buffer-size", "sort"]),
        "cut": Flags(short: Set("sn"), shortValued: Set("bcfd"), long: ["complement", "only-delimited"],
                     longValued: ["bytes", "characters", "fields", "delimiter", "output-delimiter"]),
        "tr": Flags(short: Set("cdsC"), long: ["complement", "delete", "squeeze-repeats", "truncate-set1"]),
        "nl": Flags(short: Set("p"), shortValued: Set("bdfhilnsvw"), long: ["no-renumber"],
                    longValued: ["body-numbering", "section-delimiter", "footer-numbering", "header-numbering",
                                 "line-increment", "join-blank-lines", "number-format", "number-separator",
                                 "starting-line-number", "number-width"]),
        "rg": Flags(short: Set("inlcwvFSsHNuo"), shortValued: Set("egtTABCm"),
                    long: ["files", "hidden", "no-ignore", "fixed-strings", "ignore-case", "smart-case",
                           "line-number", "count", "files-with-matches", "word-regexp"],
                    longValued: ["glob", "type", "type-not", "max-count", "context", "max-depth"]),
    ]

    /// Checks every option against `flags`, wherever it stands (GNU tools take options after
    /// operands). Combined short options are split; a valued one takes the rest of its word or the
    /// next word. After `--`, only operands. A long option must be spelled out exactly, since
    /// getopt_long would read an abbreviation as whichever option it prefixes.
    static func flagsAllowed(_ args: [String], _ flags: Flags) -> Bool {
        operands(args, flags) != nil
    }

    /// `flagsAllowed`'s walk, returning the operands (every word that is no option or option value), or nil when an
    /// option isn't allowed.
    static func operands(_ args: [String], _ flags: Flags) -> [String]? {
        var found: [String] = []
        var i = 0
        while i < args.count {
            let arg = args[i]
            i += 1
            if arg == "--" { return found + args[i...] }
            guard arg.hasPrefix("-"), arg != "-" else { found.append(arg); continue }
            if arg.hasPrefix("--") {
                let body = arg.dropFirst(2)
                let name = String(body.prefix { $0 != "=" })
                if body.contains("=") {
                    guard flags.longValued.contains(name) else { return nil }
                } else if flags.longValued.contains(name) {
                    guard i < args.count else { return nil }
                    i += 1
                } else if !flags.long.contains(name) {
                    return nil
                }
                continue
            }
            var cluster = Substring(arg.dropFirst())
            while let c = cluster.first {
                cluster = cluster.dropFirst()
                if flags.short.contains(c) { continue }
                guard flags.shortValued.contains(c) else { return nil }
                if cluster.isEmpty {
                    guard i < args.count else { return nil }
                    i += 1
                }
                break
            }
        }
        return found
    }

    /// `find`'s own grammar: leading options, then paths, then an expression of tests. Every word
    /// from the first dash on must be a listed test or the value of the one before it, so an action
    /// (`-delete`, `-exec`, `-fprint`, `-ok`) or anything unlisted refuses.
    static func findIsReadOnly(_ args: [String]) -> Bool {
        let options: Set<String> = ["-L", "-H", "-P", "-E", "-x"]
        let tests: Set<String> = ["-print", "-print0", "-empty", "-not", "-and", "-or", "-a", "-o", "-prune"]
        let valued: Set<String> = ["-name", "-iname", "-path", "-ipath", "-type", "-maxdepth", "-mindepth",
                                   "-size", "-mtime", "-mmin", "-newer", "-regex", "-iregex", "-perm", "-user", "-group"]
        var i = 0
        while i < args.count, options.contains(args[i]) { i += 1 }
        while i < args.count, !args[i].hasPrefix("-") { i += 1 }
        while i < args.count {
            let word = args[i]
            i += 1
            if tests.contains(word) { continue }
            guard valued.contains(word), i < args.count else { return false }
            i += 1
        }
        return true
    }

    /// `date`'s own grammar (#682): `-u` and `-R`, each a word of its own, in any order, then at most
    /// one `+FORMAT` as the last word. Any other operand sets the clock (BSD's
    /// `[[[mm]dd]HH]MM[[cc]yy][.ss]`, GNU's `-s`); `-f`, `-j`, `-n`, `-v` and `-r` are left out, the
    /// last because a file path is more than a time check needs.
    static func dateIsReadOnly(_ args: [String]) -> Bool {
        for (i, arg) in args.enumerated() {
            if arg == "-u" || arg == "-R" { continue }
            guard arg.hasPrefix("+"), i == args.count - 1 else { return false }
        }
        return true
    }

    /// Where a host command would run from: its `PATH`, its working directory, the home folder,
    /// every folder a sandbox mount can write (each conversation's workspace, each grant's
    /// read-write mount), and how to test for an executable. `live` is this process's; a test
    /// builds its own.
    struct HostLookup: Sendable {
        var path: String
        var cwd: String
        var home: String
        var writableRoots: [String] = []
        var isExecutable: @Sendable (String) -> Bool

        static func live(writableRoots: [String]) -> HostLookup {
            HostLookup(path: BinaryResolver.commandEnvironment(base: ProcessInfo.processInfo.environment)["PATH"] ?? "",
                       cwd: FileManager.default.currentDirectoryPath, home: NSHomeDirectory(),
                       writableRoots: writableRoots,
                       isExecutable: { FileManager.default.isExecutableFile(atPath: $0) })
        }
    }

    /// zsh runs these itself, never from `PATH`.
    private static let zshBuiltins: Set<String> = ["echo", "pwd", "which"]

    /// The `PATH` a silent host read runs with, or nil when it may not run silently (#612).
    ///
    /// The gate judges a string, so the run must be the one judged: a read this approves runs as
    /// `/bin/zsh -f -c` with exactly this `PATH` and `restrictedEnvironment`. `-f` skips the
    /// user's startup files (`~/.zshenv` could reorder `PATH` or run anything); zsh still reads
    /// `/etc/zshenv`, which is root-owned. The `PATH` keeps only absolute entries outside home,
    /// the working directory and every folder a sandbox mount can write, symlinks resolved. A
    /// Homebrew prefix qualifies only because no sandbox mounts it; a mount covering one drops it.
    /// The program must be found on that `PATH` (a zsh builtin needs none), and the working
    /// directory must not be home or above it.
    static func restrictedPath(program: String, cwd: String?, lookup: HostLookup) -> [String]? {
        let home = real(lookup.home)
        let dir = real(cwd ?? lookup.cwd)
        guard !inside(home, dir) else { return nil }
        let unsafe = [home, dir] + lookup.writableRoots.map(real)
        var path: [String] = []
        for entry in lookup.path.split(separator: ":").map(String.init)
        where entry.hasPrefix("/") && !path.contains(entry) {
            let resolved = real(entry)
            if !unsafe.contains(where: { inside(resolved, $0) }) { path.append(entry) }
        }
        if zshBuiltins.contains(program) { return path }
        return path.contains { lookup.isExecutable($0 + "/" + program) } ? path : nil
    }

    /// The whole environment of a silent host read: the judged `PATH` and the few basics a read
    /// needs, from `base`. Nothing else is inherited, so no `DYLD_*`, `ZDOTDIR`, `ENV`, `GIT_*`,
    /// `RIPGREP_CONFIG_PATH` or `GREP_OPTIONS` can change what runs. A role profile's named secrets (#1847) are never
    /// added to a silent read; a fleet-judged run, which starts from this too, gets them on top inside the role sandbox.
    static func restrictedEnvironment(path: [String], base: [String: String]) -> [String: String] {
        var env = base.filter { key, _ in ["HOME", "USER", "LOGNAME", "TERM", "LANG"].contains(key) || key.hasPrefix("LC_") }
        env["PATH"] = path.joined(separator: ":")
        return env
    }

    /// What a Vibecop APPROVE may do (#600, #612).
    enum VibecopGate: Equatable {
        /// Ask the person.
        case ask
        /// Run as usual: any command in the VM, or a file read.
        case run
        /// Run restricted, with this `PATH` (see `restrictedPath`), in `cwd` when a chain's leading `cd` resolved
        /// there (read chains), else where the call runs.
        case runRestricted(path: [String], cwd: String?)
    }

    /// In the VM, any command: the in-VM rules are unchanged. On the host, a read-only command,
    /// restricted, or a file read. A file write is a write wherever it lands.
    ///
    /// `homeWritable` (#611, the owner's "1: a"): the conversation let the sandbox write a home
    /// folder or above it, so the VM is no safe box, and in it too only a read-only command runs
    /// on an APPROVE. The VM has its own `PATH`, so the host lookup does not apply there.
    ///
    /// `isOwner` (#974 Task 8, C5): a non-owner binding's host `read_file` is confined
    /// (`FilesystemPolicy`), so Vibecop's APPROVE standing in for the person on "any file read"
    /// (#600) no longer holds for one — a read gated by the FS-roots grant, or refused outright by
    /// the denial set, must go through the attended path like anything else that isn't unconditionally safe.
    /// #1450: on the host, a read whose path has a credential's shape asks the person instead (`SecretReadShape`).
    /// #925 (option B): `outsideInput`, the conversation or its root read text from outside the machine
    /// (`Conversation.taintHasOutsideInput`), so in the VM too only a read-only command runs on an APPROVE. Text that came
    /// in through the workspace or a command doesn't set it.
    static func vibecopGate(toolName: String, details: String, inSandbox: Bool, homeWritable: Bool = false, outsideInput: Bool = false,
                            isOwner: Bool, cwd: String? = nil, workspace: String? = nil,
                            lookup: @autoclosure () -> HostLookup) -> VibecopGate {
        switch toolName {
        case "run_command":
            if inSandbox { return !(homeWritable || outsideInput) || isReadOnly(details) ? .run : .ask }
            let host = lookup()
            guard let chain = chain(details), chain.parts.allSatisfy({ isReadOnly(words: $0.words) }) else { return .ask }
            // Read chains: a leading `cd` is resolved once, here, and every part is judged in that directory, which is
            // where it runs; it must still be a directory.
            var dir = real(cwd ?? host.cwd)
            if let operand = chain.cdOperand {
                dir = resolvedDirectory(operand, cwd: dir, home: host.home)
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else { return .ask }
                // The directory is read too: a part with no operand (`ls`, `ls -la`) lists it (dev-3's review), so
                // `cd ~/.ssh && ls` asks as `ls ~/.ssh` does.
                if SecretReadShape.asks(path: dir, cwd: dir, workspace: workspace ?? cwd, home: host.home) { return .ask }
            }
            // A git part with a redirection between its words can't be rewritten to `GitRead`'s argv
            // (`ToolExecutor.renderedChain`), so it would run nothing: it asks instead (dev-3's review).
            if chain.parts.contains(where: { $0.words.first == "git" && $0.redirectBetweenWords }) { return .ask }
            guard let path = restrictedPath(program: chain.parts[0].words[0], cwd: dir, lookup: host) else { return .ask }
            for part in chain.parts {
                // Every program on the one `PATH` the run gets.
                guard restrictedPath(program: part.words[0], cwd: dir, lookup: host) != nil else { return .ask }
                // #607: git only on a repository whose git dir no sandbox can write.
                if part.words[0] == "git", !GitRead.repositoryOutOfReach(cwd: dir, writableRoots: host.writableRoots) {
                    return .ask
                }
                if SecretReadShape.asks(words: part.words, cwd: dir, workspace: workspace ?? cwd, home: host.home) { return .ask }
            }
            return .runRestricted(path: path, cwd: chain.cdOperand == nil ? nil : dir)
        case "read_file":
            guard isOwner else { return .ask }
            return inSandbox || !SecretReadShape.asks(path: details, cwd: cwd, workspace: workspace ?? cwd, home: lookup().home) ? .run : .ask
        default: return .ask
        }
    }

    static func real(_ path: String) -> String {
        URL(fileURLWithPath: IrisEngine.expandTilde(path)).resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// Whether `path` is `dir` or below it.
    private static func inside(_ path: String, _ dir: String) -> Bool {
        dir == "/" || path == dir || path.hasPrefix(dir.hasSuffix("/") ? dir : dir + "/")
    }

    /// Splits a command into words the way the shell would, or nil for anything outside the subset
    /// modelled here: plain words of `[A-Za-z0-9_./,:@+~-]` (and `=` past a word's first character),
    /// single quotes, and double quotes holding no `$`, backtick, backslash or `!`. ASCII only,
    /// space-separated, one line. That leaves out every redirection, pipe, chain, substitution,
    /// subshell, glob, brace, escape, comment and variable, without listing them.
    static func words(_ command: String) -> [String]? {
        let chars = Array(command.unicodeScalars)
        var words: [String] = []
        var current = ""
        var inWord = false
        var i = 0
        while i < chars.count {
            let c = chars[i]
            switch c {
            case " ":
                if inWord { words.append(current); current = ""; inWord = false }
            case "'", "\"":
                guard let close = chars[(i + 1)...].firstIndex(of: c) else { return nil }
                let body = chars[(i + 1)..<close]
                let allowed = c == "'" ? body.allSatisfy(isPrintable)
                                       : body.allSatisfy { isPrintable($0) && !"$`\\!".unicodeScalars.contains($0) }
                guard allowed else { return nil }
                current.unicodeScalars.append(contentsOf: body)
                inWord = true
                i = close
            case "=":
                // zsh expands a word that starts `=cmd` to that command's path, and quotes that
                // remove to nothing do not stop it (`''=ls`): only after a real character.
                guard !current.isEmpty else { return nil }
                current.unicodeScalars.append(c)
            default:
                guard isPlain(c) else { return nil }
                current.unicodeScalars.append(c)
                inWord = true
            }
            i += 1
        }
        if inWord { words.append(current) }
        return words
    }

    private static func isPrintable(_ c: Unicode.Scalar) -> Bool { (0x20...0x7E).contains(c.value) }

    private static func isPlain(_ c: Unicode.Scalar) -> Bool {
        switch c {
        case "a"..."z", "A"..."Z", "0"..."9", "_", ".", "/", ",", ":", "@", "+", "-", "~": return true
        default: return false
        }
    }
}
