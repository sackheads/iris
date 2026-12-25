import Foundation

/// What a `mutating` job was granted at creation (#282, spec §1): the host directories its
/// container mounts and its host file tools may use, and whether its commands may reach the
/// network. Stored inside `JobPolicy.grants`, so an older build reads a granted job as an
/// ungranted one — the safe direction — and there is no jobs migration.
struct JobGrant: Codable, Equatable, Sendable {
    /// Ordered. The first read-write entry is the working directory (§0.6). Sources are stored
    /// canonical (`IrisPaths.canonicalPath`) by the tools that create a grant.
    var mounts: [ContainerMount]
    /// `false` attaches the container to the host-only `iris-isolated` network with no DNS (§0.7).
    var network: Bool

    init(mounts: [ContainerMount] = [], network: Bool = false) {
        self.mounts = mounts
        self.network = network
    }

    /// The host side of the run's working directory — the hidden conversation's `workspacePath`
    /// and the path the host file tools resolve against; nil means `/`. The container's own `-w`
    /// is the same mount's target (`workspaceMount`), which differs only when one was named.
    var workingDirectory: String? { mounts.first(where: { !$0.readOnly })?.source }

    /// The working directory's mount, as `SandboxSessionManager.run` takes its `workspace`: the
    /// first read-write one. nil means no read-write mount, which the manager mounts as nothing
    /// and runs in `/` (§0.6).
    var workspaceMount: ContainerMount? { mounts.first(where: { !$0.readOnly }) }

    /// The mounts in the runtime's `source[:target][:ro]` grammar.
    var mountEntries: [String] { mounts.map(\.entry) }

    private enum CodingKeys: String, CodingKey { case mounts, network }

    /// Invariant 1 on both keys. A mount that will not parse throws on purpose: half a grant is
    /// not a grant, and `JobPolicy`'s decoder turns the throw into "no grant".
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mounts = try c.decodeIfPresent([ContainerMount].self, forKey: .mounts) ?? []
        network = try c.decodeIfPresent(Bool.self, forKey: .network) ?? false
    }
}

extension JobGrant {
    static let grantNeedsMutating = "A grant (mounts or network) is only accepted on a mutating job: a read-only run has no mounts and no network by definition. Pass profile 'mutating', or drop mounts and network."
    static func malformed(_ entry: String, _ reason: String) -> String { "the mount `\(entry)` cannot be used — \(reason)." }
    static func missing(_ source: String) -> String { "the mount source \(source) does not exist." }
    static func notADirectory(_ source: String) -> String {
        "the mount source \(source) is a file, and a file cannot be mounted — mount its directory instead."
    }
    static func tooBroad(_ source: String) -> String {
        "the mount source \(source) is too broad to grant (the whole filesystem, a volume or mount point, the home directory, or a system root such as /System, /Library, /usr, /private, /var, /etc, /bin, /sbin or /Volumes) — name the directory the job actually works in."
    }
    static func protected(_ source: String) -> String {
        IrisPaths.standard.agentFacing("the mount source \(source) is or contains Iris's own directory (~/.iris), which a job may not mount.")
    }
    /// Worded for the installed app's home when a dev process is the one refusing (`WatchRoot`'s
    /// `.protectedRelease`): that directory is not this build's own, so neither "Iris's own" nor
    /// a rewrite to this build's `~/.iris-dev` spelling applies — it is always literally `~/.iris`.
    static func protectedRelease(_ source: String) -> String {
        "the mount source \(source) is or contains the installed Iris app's directory (~/.iris), which a job may not mount."
    }
    /// #1478: `WatchRoot`'s `.protectedDevHome`, `~/.iris-dev` under an `IRIS_DEV_HOME` override.
    static func protectedDevHome(_ source: String) -> String {
        "the mount source \(source) is or contains the dev builds' usual home (~/.iris-dev), which a job on another dev home may not mount."
    }
    static let readOnlyFirst = "the first mount must be read-write when any later one is, because it is the job's working directory — put the read-write directory first."
    static func duplicate(_ source: String) -> String { "the mount source \(source) is listed twice." }

    /// §0.12: the stores a grant may not mount, whatever the mode. A grant is a standing capability
    /// written by a model from text it read, and `~/.ssh:ro` beside `network: true` is otherwise a
    /// permitted grant. Spelled once; matched on canonical paths, so a link to a store is the store;
    /// and in both directions, as `~/.iris` is — a mount that *contains* a store (`~/.config`,
    /// `~/Library`) hands over the store with everything around it.
    static let credentialStores = ["~/.ssh", "~/.aws", "~/.gnupg", "~/.config/gh", "~/.docker", "~/.kube",
                                   "~/.azure", "~/.cargo", "~/.m2", "~/.terraform.d", "~/.oci", "~/.gem", "~/.password-store",
                                   "~/Library/Keychains", "~/Library/Cookies", "~/Library/Application Support/com.apple.container",
                                   "~/Library/Group Containers", "~/Library/Containers"]
    static func credentialStoreRefusal(_ source: String) -> String {
        "the mount source \(source) is or contains a credential store; copy the one key the job needs into a directory made for it."
    }

    static func startupLocationRefusal(_ source: String) -> String {
        "the mount source \(source) is or contains a folder your Mac runs programs or settings from (~/Library/LaunchAgents, ~/.config, ~/bin, ~/.local/bin), which a job may not mount."
    }

    static func loginPathRefusal(_ source: String, entry: String) -> String {
        "the mount source \(source) is or holds \(entry), a folder on your login PATH: a sandbox that can write there could leave a program your Mac then runs. Mount it read-only, or use a folder made for the job."
    }

    /// #616: the login-PATH folder a read-write mount at `canonical` is or holds, compared by real
    /// path on both sides, so an entry that's a link into a mount counts as held by it. Not one it
    /// sits inside (#717, planner): a PATH lookup finds only an entry's direct children, so a
    /// mount below an entry can't put anything on the PATH, and a broad entry such as `$HOME`
    /// would otherwise refuse every mount under it. `restrictedPath` already drops a writable
    /// folder from a silent read's PATH; this keeps a sandbox from being able to write one at all.
    static func loginPathEntry(touching canonical: String, loginPath: [String]) -> String? {
        let lowered = FilesystemFold.fold(IrisPaths.canonicalPath(canonical))
        for entry in loginPath where entry.hasPrefix("/") {
            let place = FilesystemFold.fold(IrisPaths.canonicalPath(entry))
            if lowered == place || place.hasPrefix(lowered + "/") { return entry }
        }
        return nil
    }

    static func isCredentialStore(_ canonicalSource: String, home: String) -> Bool {
        let lowered = FilesystemFold.fold(canonicalSource)
        return credentialStores.contains { entry in
            let store = FilesystemFold.fold(IrisPaths.canonicalPath(home + entry.dropFirst()))
            return lowered == store || lowered.hasPrefix(store + "/") || store.hasPrefix(lowered + "/")
        }
    }

    /// The grant `mounts`/`network` describe, or the sentence refusing it (spec §1, in its order).
    /// Every question is asked of the *resolved* source, never the spelling — `~/x -> /` is a
    /// mount of the whole disk — and the resolved source is what is stored (§0.8 compares against
    /// it at every fire). Naming neither argument is `.success(nil)`; naming `network: false` on a
    /// mutating job is a grant of "no mounts · network off" (§0.11) — the person said off.
    static func resolve(mounts: [String]?, network: Bool?, profile: JobProfile,
                        fileManager: FileManager = .default, paths: IrisPaths = .default,
                        home: String = NSHomeDirectory(),
                        isVolume: (String) throws -> Bool = { try WatchRoot.isMountPoint($0) },
                        identity: BuildIdentity = .current,
                        release: IrisPaths = .release,
                        devHome: IrisPaths? = IrisPaths.overriddenDevHome,
                        loginPath: [String] = BinaryResolver.defaultSearchDirs()) -> Result<JobGrant?, ToolMessage> {
        let entries = mounts ?? []
        guard !entries.isEmpty || network != nil else { return .success(nil) }
        guard profile == .mutating else {
            // A read-only job that named nothing it does not already have — no mounts, network
            // off — asked for nothing; anything else is the contradiction §0.3 refuses.
            if entries.isEmpty, network == false { return .success(nil) }
            return .failure(ToolMessage(grantNeedsMutating))
        }

        var resolved: [ContainerMount] = []
        for entry in entries {
            let parsed: ContainerMount
            // `~/proj` is the spelling a model reaches for, and the entry grammar has no other use
            // for a leading `~`; expanded here so it is judged as its absolute form. Every other
            // relative source is still the volume-name refusal.
            do { parsed = try ContainerMount(parsing: IrisEngine.expandTilde(entry)) }
            catch ContainerRuntimeError.invalidMount(_, let reason) { return .failure(ToolMessage(malformed(entry, reason))) }
            catch { return .failure(ToolMessage(malformed(entry, "\(error)"))) }   // backstop; parsing only throws invalidMount
            let source = IrisPaths.canonicalPath(parsed.source)
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: source, isDirectory: &isDirectory) else {
                return .failure(ToolMessage(missing(source)))
            }
            guard isDirectory.boolValue else { return .failure(ToolMessage(notADirectory(source))) }
            // The breadth rule is `WatchRoot`'s — shared, not copied, so the two can never drift.
            switch WatchRoot.breadthProblem(for: source, paths: paths, home: home, isVolume: isVolume,
                                            identity: identity, release: release, devHome: devHome) {
            case .tooBroad: return .failure(ToolMessage(tooBroad(source)))
            case .protectedIris: return .failure(ToolMessage(protected(source)))
            case .protectedRelease: return .failure(ToolMessage(protectedRelease(source)))
            case .protectedDevHome: return .failure(ToolMessage(protectedDevHome(source)))
            case nil: break
            }
            // Home and every folder above it, by its own rule (#649): a parent of home used to be
            // refused only because Iris's folder sat inside it.
            if HomeMount.isHomeOrAbove(source, home: home) { return .failure(ToolMessage(tooBroad(source))) }
            if isCredentialStore(source, home: home) { return .failure(ToolMessage(credentialStoreRefusal(source))) }
            // #611: nor a place a Mac program runs from or reads as configuration, in either direction.
            if HomeMount.touches(source, HomeMount.startupLocations, home: home) {
                return .failure(ToolMessage(startupLocationRefusal(source)))
            }
            if !parsed.readOnly, let entry = loginPathEntry(touching: source, loginPath: loginPath) {
                return .failure(ToolMessage(loginPathRefusal(source, entry: entry)))
            }
            // An unnamed target is identity to the *stored* source — what "recorded as the directory
            // each path resolves to" promises — not to the spelling: `/private/tmp/x` would otherwise
            // store as `/tmp/x:/private/tmp/x`, and every command would see a path `write_file`
            // cannot name. A named target is the person's, verbatim.
            let target = parsed.target == parsed.source ? source : parsed.target
            resolved.append(ContainerMount(source: source, target: target, readOnly: parsed.readOnly))
        }
        // §0.6: the working directory is never in doubt. Before the duplicate check, in §1's order.
        if let first = resolved.first, first.readOnly, resolved.contains(where: { !$0.readOnly }) {
            return .failure(ToolMessage(readOnlyFirst))
        }
        var seen: Set<String> = []
        for mount in resolved where !seen.insert(mount.source).inserted {
            return .failure(ToolMessage(duplicate(mount.source)))
        }
        // #616: recorded before the grant is stored or used. A grant that can't be recorded isn't given.
        guard WritableRootsRecord(paths: paths).record(resolved.filter { !$0.readOnly }.map(\.source)) else {
            return .failure(ToolMessage(WritableRootsRecord.refusal))
        }
        return .success(JobGrant(mounts: resolved, network: network ?? false))
    }

    /// One line, the same on the result, `/jobs` and the card: each mount's mode, its source (and
    /// target when different), which one is the working directory, the network bit, and the
    /// nesting note when a source lies under another.
    func describe(hostNote: Bool = false) -> String {
        var parts: [String] = mounts.map { mount in
            var text = (mount.readOnly ? "read-only " : "read-write ") + mount.source
            if mount.target != mount.source { text += " \u{2192} \(mount.target)" }
            if !mount.readOnly, mount.source == workingDirectory { text += " (working directory)" }
            return text
        }
        if parts.isEmpty { parts.append("no mounts") }
        // `hostNote` is the listing's: an `--internal` network still reaches the Mac's own
        // listeners (measured, §0.7), and `/jobs` is where a person reads what a job can reach.
        parts.append(network ? "network on" : (hostNote ? "network off (host reachable)" : "network off"))
        for inner in mounts {
            if let outer = mounts.first(where: { $0.source != inner.source && inner.source.hasPrefix($0.source + "/") }) {
                parts.append("nested: \(inner.source) under \(outer.source), whose mode applies beneath it")
            }
        }
        return parts.joined(separator: " \u{00B7} ")
    }

    var sentence: String { "Grant: \(describe())." }
}

extension JobGrant {
    /// Why this grant cannot be honoured *now*, or nil (spec §0.8): every source must still
    /// canonicalise to itself and be a directory — `GateEvaluator.mountDrift`'s rule, with the
    /// grant's sentence. The stored source is already canonical, so any difference is a change made
    /// since the grant was given.
    static func drift(_ grant: JobGrant, fileManager: FileManager = .default,
                      loginPath: [String] = BinaryResolver.defaultSearchDirs()) -> String? {
        for mount in grant.mounts {
            // #616, re-checked at every fire: a grant stored before the rule, or a PATH that
            // gained this folder since, is refused the same way.
            if !mount.readOnly, let entry = loginPathEntry(touching: mount.source, loginPath: loginPath) {
                return loginPathReason(mount.source, entry: entry)
            }
            guard IrisPaths.canonicalPath(mount.source) == mount.source else {
                return sourceUnavailableReason(mount.source)
            }
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: mount.source, isDirectory: &isDirectory), isDirectory.boolValue else {
                return sourceUnavailableReason(mount.source)
            }
        }
        return nil
    }

    /// The run row's reason when `drift` finds a source changed since the grant was given.
    static func sourceUnavailableReason(_ path: String) -> String { "grant source unavailable: \(path)" }

    /// The run row's reason when a read-write grant mount touches a login-PATH folder (#616).
    static func loginPathReason(_ path: String, entry: String) -> String { "grant mount on the login PATH: \(path) (\(entry))" }
}

extension JobGrant {
    /// The entries to hand `SandboxSessionManager.run` as `extraMounts`: every mount except the
    /// working directory's — the first read-write one, which `run` receives as its `workspace` and
    /// `mountList` mounts itself, at its target; listing it here as well would be two `--mount`
    /// flags for one directory.
    func extraMountEntries() -> [String] {
        guard let workspace = mounts.firstIndex(where: { !$0.readOnly }) else { return mountEntries }
        return mounts.enumerated().filter { $0.offset != workspace }.map(\.element.entry)
    }
}

extension JobGrant {
    private static func isUnder(_ path: String, _ source: String) -> Bool {
        path == source || path.hasPrefix(source.hasSuffix("/") ? source : source + "/")
    }

    /// Each mount with its source taken to the real path, so a source stored as `/tmp/x` meets a
    /// candidate that resolved to `/private/tmp/x`. A source that will not resolve covers nothing.
    private var realMounts: [(mount: ContainerMount, real: String)] {
        mounts.compactMap { mount in IrisPaths.realPathForAllow(mount.source).map { (mount, $0) } }
    }

    /// Exact (§0.13 as amended): both sides are `realpath(3)` output, and realpath returns the
    /// on-disk case for every existing component (measured), so the stored source and the
    /// candidate already agree in case on a case-insensitive volume, and on a case-sensitive one
    /// a real path differing in case only is a different, existing directory — a fold here would
    /// send `/Vol/PROJ/x` into the granted `/Vol/proj/x`. Only `relativeComponents`, which reads
    /// the *spelled* path, folds case. The descriptor walk (Task 4c) then proves the file is
    /// really under the entry.
    func covering(_ realPath: String) -> ContainerMount? {
        realMounts.filter { Self.isUnder(realPath, $0.real) }
            .max { $0.real.count < $1.real.count }?.mount
    }

    /// The lexical components of the call's path beneath `mount.source` — the spelling the walk
    /// descends, `.` removed. nil when the path is not spelled under the source (case-insensitively —
    /// a spelling that only *resolves* into the mount, the `/private` firmlink or a link from
    /// outside, has no components to walk from the mount's root) or when any component is `..`
    /// (the walk refuses it again on its own; this is the earlier, cheaper no).
    func relativeComponents(of details: String, cwd: String?, under mount: ContainerMount) -> [String]? {
        relativeComponents(spelled: ToolExecutor.resolvePath(details, cwd: cwd), under: mount)
    }

    /// A spelled path in the form a stored source takes. `IrisPaths.canonicalPath` strips `/private` from
    /// `/var`, `/tmp` and `/etc` (the system's three root links), so a grant given as `/private/tmp/x` is
    /// stored as `/tmp/x` and a call spelled `/private/tmp/x/f` (what `realpath` and Finder print) would
    /// otherwise be spelled outside it (#872). Whole components only: `/privatefoo/tmp` and
    /// `/private/varx` are left alone. Only this lexical spelling changes; `covering`'s real-path check
    /// and the descriptor walk are what keep a link out of the mount refused.
    static func storedSpelling(_ spelled: String) -> String {
        let parts = spelled.split(separator: "/", omittingEmptySubsequences: false)
        guard spelled.hasPrefix("/"), parts.count > 2, parts[1] == "private", ["var", "tmp", "etc"].contains(String(parts[2])) else { return spelled }
        return "/" + parts[2...].joined(separator: "/")
    }

    /// `relativeComponents` for a path `ToolExecutor.resolvePath` already resolved (it expands `~`).
    private func relativeComponents(spelled rawSpelled: String, under mount: ContainerMount) -> [String]? {
        let spelled = Self.storedSpelling(rawSpelled)
        let source = mount.source.count > 1 && mount.source.hasSuffix("/") ? String(mount.source.dropLast()) : mount.source
        // The allow side: the mount's own spelling, case aside, compared and sliced at exactly its length, so the cut always
        // falls at the mount's own boundary. Not `FilesystemFold`: a variant here fails closed, which is the safe side for an allow.
        let head = spelled.prefix(source.count)
        guard head.lowercased() == source.lowercased(), head.count == source.count, // allow-side: exact on purpose
              spelled.count == source.count || spelled.dropFirst(source.count).first == "/" else { return nil }
        let components = spelled.dropFirst(source.count).split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init).filter { $0 != "." }
        guard !components.contains("..") else { return nil }
        return components
    }

    /// The mount a file-tool call may use, or nil. Three conditions, all of them: the path is
    /// spelled under the mount (`relativeComponents`), its real path is covered by the mount
    /// (`covering` — a link from inside the spelling to outside resolves outside), and the mode fits.
    func allowedMount(toolName: String, details: String, cwd: String?) -> ContainerMount? {
        guard toolName == "write_file" || toolName == "read_file" else { return nil }
        let spelled = ToolExecutor.resolvePath(details, cwd: cwd)
        guard let real = IrisPaths.realPathForAllow(spelled), let mount = covering(real),
              relativeComponents(spelled: spelled, under: mount) != nil else { return nil }
        if toolName == "write_file", mount.readOnly { return nil }
        return mount
    }

    /// Pure (spec §3). `run_command` answers the sandbox question the caller hands in (§0.4) — the
    /// R20 check in the dispatcher is the other lock, and neither trusts the other — so a path that
    /// reaches approval unsandboxed gets `false`. The two file tools answer through `allowedMount`.
    /// Everything else is `false`.
    func allows(toolName: String, details: String, cwd: String?, sandboxed: Bool) -> Bool {
        switch toolName {
        case "run_command": return sandboxed
        case "write_file", "read_file": return allowedMount(toolName: toolName, details: details, cwd: cwd) != nil
        default: return false
        }
    }

    /// For the card: the granted directory closest to where the call wanted to go, so the person
    /// can widen the grant once rather than click every time. A path refused for a `..` is still
    /// placed, by its real path, so the card can say where the grant is.
    func nearest(to details: String, cwd: String?) -> String? {
        let real = realMounts
        guard !real.isEmpty else { return nil }
        // A relative path with no working directory has nowhere to be placed from: `realPath` would
        // place it under the *process* cwd, and the card's text must not depend on where the
        // daemon was launched. The first mount is the honest answer — it is where the grant is.
        let resolved = ToolExecutor.resolvePath(details, cwd: cwd)
        guard resolved.hasPrefix("/") else { return real[0].mount.source }
        let target = URL(fileURLWithPath: IrisPaths.realPath(resolved)).pathComponents
        func shared(_ path: String) -> Int {
            zip(URL(fileURLWithPath: path).pathComponents, target).prefix { $0 == $1 }.count
        }
        var best = real[0]
        for candidate in real.dropFirst() where shared(candidate.real) > shared(best.real) { best = candidate }
        return best.mount.source
    }
}
