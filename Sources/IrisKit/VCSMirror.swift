import Foundation

/// #1435 slice 2: the broker-owned bare mirror `vcs fetch` and `vcs push` go through. The agent's repository is
/// never the one that talks to the network.
///
/// - **Out of it:** a fetch the mirror runs, so the agent's side is `upload-pack`, which runs no hook and takes no
///   program from repo-level config (`uploadpack.packObjectsHook` is honoured only from protected config).
/// - **Into it:** a fetch run in the agent's repository, never a push to it. git strips `GIT_CONFIG_COUNT` before
///   it starts `receive-pack` in another local repository, so a push would run that repository's own hooks
///   (measured: pre-receive, update and reference-transaction all ran). A fetch is one process, so the forced
///   settings below reach it, with `--upload-pack` named, auto gc and maintenance off, and the mirror as the far
///   side.
///
/// So the agent repository's config (`url.insteadOf`, `remote.*.uploadpack`, `core.fsmonitor`, filters, diff
/// drivers) and its hooks never reach a step that has the credential or the network, and nothing is checked out.
///
/// The mirror lives under `IrisPaths.vcsDir`, a protected directory, and holds only what Iris put there.
actor VCSMirror {
    static let shared = VCSMirror()

    struct Limits: Sendable {
        var maxFiles = 300
        var maxBytes = 5 * 1024 * 1024
    }

    private let root: URL
    private let remoteURL: @Sendable (String) -> String
    private let credentialConfig: [(key: String, value: String)]
    private let limits: Limits
    private let gitOverride: String?
    private let packageURL: @Sendable (String) -> String
    /// A test's hook, run in `resolve` after `.build/repositories` is checked and before anything is written there, to
    /// swap a link in at the worst moment.
    private let beforeResolveWrite: (@Sendable () -> Void)?
    /// #1914: the hex SHA-256 of the token the identity check matched (`ConfigManager.gitHubCredentialFingerprint`), handed
    /// to the credential helper, which answers only for that token: one another process swapped in since, or one the
    /// check didn't match, isn't sent.
    private let tokenFingerprint: @Sendable () -> String?

    /// `remoteURL` and `credentialConfig` are injectable so a test's "GitHub" is a local bare repository with no
    /// credential; production is `https://github.com/<repo>.git` through Iris's own credential helper.
    init(root: URL = IrisPaths.default.vcsDir,
         remoteURL: @escaping @Sendable (String) -> String = { "https://github.com/\($0).git" },
         credentialConfig: [(key: String, value: String)]? = nil, limits: Limits = Limits(), git: String? = nil,
         packageURL: @escaping @Sendable (String) -> String = { $0 }, beforeResolveWrite: (@Sendable () -> Void)? = nil,
         tokenFingerprint: @escaping @Sendable () -> String? = { ConfigManager.shared.gitHubCredentialFingerprint }) {
        self.root = root
        self.tokenFingerprint = tokenFingerprint
        self.remoteURL = remoteURL
        self.credentialConfig = credentialConfig ?? Self.helperConfig()
        self.limits = limits
        self.gitOverride = git
        self.packageURL = packageURL
        self.beforeResolveWrite = beforeResolveWrite
    }

    /// The credential for the mirror's own network steps: Iris's helper, which answers only for an allowed repo.
    /// #1513: under `swift test` this executable is the test runner, so a git asking it for a credential would run the
    /// whole suite again, nested. There the list is emptied instead: git has no helper to run, and with prompts off a
    /// credential ask fails at once. Detected as the rest of the product does (`XCTestCase` is linked only into tests).
    static func helperConfig(underTest: Bool = NSClassFromString("XCTestCase") != nil,
                             executable: String? = Bundle.main.executablePath) -> [(key: String, value: String)] {
        if underTest { return [("credential.helper", "")] }
        guard let exe = executable else { return [] }
        return [("credential.helper", ""), ("credential.helper", "!\(PluginAuthRunner.shellQuoted(exe)) --git-credential-helper"),
                ("credential.useHttpPath", "true")]
    }

    // MARK: running git

    struct Run: Sendable {
        var status: Int32
        var out: String
        var err: String
        var ok: Bool { status == 0 }
    }

    /// What every git the broker runs is forced to, at command scope, which beats any repository's own config: no
    /// hooks, no prompts, and no transport but the local one (`localTransport`) and, with `network`, https. The sandbox
    /// VM's git wrapper forces the same, with no transport at all (#1435 slice 4, `SandboxImage.forcedConfig`).
    static func forcedConfig(network: Bool, localTransport: Bool = true) -> [(key: String, value: String)] {
        var pairs = WorkspaceGit.overrides(hooks: "/dev/null").filter { $0.key != "protocol.file.allow" }
        pairs += [("protocol.allow", "never"), ("protocol.file.allow", localTransport ? "always" : "never"),
                  ("safe.bareRepository", "explicit"),
                  ("core.fsmonitor", "false"), ("fetch.recurseSubmodules", "false"), ("submodule.recurse", "false"),
                  ("transfer.fsckObjects", "true"), ("gc.auto", "0"), ("maintenance.auto", "false"),
                  ("fetch.writeCommitGraph", "false")]
        for name in ["git", "http", "ssh", "ext"] { pairs.append(("protocol.\(name).allow", "never")) }
        pairs.append(("protocol.https.allow", network ? "always" : "never"))
        return pairs
    }

    /// Every git the broker runs: no shell, no system or global config, no hooks, no prompts, no transport but
    /// the local one unless `network` (then https only), and `WorkspaceGit.overrides` at command scope, which beats
    /// any repository's own config. `credentials` false: no helper at all, for a public package's fetch (#1550).
    private func git(_ args: [String], network: Bool = false, credentials: Bool = true, stdin: Data? = nil,
                     timeout: Double = 120) async -> Run {
        guard let exe = await executable() else { return Run(status: 127, out: "", err: "no git 2.40 or later was found") }
        var pairs = Self.forcedConfig(network: network)
        if network && credentials { pairs += credentialConfig }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var env: [String: String] = [
            "PATH": "/usr/bin:/bin", "HOME": root.path, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_TERMINAL_PROMPT": "0", "GIT_ASKPASS": "/usr/bin/false", "SSH_ASKPASS": "/usr/bin/false",
            "GIT_PAGER": "cat", "GIT_OPTIONAL_LOCKS": "0", "GIT_NO_REPLACE_OBJECTS": "1",
            "GIT_CONFIG_COUNT": String(pairs.count),
        ]
        if network && credentials, let fingerprint = tokenFingerprint() {
            env[GitCredentialHelperCLI.fingerprintEnvironmentName] = fingerprint
        }
        for (i, pair) in pairs.enumerated() {
            env["GIT_CONFIG_KEY_\(i)"] = pair.key
            env["GIT_CONFIG_VALUE_\(i)"] = pair.value
        }
        let result = await ProcessGroupRunner.capture(executable: exe, arguments: args, environment: env, stdin: stdin,
                                                      timeoutSeconds: timeout)
        switch result {
        case .failure(let error): return Run(status: 126, out: "", err: "\(error)")
        case .success(let output):
            return Run(status: output.timedOut ? 124 : output.status, out: String(decoding: output.stdout, as: UTF8.self),
                       err: String(decoding: output.stderr, as: UTF8.self))
        }
    }

    private var resolvedGit: String??

    private func executable() async -> String? {
        if let gitOverride { return gitOverride }
        if let resolvedGit { return resolvedGit }
        var found: String?
        for dir in ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"] {
            guard let candidate = GitRead.executable(on: [dir]) else { continue }
            if await GitRead.versionSupported(executable: candidate) { found = candidate; break }
        }
        resolvedGit = .some(found)
        return found
    }

    // MARK: the mirror and the workspace

    func mirrorPath(_ repo: String) -> String {
        root.appendingPathComponent(repo + ".git").path
    }

    private func ensureMirror(_ repo: String) async -> String? {
        let path = mirrorPath(repo)
        if FileManager.default.fileExists(atPath: path + "/HEAD") { return nil }
        let made = await git(["init", "--bare", "-q", path])
        return made.ok ? nil : "Refused: the vcs mirror for \(repo) couldn't be made (\(Self.firstLine(made.err)))."
    }

    /// The workspace as a repository the broker will touch: a work tree whose `.git` is a real directory or a
    /// gitfile (a linked worktree), never a symlink, and whose git directory is not under Iris's own home.
    static func workspaceRefusal(_ workspace: String?, irisRoot: URL = IrisPaths.default.root) -> String? {
        guard let workspace, !workspace.isEmpty else { return "Refused: vcs needs the conversation's workspace to be a git repository." }
        let dotGit = (workspace as NSString).appendingPathComponent(".git")
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: dotGit) else {
            return "Refused: the workspace has no .git, so there is nothing for vcs to push or fetch into."
        }
        let type = attributes[.type] as? FileAttributeType
        if type == .typeSymbolicLink { return "Refused: the workspace's .git is a symbolic link, which vcs doesn't follow." }
        var gitDir = dotGit
        if type == .typeRegular {
            guard let text = try? String(contentsOfFile: dotGit, encoding: .utf8), text.hasPrefix("gitdir: ") else {
                return "Refused: the workspace's .git file isn't a gitdir pointer."
            }
            let target = text.dropFirst("gitdir: ".count).trimmingCharacters(in: .whitespacesAndNewlines)
            gitDir = (target as NSString).isAbsolutePath ? target : (workspace as NSString).appendingPathComponent(target)
        } else if type != .typeDirectory {
            return "Refused: the workspace's .git is neither a directory nor a gitdir file."
        }
        let real = IrisPaths.realPath(gitDir).lowercased()
        let home = IrisPaths.realPath(irisRoot.path).lowercased()
        if real == home || real.hasPrefix(home + "/") { return "Refused: the workspace's git directory is inside Iris's own folder." }
        return nil
    }

    // MARK: fetch

    /// `main` (and `branch`, or pull request `pr`'s head, when given) from GitHub into the mirror, then into the
    /// workspace as `refs/remotes/origin/<name>` (`origin/pr/<n>` for a PR). Nothing is checked out or merged.
    func fetch(repo: String, branch: String?, pr: Int? = nil, workspace: String?) async -> String {
        if let refusal = Self.workspaceRefusal(workspace) { return refusal }
        if let branch, !VCSTool.isBranchName(branch) { return "Refused: \"\(VCSTool.shown(branch))\" is not a branch name vcs accepts." }
        if let pr, pr <= 0 { return "Refused: a pull request number must be positive." }
        if let failure = await ensureMirror(repo) { return failure }
        let mirror = mirrorPath(repo)
        // (GitHub's ref, the name it gets under refs/remotes/github and refs/remotes/origin)
        var refs = [("refs/heads/\(VCSTool.base)", VCSTool.base)]
        if let branch, branch != VCSTool.base { refs.append(("refs/heads/\(branch)", branch)) }
        if let pr { refs.append(("refs/pull/\(pr)/head", "pr/\(pr)")) }
        let names = refs.map(\.1)
        let specs = refs.map { "+\($0.0):refs/remotes/github/\($0.1)" }
        let fetched = await git(["--git-dir=\(mirror)", "fetch", "--no-tags", "--no-write-fetch-head", remoteURL(repo)] + specs, network: true)
        guard fetched.ok else { return "Refused: the fetch from GitHub failed (\(Self.firstLine(fetched.err)))." }
        let delivered = await git(["-C", workspace!, "fetch", "--upload-pack=git-upload-pack", "--no-tags", "--no-write-fetch-head",
                                   "--no-auto-gc", "--no-auto-maintenance", "--no-recurse-submodules", mirror]
                                  + names.map { "+refs/remotes/github/\($0):refs/remotes/origin/\($0)" })
        guard delivered.ok else { return "Refused: the fetched refs couldn't be written into the workspace (\(Self.firstLine(delivered.err)))." }
        var shown: [String] = []
        for name in names {
            let sha = await git(["--git-dir=\(mirror)", "rev-parse", "--verify", "refs/remotes/github/\(name)"]).out
            shown.append("origin/\(name) at \(sha.prefix(7))")
        }
        return "Fetched " + shown.joined(separator: ", ") + "."
    }

    // MARK: resolve (#1550)

    /// Where Iris keeps its own copy of each Swift package it fetched, beside the repository mirrors.
    private var packagesDir: URL { root.appendingPathComponent("packages") }

    static let newDependencyPrefix = "Refused: a NEW dependency needs the owner"

    /// The pins in the workspace's `Package.resolved` into `.build/repositories`, where the judged sandbox's offline
    /// `swift build --force-resolved-versions` finds them. Only a package whose URL is in GitHub's main's
    /// `Package.resolved` is fetched, from main's spelling of the URL, with no credential and nothing the agent wrote
    /// in the request: every branch and tag comes down, and the pinned commit is checked here. Each mirror in the
    /// workspace is a fresh clone of Iris's own copy, so a config planted in the old one never runs.
    func resolve(repo: String, workspace: String?) async -> (result: String, outsideCode: Bool) {
        if let refusal = Self.workspaceRefusal(workspace) { return (refusal, false) }
        let workspace = workspace!
        let wanted: [SwiftPMPins.Pin]
        switch Self.workspacePins(workspace) {
        case .refused(let reason): return ("Refused: " + reason, false)
        case .pins(let pins): wanted = pins
        }
        guard !wanted.isEmpty else { return ("Nothing to resolve: Package.resolved has no pins.", false) }
        if let failure = await ensureMirror(repo) { return (failure, false) }
        let mirror = mirrorPath(repo)
        let main = await git(["--git-dir=\(mirror)", "fetch", "--no-tags", "--no-write-fetch-head", remoteURL(repo),
                              "+refs/heads/\(VCSTool.base):refs/remotes/github/\(VCSTool.base)"], network: true)
        guard main.ok else { return ("Refused: GitHub's \(VCSTool.base) couldn't be fetched to read its Package.resolved (\(Self.firstLine(main.err))).", false) }
        let shown = await git(["--git-dir=\(mirror)", "show", "refs/remotes/github/\(VCSTool.base):Package.resolved"])
        guard shown.ok else { return (Self.newDependencyRefusal(wanted.map(\.url)), false) }
        guard case .pins(let reviewed) = SwiftPMPins.parse(Data(shown.out.utf8)) else {
            return ("Refused: \(VCSTool.base)'s Package.resolved can't be read, so no dependency can be checked against it.", false)
        }
        var known: [String: SwiftPMPins.Pin] = [:]
        for pin in reviewed { known[SwiftPMPins.canonicalLocation(pin.url)] = pin }
        let new = wanted.filter { known[SwiftPMPins.canonicalLocation($0.url)] == nil }
        guard new.isEmpty else { return (Self.newDependencyRefusal(new.map(\.url)), false) }
        guard let repositories = Self.repositoriesDirectory(workspace) else {
            return ("Refused: the workspace's .build/repositories is a symbolic link or outside the workspace, so vcs resolve won't write there.", false)
        }
        defer { close(repositories.fd) }
        beforeResolveWrite?()

        var done: [String] = []
        var outside = false
        for pin in wanted {
            let reviewedPin = known[SwiftPMPins.canonicalLocation(pin.url)]!
            // Iris's copy is keyed by main's spelling; the workspace's folder by the workspace's, which is the spelling
            // SwiftPM reads there (the hash is the same, the name's case may not be; dev-2's review).
            let store = packagesDir.appendingPathComponent(SwiftPMPins.mirrorFolderName(reviewedPin.url) + ".git").path
            let folder = SwiftPMPins.mirrorFolderName(pin.url)
            if !FileManager.default.fileExists(atPath: store + "/HEAD") {
                let made = await git(["init", "--bare", "-q", store])
                guard made.ok else { return ("Refused: Iris's copy of \(folder) couldn't be made (\(Self.firstLine(made.err))).", outside) }
            }
            let fetched = await git(["--git-dir=\(store)", "fetch", "--no-write-fetch-head", packageURL(reviewedPin.url),
                                     "+refs/heads/*:refs/heads/*", "+refs/tags/*:refs/tags/*"],
                                    network: true, credentials: false, timeout: 600)
            guard fetched.ok else { return ("Refused: \(VCSTool.shown(reviewedPin.url)) couldn't be fetched (\(Self.firstLine(fetched.err))).", outside) }
            guard await git(["--git-dir=\(store)", "cat-file", "-e", "\(pin.revision)^{commit}"]).ok else {
                return ("Refused: \(VCSTool.shown(reviewedPin.url)) has no commit \(pin.revision.prefix(12)) on any branch or tag.", outside)
            }
            // Fresh, so a config planted in the old mirror never reaches a later git. The agent can still change this one
            // once it's in place; only its sandboxed swift (#1534 S4) reads it, so that change runs nothing outside the box.
            // Only fresh, unique names are ever written or deleted by path, so a link swapped into the path meanwhile can
            // at worst redirect them to a folder nobody else could have; every rename is relative to the folder checked
            // above, held open, so none can be redirected (dev-2's review).
            let incomingName = ".\(folder).iris-incoming-\(UUID().uuidString)"
            let incoming = (repositories.path as NSString).appendingPathComponent(incomingName)
            let cloned = await git(["clone", "--mirror", "--no-local", "-q", store, incoming])
            guard cloned.ok else { return ("Refused: \(folder) couldn't be copied into the workspace (\(Self.firstLine(cloned.err))).", outside) }
            _ = await git(["--git-dir=\(incoming)", "config", "remote.origin.url", pin.url])
            let oldName = ".\(folder).iris-old-\(UUID().uuidString)"
            let setAside = renameat(repositories.fd, folder, repositories.fd, oldName) == 0
            guard setAside || errno == ENOENT, renameat(repositories.fd, incomingName, repositories.fd, folder) == 0 else {
                try? FileManager.default.removeItem(atPath: incoming)
                return ("Refused: \(folder) couldn't be put in place in .build/repositories.", outside)
            }
            if setAside { try? FileManager.default.removeItem(atPath: (repositories.path as NSString).appendingPathComponent(oldName)) }
            if pin.revision != reviewedPin.revision { outside = true }
            done.append("\(folder) at \(pin.revision.prefix(7))")
        }
        let moved = outside ? " At least one is at a commit main doesn't pin, so its code is outside code." : ""
        return ("Resolved " + done.joined(separator: ", ") + " into .build/repositories. swift build uses them offline, "
                + "only at Package.resolved's pins." + moved, outside)
    }

    static func newDependencyRefusal(_ urls: [String]) -> String {
        newDependencyPrefix + ": " + urls.map(VCSTool.shown).joined(separator: ", ")
            + " isn't in \(VCSTool.base)'s Package.resolved. Ask the owner to run `swift package resolve` from their own terminal, "
            + "or to merge the dependency to \(VCSTool.base) first."
    }

    /// The workspace's own `Package.resolved`: a regular file, never followed through a link.
    static func workspacePins(_ workspace: String) -> SwiftPMPins.Parsed {
        let path = (workspace as NSString).appendingPathComponent("Package.resolved")
        var info = stat()
        guard lstat(path, &info) == 0 else { return .refused("the workspace has no Package.resolved to resolve.") }
        guard info.st_mode & S_IFMT == S_IFREG else { return .refused("the workspace's Package.resolved isn't a regular file.") }
        guard info.st_size <= SwiftPMPins.maxFileBytes, let data = FileManager.default.contents(atPath: path) else {
            return .refused("the workspace's Package.resolved is larger than \(SwiftPMPins.maxFileBytes / 1024) KB or unreadable.")
        }
        return SwiftPMPins.parse(data)
    }

    /// `.build/repositories` in the workspace, made if missing, opened and held: nil when `.build` or `repositories` is a
    /// symbolic link or not a folder. Iris writes there unsandboxed, so it follows no link the agent made, and its
    /// renames go through this descriptor, which a link swapped into the path later (a parallel tool batch, or a
    /// background job; dev-3, dev-2) can't redirect. `path` is for git, which takes a path: only fresh names go through
    /// it. The caller closes `fd`.
    static func repositoriesDirectory(_ workspace: String) -> (fd: Int32, path: String)? {
        var fd = open(workspace, O_RDONLY | O_DIRECTORY)
        guard fd >= 0 else { return nil }
        for component in [".build", "repositories"] {
            if mkdirat(fd, component, 0o755) != 0 && errno != EEXIST { close(fd); return nil }
            let next = openat(fd, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            close(fd)
            guard next >= 0 else { return nil }
            fd = next
        }
        return (fd, (workspace as NSString).appendingPathComponent(".build/repositories"))
    }

    // MARK: push

    /// The workspace's `refs/heads/<branch>` into the mirror, checked against the policy there, then to GitHub's
    /// branch of the same name. A force push is only ever with a lease on what GitHub had a moment before.
    func push(repo: String, branch: String, force: Bool, caller: VCSTool.Caller, workspace: String?,
              policy: VCSPolicyStore.Policy) async -> String {
        if let refusal = caller.headRefusal(branch) { return refusal }
        if let refusal = Self.workspaceRefusal(workspace) { return refusal }
        if let failure = await ensureMirror(repo) { return failure }
        let mirror = mirrorPath(repo)
        let staged = "refs/vcs/staged/\(branch)"
        // Out of the workspace by a fetch the mirror runs: the workspace is the upload side.
        let collected = await git(["--git-dir=\(mirror)", "fetch", "--no-tags", "--no-write-fetch-head", workspace!,
                                   "+refs/heads/\(branch):\(staged)"])
        guard collected.ok else { return "Refused: the workspace has no branch \(branch) vcs could read (\(Self.firstLine(collected.err)))." }
        let base = await git(["--git-dir=\(mirror)", "fetch", "--no-tags", "--no-write-fetch-head", remoteURL(repo),
                              "+refs/heads/\(VCSTool.base):refs/remotes/github/\(VCSTool.base)"], network: true)
        guard base.ok else { return "Refused: GitHub's \(VCSTool.base) couldn't be fetched to check against (\(Self.firstLine(base.err)))." }
        if let refusal = await policyRefusal(mirror: mirror, tip: staged, policy: policy) { return refusal }

        var args = ["--git-dir=\(mirror)", "push", "--no-verify", "--porcelain", remoteURL(repo)]
        if force {
            // The lease is on what GitHub's branch was just now, or that it doesn't exist.
            let remote = await git(["--git-dir=\(mirror)", "ls-remote", "--heads", remoteURL(repo), "refs/heads/\(branch)"], network: true)
            guard remote.ok else { return "Refused: GitHub's \(branch) couldn't be read for the force push's lease." }
            let expected = remote.out.split(separator: "\t").first.map(String.init) ?? ""
            args.append("--force-with-lease=refs/heads/\(branch):\(expected)")
        }
        args.append("\(staged):refs/heads/\(branch)")
        let pushed = await git(args, network: true)
        guard pushed.ok else {
            let reason = pushed.out.contains("rejected") || pushed.err.contains("rejected")
                ? "GitHub has commits on \(branch) this push doesn't contain; fetch and rebase, or push with force"
                : Self.firstLine(pushed.err)
            return "Refused: the push to GitHub failed (\(reason))."
        }
        let sha = await git(["--git-dir=\(mirror)", "rev-parse", "--verify", staged]).out
        return "Pushed \(branch) at \(sha.prefix(7)) to \(repo)."
    }

    /// The policy on what the branch adds over GitHub's main: no protected path in any of its commits, at most
    /// `maxFiles` files and `maxBytes` of new blobs in the net change, and no symlink that points outside the tree.
    private func policyRefusal(mirror: String, tip: String, policy: VCSPolicyStore.Policy) async -> String? {
        let mainRef = "refs/remotes/github/\(VCSTool.base)"
        let mergeBase = await git(["--git-dir=\(mirror)", "merge-base", mainRef, tip])
        guard mergeBase.ok, let base = mergeBase.out.split(separator: "\n").first.map(String.init) else {
            return "Refused: the branch shares no history with \(VCSTool.base)."
        }
        // Every path any commit touches, so a protected file added then removed is still seen. Without a merge option git
        // lists no files for a merge, so one whose resolution rewrote a workflow passed (dev-2's #1448 review);
        // `dense-combined` lists only what the merge changed against all its parents, so a catch-up merge of a main that
        // changed a workflow isn't refused for main's own change (dev-3's). The net change is checked below too.
        let touched = await git(["--git-dir=\(mirror)", "log", "--diff-merges=dense-combined", "--format=", "--name-only", "-z",
                                 "--no-renames", "\(base)..\(tip)"])
        guard touched.ok else { return "Refused: the branch's commits couldn't be listed." }
        let paths = Set(touched.out.split(separator: "\0").map(String.init).filter { !$0.isEmpty && $0 != "\n" }
            .map { $0.trimmingCharacters(in: .newlines) })
        if let hit = paths.sorted().first(where: policy.protects) {
            return "Refused: the branch touches \(VCSTool.shown(hit)), a protected path, so it needs a person to push it."
        }
        let raw = await git(["--git-dir=\(mirror)", "diff", "--raw", "-z", "--no-renames", "--no-ext-diff", "--no-textconv", base, tip])
        guard raw.ok else { return "Refused: the branch's change couldn't be read." }
        let entries = Self.rawEntries(raw.out)
        // Defence in depth: the log walk above already lists every path any commit or merge changed, so this net check
        // can't refuse anything it missed today; it stays so a future change to that walk can't open the hole alone.
        if let hit = entries.map(\.path).sorted().first(where: policy.protects) {
            return "Refused: the branch changes \(VCSTool.shown(hit)), a protected path, so it needs a person to push it."
        }
        guard entries.count <= limits.maxFiles else { return "Refused: the branch changes \(entries.count) files; vcs pushes at most \(limits.maxFiles)." }
        let added = entries.filter { $0.newSHA != String(repeating: "0", count: $0.newSHA.count) }
        if !added.isEmpty {
            let sizes = await git(["--git-dir=\(mirror)", "cat-file", "--batch-check=%(objectsize)"],
                                  stdin: Data(added.map(\.newSHA).joined(separator: "\n").appending("\n").utf8))
            let total = sizes.out.split(separator: "\n").compactMap { Int($0) }.reduce(0, +)
            guard sizes.ok, total <= limits.maxBytes else {
                return "Refused: the branch adds more than \(limits.maxBytes / 1024 / 1024) MB; vcs doesn't push that much at once."
            }
        }
        for link in added where link.newMode == "120000" {
            let target = await git(["--git-dir=\(mirror)", "cat-file", "blob", link.newSHA]).out
            if !Self.symlinkStaysInTree(path: link.path, target: target) {
                return "Refused: \(VCSTool.shown(link.path)) is a symbolic link pointing outside the repository."
            }
        }
        return nil
    }

    struct RawEntry: Equatable { let newMode: String; let newSHA: String; let path: String }

    /// `git diff --raw -z`: `:<old mode> <new mode> <old sha> <new sha> <status>\0<path>\0`, repeated.
    static func rawEntries(_ text: String) -> [RawEntry] {
        let fields = text.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        var entries: [RawEntry] = []
        var i = 0
        while i + 1 < fields.count {
            let meta = fields[i].split(separator: " ")
            if fields[i].hasPrefix(":"), meta.count >= 5 {
                entries.append(RawEntry(newMode: String(meta[1]), newSHA: String(meta[3]), path: fields[i + 1]))
                i += 2
            } else {
                i += 1
            }
        }
        return entries
    }

    static func symlinkStaysInTree(path: String, target: String) -> Bool {
        guard !target.hasPrefix("/"), !target.hasPrefix("~") else { return false }
        var depth = path.split(separator: "/").count - 1
        for part in target.split(separator: "/") {
            if part == ".." { depth -= 1 } else if part != "." { depth += 1 }
            if depth < 0 { return false }
        }
        return true
    }

    static func firstLine(_ text: String) -> String {
        let line = text.split(separator: "\n").first.map(String.init) ?? "no detail"
        return VCSTool.shown(SecretScrub.scrub(line, []))
    }
}
