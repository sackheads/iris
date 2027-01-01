import Foundation

/// The guard rail a judge-approved host command runs inside (#1534 S4): `sandbox-exec` with no network but loopback (an outbound
/// connection only to a loopback address: every socket has a local address, so allowing by it allowed every remote; dev-1;
/// an agent profile's network or GitHub switch adds outbound network on its owner turns, #1837, `profile(network:)`),
/// writes only to the workspace and the user-wide temporary directory (`/var/folders/…/T/`, which Foundation uses whatever
/// `TMPDIR` says, so a Swift build or test needs it; planner's ruling (a)), never the shared `/private/tmp`, where other
/// agents keep scripts they run unsandboxed (dev-1, planner). The residual: other apps' state in the user-wide one, which
/// a run can write; Iris's own derived data moves out of it (#1555). There's a fixed deny-list of credential stores. Nothing under
/// `~/Library/Caches` is writable: SwiftPM's shared cache there feeds the person's own unsandboxed builds (dev-1). It is not a boundary. Reads are default-allow, and `appleevent-send` isn't enforced for a
/// `sandbox-exec` child (measured: `osascript` still reaches Finder), so Automation consent is the backstop there.
enum JudgedSandbox {
    /// Set in a judged run, so a test that needs what the profile denies skips itself (`JudgedSandboxSkip`).
    static let environmentKey = "IRIS_SANDBOXED"

    /// Credential stores a judged run may neither read nor write, under the home. FINAL (planner, rule 37): a new
    /// candidate is an issue for Brian, never a change here; `.config/gcloud` and `.pypirc` are his approved addition
    /// (#1546). Iris's own home is denied as well, through `IRISHOME`.
    static let deniedHomeDirectories = [".ssh", "Library/Keychains", ".iris", ".iris-dev", ".config/gh", ".aws", ".gnupg",
                                        ".config/gcloud"]
    static let deniedHomeFiles = [".netrc", ".git-credentials", ".npmrc", ".docker/config.json", ".kube/config", ".pypirc"]

    /// What a run may not write anywhere in the workspace: the files agents read as instructions,
    /// and `.iris/`. S1's hard lines refuse these by the command's text, which a `make` or a script gets past; here the
    /// kernel refuses them (dev-2's review). Case-insensitive, as APFS is.
    static let protectedWrites = [
        #"/([Aa][Gg][Ee][Nn][Tt][Ss]|[Cc][Ll][Aa][Uu][Dd][Ee]|[Gg][Ee][Mm][Ii][Nn][Ii])\.[Mm][Dd]$"#,
        #"/\.[Cc][Ll][Aa][Uu][Dd][Ee](/|$)"#,
        #"/\.[Ii][Rr][Ii][Ss](/|$)"#,
    ]

    /// Every path with a `.git` component in the workspace is unwritable: hooks, config, `commondir`, a gitfile, the
    /// `.git` node itself (so it can't be renamed away and back), in any repository at any depth under it. Both rules are
    /// scoped to the workspace, whose repository and instruction files Iris and the agents read later; a test's fixture
    /// repository under `TMPDIR` is left writable, or a role's `swift test` would fail in hundreds of places (measured). One rule, not a list of names
    /// (planner's ruling (c), after dev-2 repointed git around the named paths). The only exception is what git's own
    /// work writes in the workspace's own top `.git`: `git add` and `git commit`, a fetch (`FETCH_HEAD`, and `shallow` for a
    /// shallow one; the minder's #1837 review), and a rebase, merge or cherry-pick's
    /// state files and their locks (measured, the planner's rebase brief). `hooks/` and `config` stay unwritable, so
    /// `git init` and `git config` fail. A rebase or sequencer todo (`rebase-merge/git-rebase-todo`, `sequencer/todo`) can
    /// hold an `exec` line a run planted: it runs boxed when the role continues, but unboxed if the person continues that
    /// rebase themselves, so they `--abort` a role's, never `--continue` it (dev-1; `docs/loops.md`). `rr-cache/` holds
    /// recorded resolutions git applies as content, never runs.
    static let gitComponent = #"/\.[Gg][Ii][Tt](/|$)"#
    static let commitWritableDirectories = ["objects", "refs", "logs", "rebase-merge", "rebase-apply", "sequencer", "rr-cache"]
    /// Each is writable with its `.lock` (git writes the lock, then renames it into place). `MERGE_LABELS` (git 2.98) holds
    /// a conflict's three marker labels, one per line, for `git checkout -m` to restore; git runs nothing from it.
    static let commitWritableFiles = ["index", "HEAD", "ORIG_HEAD", "COMMIT_EDITMSG", "packed-refs", "AUTO_MERGE",
                                      "REBASE_HEAD", "MERGE_HEAD", "MERGE_MSG", "MERGE_MODE", "MERGE_AUTOSTASH", "MERGE_LABELS",
                                      "CHERRY_PICK_HEAD", "REVERT_HEAD", "FETCH_HEAD", "shallow"]

    /// The profile. Parameters, all real paths: `WS` the workspace, `TMP` the user-wide temporary directory, `HOME`, `IRISHOME`, and
    /// `READ0`… for each of `readableCount` files re-opened for reading. The deny-list comes after every write allow: a
    /// later rule wins, so a store under a writable root (a home inside `TMP`) stays shut. Only the named files come
    /// after it, for reading alone: #966's identity fragment and per-call routing file, which hold a name, an email and
    /// URL rewrites, never a secret (planner's ruling (a), #1534 S4).
    /// #1837: the one Unix socket a run with outbound network may reach, so it can resolve names (macOS looks them up
    /// through it). Every other Unix socket stays denied: an ssh or gpg agent's, Docker's.
    static let nameLookupSocket = "/private/var/run/mDNSResponder"

    /// `network` (#1837, an agent profile's network or GitHub switch, owner turns only) adds outbound connections to
    /// any address, and the name-lookup socket, after the loopback rules. Inbound stays loopback-only. SBPL can't name an
    /// address range (a remote host is `*` or `localhost`, measured), so the local network is reachable with it too.
    /// `checkouts` (#1837, dev-2's review): the switch's own checkout folder, the one writable spot in the user-wide
    /// `iris-checkouts`. Every run is denied that whole tree otherwise, so no role box can change another session's
    /// clones (or, with the switch closed, its own) for a later turn with the network and the token to build.
    static let checkoutsFolder = "iris-checkouts"

    static func profile(readableCount: Int = 0, network: Bool = false, checkouts: Bool = false) -> String {
        let home = { (path: String) in "(string-append (param \"HOME\") \"/\(path)\")" }
        let workspaceGit = { (path: String) in "(string-append (param \"WS\") \"/.git/\(path)\")" }
        let denied = deniedHomeDirectories.map { "  (subpath \(home($0)))" }
            + deniedHomeFiles.map { "  (literal \(home($0)))" }
            + ["  (subpath (param \"IRISHOME\"))"]
        return """
        (version 1)
        (allow default)
        (deny network*)
        (allow network-bind network-inbound (local ip "localhost:*"))
        (allow network-outbound (remote ip "localhost:*"))
        \(network ? "(allow network-outbound (remote ip \"*:*\"))\n(allow network-outbound (remote unix-socket (path-literal \"\(nameLookupSocket)\")))\n" : "")(deny appleevent-send)
        (deny file-write*)
        (allow file-write*
          (subpath (param "WS"))
          (subpath (param "TMP"))
          (regex #"^/dev/"))
        (deny file-write* (require-all (subpath (param "WS")) (require-any
          (regex #"\(gitComponent)")
        \(protectedWrites.map { "  (regex #\"\($0)\")" }.joined(separator: "\n")))))
        (deny file-write* (subpath (string-append (param "TMP") "/\(checkoutsFolder)")))
        \(checkouts ? "(allow file-write* (subpath (param \"CHECKOUTS\")))\n" : "")(allow file-write*
        \((commitWritableDirectories.map { "  (subpath \(workspaceGit($0)))" }
            + commitWritableFiles.flatMap { ["  (literal \(workspaceGit($0)))", "  (literal \(workspaceGit($0 + ".lock")))"] })
            .joined(separator: "\n")))
        (deny file-read* file-write*
        \(denied.joined(separator: "\n")))
        \((0..<readableCount).map { "(allow file-read* (literal (param \"READ\($0)\")))\n" }.joined())
        """
    }

    /// SwiftPM sandboxes manifests and plugins with `sandbox-exec` itself, and a sandbox can't apply another, so a
    /// plain `swift build` in a judged run fails at once. SwiftPM has no environment switch for it (only swiftc's
    /// `SWIFTC_DISABLE_SANDBOX`), and build scripts call `swift` themselves, so a `swift` first on `PATH` adds the flag.
    static let swiftShim = """
    #!/bin/zsh -f
    # Iris's judged-run shim (#1534 S4): SwiftPM's own sandbox can't nest inside the judged run's,
    # so the subcommands that build or run plugins get --disable-sandbox; and the run usually has no network
    # (#1837's switch aside), so they use only Package.resolved's pins, from the mirrors vcs resolve fills (#1550). Each flag
    # is added once, and not when the caller gave it (or an alias of it).
    path=(${path:#${(b)0:A:h}})
    case "$1" in
      build|test|run|package)
        extra=()
        (( ${@[(Ie)--disable-sandbox]} )) || extra+=(--disable-sandbox)
        (( ${@[(Ie)--force-resolved-versions]} || ${@[(Ie)--disable-automatic-resolution]} \\
           || ${@[(Ie)--only-use-versions-from-resolved-file]} )) || extra+=(--force-resolved-versions)
        exec swift "$1" $extra "${@:2}" ;;
    esac
    exec swift "$@"

    """

    struct Spawn: Equatable {
        let executable: String
        let arguments: [String]
        let environment: [String: String]
    }

    enum SpawnError: Error, Equatable {
        case unresolvable(String)
        /// No `TMPDIR`, or one outside the user-wide temporary directory (a parent of it: the home, `/`).
        case sharedTemporaryDirectory
    }

    /// `command` as `zsh -f -c` inside the profile. `environment` is the judged run's own (its `PATH` already
    /// filtered); the shim directory goes first on its `PATH`, and `environmentKey` is set.
    /// `readable`: files the deny-list would shut that this run may read, each exactly (#966's identity files).
    /// The caller passes a per-run `TMPDIR` in `environment` (`makeRunTemporaryDirectory`, removed when the run exits) for
    /// the tools that honour it; Foundation doesn't (it reads `confstr(_CS_DARWIN_USER_TEMP_DIR)`), so the writable root is
    /// `userTemporaryDirectory`, the user-wide one, injectable for tests. A `TMPDIR` missing or outside it throws
    /// `sharedTemporaryDirectory`.
    static func spawn(_ command: String, workspace: String, environment: [String: String], shims: URL,
                      home: String = NSHomeDirectory(), irisHome: URL = IrisPaths.standard.root,
                      readable: [String] = [], userTemporaryDirectory: String = NSTemporaryDirectory(),
                      network: Bool = false, checkouts: String? = nil) throws -> Spawn {
        try wrap(executable: "/bin/zsh", arguments: ["-f", "-c", command], workspace: workspace, environment: environment,
                 shims: shims, home: home, irisHome: irisHome, readable: readable,
                 userTemporaryDirectory: userTemporaryDirectory, network: network, checkouts: checkouts)
    }

    /// `executable` with `arguments` inside the profile, as `spawn` runs a command: what `ToolExecutor.hostSpawn` chose
    /// for a role conversation's host command (a shell, or git's own argv for a read), boxed whatever approved it.
    static func wrap(executable: String, arguments: [String], workspace: String, environment: [String: String], shims: URL,
                     home: String = NSHomeDirectory(), irisHome: URL = IrisPaths.standard.root,
                     readable: [String] = [], userTemporaryDirectory: String = NSTemporaryDirectory(),
                     network: Bool = false, checkouts: String? = nil) throws -> Spawn {
        // The user-wide one or inside it, never a parent of it (the home, `/`; dev-1).
        let userTemporary = try realPath(userTemporaryDirectory)
        guard let tmp = environment["TMPDIR"] else { throw SpawnError.sharedTemporaryDirectory }
        let run = try realPath(tmp)
        guard run == userTemporary || run.hasPrefix(userTemporary + "/") else { throw SpawnError.sharedTemporaryDirectory }
        // What the run may write or read must exist; what it may only be denied may not exist yet (no `~/.iris-dev` on a
        // fresh Mac or CI's runner, dev-2), and a deny on its spelling still holds once it's made.
        let strict = [("WS", workspace), ("TMP", userTemporary)] + (checkouts.map { [("CHECKOUTS", $0)] } ?? [])
            + readable.enumerated().map { ("READ\($0.offset)", $0.element) }
        let parameters = try strict.flatMap { ["-D", "\($0.0)=\(try realPath($0.1))"] }
            + [("HOME", home), ("IRISHOME", irisHome.path)].flatMap { ["-D", "\($0.0)=\(deniedPath($0.1))"] }
        var environment = environment
        environment["PATH"] = [shims.path, environment["PATH"]].compactMap { $0 }.joined(separator: ":")
        environment[environmentKey] = "1"
        return Spawn(executable: "/usr/bin/sandbox-exec",
                     arguments: ["-p", profile(readableCount: readable.count, network: network, checkouts: checkouts != nil)] + parameters + [executable] + arguments,
                     environment: environment)
    }

    /// A fresh per-run `TMPDIR` (`mkdtemp`) under the user-wide one, for `spawn`'s guard. The caller removes it when the
    /// run exits, whatever ended it.
    static func makeRunTemporaryDirectory() throws -> URL {
        var template = Array((NSTemporaryDirectory() as NSString).appendingPathComponent("iris-run-XXXXXXXX").utf8CString)
        guard let made = template.withUnsafeMutableBufferPointer({ mkdtemp($0.baseAddress) }) else {
            throw SpawnError.unresolvable(NSTemporaryDirectory())
        }
        return URL(fileURLWithPath: String(cString: made), isDirectory: true)
    }

    /// Writes the shim into `directory`, read-only, unless it is already there as written. The directory must sit
    /// outside every path the profile lets a run write, and outside the deny-list, or the run couldn't execute it.
    @discardableResult
    static func installShims(in directory: URL) throws -> URL {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let swift = directory.appendingPathComponent("swift")
        if (try? String(contentsOf: swift, encoding: .utf8)) != swiftShim {
            if fileManager.fileExists(atPath: swift.path) {
                try fileManager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: swift.path)
                try fileManager.removeItem(at: swift)
            }
            try swiftShim.write(to: swift, atomically: true, encoding: .utf8)
        }
        try fileManager.setAttributes([.posixPermissions: 0o555], ofItemAtPath: swift.path)
        return directory
    }

    /// Where the app keeps the shim: Application Support, under this build's defaults domain. A run can't write
    /// there and the deny-list doesn't cover it.
    static var defaultShimDirectory: URL {
        // A test process keeps it in its own temporary home, never the person's Application Support (invariant 7).
        if NSClassFromString("XCTestCase") != nil { return IrisPaths.default.root.appendingPathComponent("judged-bin", isDirectory: true) }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support")
            .appendingPathComponent(IrisDefaults.appDomain)
            .appendingPathComponent("judged-bin", isDirectory: true)
    }

    /// `realPath` of the nearest part of `path` that exists, with the rest appended as spelled: for a path the profile only
    /// denies, which may not exist yet. A run can't create it as a link meanwhile, since it can't write there.
    static func deniedPath(_ path: String) -> String {
        var existing = URL(fileURLWithPath: path).standardizedFileURL
        var missing: [String] = []
        while (try? realPath(existing.path)) == nil, existing.path != "/" {
            missing.insert(existing.lastPathComponent, at: 0)
            existing.deleteLastPathComponent()
        }
        var resolved = URL(fileURLWithPath: (try? realPath(existing.path)) ?? existing.path)
        for part in missing { resolved.appendPathComponent(part) }
        return resolved.path
    }

    /// `realpath(3)`: the sandbox matches resolved paths, and Foundation's resolution drops `/private` from them.
    static func realPath(_ path: String) throws -> String {
        guard let resolved = Darwin.realpath(path, nil) else { throw SpawnError.unresolvable(path) }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
