import Foundation

/// #1435 slice 3 (Brian's F5): on the host, `run_command`'s git holds no credential, and the commands that would reach a
/// forge or a credential ask the person: no allowlist rule, no Vibecop, no YOLO. Everything remote goes through `vcs`
/// (`VCSMirror`), which holds the credential and enforces the policy.
///
/// #1896 (Brian: "only actual code push/modification/deletion should ask"): on the owner's own ladder, the `gh` verbs on
/// `ghAllowed` are no longer the person's alone. They take the ordinary ladder (YOLO, a saved rule, or an ask with
/// Always Allow) and run as the person's own `gh` login. Everything else `gh` does, and `gh` run through a wrapper or by
/// path, still asks the person. The list is an allowlist: a verb not on it asks, so it never grows by what it misses.
/// The fleet judge's hard line (`JudgeHardLines`) keeps every `gh`.
///
/// This is the host tier's line until host agents are contained (#1435's spike, S5): a person-approved command still
/// runs as the person, so what this buys is that nothing approves these on its own, and that an approved `git push`
/// has no token to push with. It stops the direct forms only. A script, hook or interpreter on a turn the person
/// approved, or any YOLO host turn, can still reach the login-keychain credential (`bash x.sh`, `security -i`, a
/// `core.hooksPath` hook), and no text gate can be complete. The full fix is S5's containment (planner, #1453).
enum HostVCSCommands {
    /// git subcommands that talk to a remote, or run another machine's program.
    static let transportSubcommands: Set<String> = [
        "push", "fetch", "pull", "clone", "ls-remote", "remote", "submodule", "send-email", "request-pull",
        "archive", "fetch-pack", "send-pack", "upload-pack", "receive-pack", "http-fetch", "http-push", "svn", "p4",
    ]

    /// git's global options that change which config, programs or repository it uses.
    static let refusedGlobalOptions: Set<String> = ["-c", "--config-env", "--exec-path", "--git-dir", "--work-tree", "--namespace"]

    /// Words that run the next word as a program.
    static let wrappers: Set<String> = ["env", "command", "exec", "xargs", "nice", "nohup", "time", "sudo", "doas", "caffeinate",
                                        "timeout", "gtimeout", "stdbuf", "arch", "builtin", "noglob", "chroot"]


    /// Whether `command` needs the person on the host: `gh` in any form (with `ownerAllowlist`, any but a verb on
    /// `ghAllowed`, run bare); git spelled as a path or run through another program; git with a transport subcommand; git
    /// with `-c`, `--config-env`, `--exec-path` or a repository option. A command the tokenizer can't model is judged by
    /// its text, on the side of asking. `ownerAllowlist` is the owner's ladder only; every other caller keeps every `gh`.
    static func needsPerson(_ command: String, ownerAllowlist: Bool = false) -> Bool {
        guard let segments = CommandPattern.segments(command) else { return textNeedsPerson(command) }
        // Any word naming a git variable (`GIT_CONFIG_COUNT=0 git …`, `export GIT_CONFIG_COUNT=0; git …`,
        // `unset GIT_CONFIG_COUNT`) can undo the credential strip, in whichever part of the command it sits.
        if segments.contains(where: { $0.words.contains(where: touchesGitEnvironment) }) { return true }
        return segments.contains { needsPerson(words: $0.words, ownerAllowlist: ownerAllowlist) }
    }

    // MARK: gh (#1896)

    /// Commands every subcommand of which is on the list.
    static let ghAnySubcommand: Set<String> = ["issue", "label", "search"]
    /// Commands that take no subcommand.
    static let ghBare: Set<String> = ["status", "browse"]
    /// Commands with only these subcommands on the list (`pr close` only without deleting its branch: `ghAllowed`). Not
    /// `pr create`, which pushes the branch or forks unless the flags and the branch's state say otherwise, `pr review` (an approval as the person is the merge gate) or
    /// `pr merge`, not a release or repository change, and nothing that holds a credential or runs code (`auth`,
    /// `secret`, `variable`, `ssh-key`, `gpg-key`, `config`, `extension`, `alias`, `codespace`): those aren't here.
    static let ghSubcommands: [String: Set<String>] = [
        "pr": ["list", "view", "diff", "checks", "status", "comment", "edit", "ready", "close", "reopen", "checkout"],
        "release": ["list", "view", "download"],
        "run": ["list", "view", "watch", "rerun", "cancel", "download"],
        "workflow": ["list", "view", "run"],
        "repo": ["view", "list", "clone"],
    ]

    /// The subcommands of `ghAnySubcommand` that still ask: `issue develop` makes a branch on GitHub, and the rest can't
    /// be undone. Pending Brian on whether "deletion" in his line covers an issue's or a label's (planner, #1918).
    static let ghAnySubcommandExcept: [String: Set<String>] = ["issue": ["develop", "delete", "transfer"], "label": ["delete"]]

    /// Whether a bare `gh` with these arguments (`words` starting after the program) is on the list. The command and its
    /// subcommand come first, each a bare word: a flag before either asks, since a flag's value could stand where
    /// they're expected. Outside text doesn't change it (Brian: "gh posts never ask (even after untrusted content)").
    static func ghAllowed(_ words: ArraySlice<String>) -> Bool {
        let args = Array(words)
        guard let command = args.first, !command.hasPrefix("-") else { return false }
        if ghBare.contains(command) { return true }
        if command == "api" { return ghAPIOnlyReads(args.dropFirst()) }
        guard let sub = args.dropFirst().first, !sub.hasPrefix("-") else { return false }
        let rest = args.dropFirst(2)
        if ghAnySubcommand.contains(command) { return ghAnySubcommandExcept[command]?.contains(sub) != true }
        guard ghSubcommands[command]?.contains(sub) == true else { return false }
        // `pr close -d` deletes the remote branch, a deletion of code (dev-3's review).
        if command == "pr", sub == "close" {
            return !rest.contains { $0.hasPrefix("--delete-branch") || ($0.hasPrefix("-") && !$0.hasPrefix("--") && $0.contains("d")) }
        }
        return true
    }

    /// The listed verbs that only read, or act only on this Mac; every other listed one posts to the forge. Read only for
    /// an unattended turn in a conversation that has read outside text, where a post is refused (`ghPosts`).
    static let ghReads: [String: Set<String>] = [
        "issue": ["list", "view", "status"], "label": ["list"], "search": ["code", "commits", "issues", "prs", "repos"],
        "pr": ["list", "view", "diff", "checks", "status", "checkout"], "release": ["list", "view", "download"],
        "run": ["list", "view", "watch", "download"], "workflow": ["list", "view"], "repo": ["view", "list", "clone"],
    ]

    /// Whether `command` holds a bare, listed `gh` that posts: an issue, a label, a pull request's comment or state, a
    /// workflow run, a run's rerun or cancel. A `gh` that isn't listed asks anyway, so it isn't counted here.
    static func ghPosts(_ command: String) -> Bool {
        guard let segments = CommandPattern.segments(command) else { return false }
        return segments.contains { segment in
            guard let program = segment.words.first, FilesystemFold.fold(program) == "gh" else { return false }
            let args = segment.words.dropFirst()
            guard ghAllowed(args), let command = args.first, command != "api", !ghBare.contains(command) else { return false }
            return ghReads[command]?.contains(args.dropFirst().first ?? "") != true
        }
    }

    /// Whether `gh api` with these arguments can only be a GET: no method but GET, and no field or body, either of which
    /// turns it into a POST. A short-flag cluster naming `X`, `f` or `F` asks unless it's exactly `-XGET`.
    static func ghAPIOnlyReads(_ words: ArraySlice<String>) -> Bool {
        var rest = Array(words)[...]
        while let word = rest.popFirst() {
            if word == "--" { break }
            if word == "-X" || word == "--method" {
                guard let method = rest.popFirst(), method.uppercased() == "GET" else { return false }
                continue
            }
            if word.hasPrefix("--method=") { if word.dropFirst("--method=".count).uppercased() != "GET" { return false }; continue }
            if ["--field", "--raw-field", "--input"].contains(where: { word == $0 || word.hasPrefix($0 + "=") }) { return false }
            if word.hasPrefix("-"), !word.hasPrefix("--"), word.contains(where: { "XfF".contains($0) }) {
                guard word.uppercased() == "-XGET" else { return false }
            }
        }
        return true
    }

    static func touchesGitEnvironment(_ word: String) -> Bool {
        let name = word.drop { $0 == "$" || $0 == "{" }
        return name.hasPrefix("GIT_") || name.hasPrefix("SSH_ASKPASS")
    }

    /// The keychain CLI's subcommands that print or export a secret (planner, #1435): git's helper reads the person's
    /// Keychain with no prompt, and `security` can too.
    static let securitySecretSubcommands: Set<String> = [
        "find-internet-password", "find-generic-password", "find-key", "find-certificate", "dump-keychain", "export",
        "unlock-keychain", "set-keychain-settings", "add-internet-password", "add-generic-password",
    ]

    static func needsPerson(words: [String], ownerAllowlist: Bool = false) -> Bool {
        var i = 0
        // Leading `VAR=value` assignments and wrappers: git or gh behind them is git or gh run another way. An assignment
        // can undo the credential strip (`GIT_CONFIG_COUNT=0 git …`, dev-3's #1453 review), so it counts as a wrapper.
        var wrapped = false
        while i < words.count {
            let word = words[i]
            if word.contains("="), !word.hasPrefix("-"), word.first.map({ $0.isLetter || $0 == "_" }) == true { wrapped = true; i += 1; continue }
            if wrappers.contains(basename(word)) { wrapped = true; i += 1; while i < words.count, words[i].hasPrefix("-") { i += 1 }; continue }
            break
        }
        guard i < words.count else { return false }
        let program = words[i]
        let name = basename(program)
        // `git-credential-osxkeychain` and the other `git-*` programs, run directly, read or move credentials too.
        if name == "gh" {
            // Bare only: a wrapper, an assignment or a path is `gh` run another way, and still the person's.
            guard ownerAllowlist, !wrapped, !program.contains("/") else { return true }
            return !ghAllowed(words[(i + 1)...])
        }
        if name.hasPrefix("git-") { return true }
        if name == "security" {
            return words[(i + 1)...].first { !$0.hasPrefix("-") }.map { securitySecretSubcommands.contains(FilesystemFold.fold($0)) } ?? false
        }
        guard name == "git" else { return false }
        if wrapped || program.contains("/") { return true }
        var j = i + 1
        while j < words.count, words[j].hasPrefix("-") {
            let option = String(words[j].prefix { $0 != "=" })
            if refusedGlobalOptions.contains(option) { return true }
            j += (option == "-C" && !words[j].contains("=")) ? 2 : 1
        }
        guard j < words.count else { return false }
        let subcommand = words[j]
        // `credential fill` asks the helpers for a credential; `credential-*` is a helper itself.
        if subcommand == "credential" || subcommand.hasPrefix("credential-") { return true }
        // `git config` that sets an alias, a credential setting or an include: each can bring the credential back later.
        if subcommand == "config", words[(j + 1)...].contains(where: { word in
            let key = FilesystemFold.fold(word)
            return key.hasPrefix("alias.") || key.hasPrefix("credential") || key.hasPrefix("include") || key.hasPrefix("core.sshcommand")
                || key.hasPrefix("core.askpass") || key.hasPrefix("http.") || key.hasPrefix("url.")
        }) { return true }
        return transportSubcommands.contains(subcommand)
    }

    /// A program's name as the filesystem finds it: folded, so every spelling of one name reads the same (`FilesystemFold`).
    private static func basename(_ word: String) -> String {
        FilesystemFold.fold(word.split(separator: "/", omittingEmptySubsequences: true).last ?? Substring(word))
    }

    private static func textNeedsPerson(_ command: String) -> Bool {
        let patterns = [#"(^|[^A-Za-z0-9_.-])gh([^A-Za-z0-9_.-]|$)"#,
                        #"/git([^A-Za-z0-9_.-]|$)"#,
                        #"(^|[^A-Za-z0-9_.-])git\s+(-c|--config-env|--exec-path|--git-dir|--work-tree)"#,
                        #"(^|[^A-Za-z0-9_.-])git(-|\s+)credential"#,
                        #"(^|[^A-Za-z0-9_.-])security\s+(\S+\s+)*?(find-internet-password|find-generic-password|find-key|dump-keychain|export)"#,
                        #"(^|[^A-Za-z0-9_.-])git\s+(\S+\s+)*?(push|fetch|pull|clone|ls-remote|remote|submodule|send-email|archive)([^A-Za-z0-9_.-]|$)"#]
        // The names as the filesystem finds them (`FilesystemFold`); a git variable's name is matched as written, since the
        // environment's names are case-sensitive.
        let folded = FilesystemFold.fold(command)
        if command.range(of: #"GIT_[A-Z_]+"#, options: .regularExpression) != nil { return true }
        return patterns.contains { folded.range(of: $0, options: .regularExpression) != nil }
    }

    /// The environment a host command's git runs with: no credential helper from any config (an empty value at command
    /// scope, read last, clears the list), no prompt, no askpass, and no ssh, so neither Iris's token nor the person's
    /// own (a keychain helper, an ssh key) is reachable from it.
    static func withoutCredentials(_ base: [String: String]) -> [String: String] {
        var env = base
        let pairs = [("credential.helper", ""), ("core.askPass", ""), ("core.sshCommand", "/usr/bin/false")]
        let existing = Int(base["GIT_CONFIG_COUNT"] ?? "") ?? 0
        env["GIT_CONFIG_COUNT"] = String(existing + pairs.count)
        for (offset, pair) in pairs.enumerated() {
            env["GIT_CONFIG_KEY_\(existing + offset)"] = pair.0
            env["GIT_CONFIG_VALUE_\(existing + offset)"] = pair.1
        }
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GIT_ASKPASS"] = "/usr/bin/false"
        env["SSH_ASKPASS"] = "/usr/bin/false"
        env["GIT_SSH_COMMAND"] = "/usr/bin/false"
        env["GIT_SSH"] = "/usr/bin/false"
        return env
    }
}
