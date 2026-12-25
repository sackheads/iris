import Foundation

/// The one spelling of a watched directory (#187 deliverable 4, spec §1).
///
/// A watch root is stored canonical and matched by lexical prefix against event paths that have
/// been through `IrisPaths.canonicalPath` (R-D4-5) — the same helper this uses, so the two sides
/// agree by construction, a delete event included (its gone leaf resolves through its parent).
/// That only works if the root itself has been resolved once, up front — `/tmp/notes` and
/// `/private/tmp/notes` are the same directory, and a watch stored under the first spelling
/// silently matches nothing when FSEvents reports the second.
enum WatchRoot {
    /// `raw` with `~` expanded, `..` resolved, symlinks resolved and the result standardised —
    /// or `nil` when nothing exists at that path.
    ///
    /// `nil` rather than a best effort, because every caller has to make its own decision about a
    /// root that is not there: the tool refuses it, the migration leaves the row as it found it,
    /// and the launch check pauses the job. Guessing a canonical form for a path nobody can stat
    /// would hide all three.
    ///
    /// `..` is resolved *through the file system*, not lexically: `standardizedFileURL` — measured,
    /// 2026-09-22 — follows a symlink before removing the `..` above it, so `/tmp/link/../notes`
    /// lands beside what `link` points at, not beside `link`. (`URL.standardized` is the lexical
    /// one; this is not it.) `IrisPaths.canonicalPath` resolves the same way and the two must
    /// agree, so this is consistency rather than a choice — but a caller that refuses roots should
    /// know that a `..` in an argument can walk out of the directory it appears to be in.
    ///
    /// Firmlinks too: `resolvingSymlinksInPath` maps `/System/Volumes/Data/<x>` back to `/<x>`
    /// (measured 2026-09-22), and that is the only reason the firmlinked spelling of `~/.iris`
    /// meets the refusals at all. `realpath(3)` returns the firmlink spelling unchanged, so do not
    /// swap it in; `WatchRootTests` pins the behaviour.
    ///
    /// - Parameter fileExists: the existence check, injectable so a test can decide the answer
    ///   without a directory on disk.
    static func canonical(_ raw: String,
                          fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) })
    -> String? {
        // `IrisEngine.expandTilde`, not `expandingTildeInPath`: Foundation's truncates to PATH_MAX
        // and returns a plausible path (#275), and a watch on a truncated root would be a watch on
        // a directory other than the one named. What refuses an over-long root is that no such
        // directory can exist, and that has to be asked of the full path.
        let expanded = IrisEngine.expandTilde(raw)
        let standardized = URL(fileURLWithPath: expanded).standardizedFileURL
        guard fileExists(standardized.path) else { return nil }
        return standardized.resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// The directories a watch on which would be a watch on the machine (spec §5). Compared by
    /// canonical form, so `/var` here also turns down `/private/var`; the home directory and any
    /// mount point are refused too, by `refusal(for:paths:home:isVolume:)`. Only the root itself is
    /// too broad — a folder *under* `/private` or `/Users` is exactly what a watch is for.
    /// `/Volumes` is here because FSEvents does not cross mount points, so a watch on it would be
    /// a watch on nothing — "name a specific folder" is still the answer.
    static let tooBroad = ["/", "/System", "/Library", "/usr", "/private", "/var", "/etc", "/bin", "/sbin", "/Volumes"]

    static let tooBroadRefusal = "that is too broad to watch; name a specific folder"

    /// Iris's whole directory, not only `config` and `plugins`: `update_memory`, `save_fact` and
    /// `update_soul` write under `~/.iris/memory` through their own managers, where the self-write
    /// filter (spec §4) cannot see them, so a watch anywhere over that tree would fire on the run's
    /// own notes and the run would write more of them.
    static var protectedRefusal: String {
        IrisPaths.standard.agentFacing("that path is or contains Iris's own directory (~/.iris); a watch there would react to itself")
    }

    /// Worded for the *other* home: in a dev process the installed app's `~/.iris` is protected
    /// too (`breadthProblem`'s `.protectedRelease`), but it is not this build's own directory and
    /// a watch there would not react to this process's writes — so neither "Iris's own" nor
    /// "would react to itself" is true of it. Always literally `~/.iris`: `IrisPaths.release` is
    /// that path by definition, whichever build is asking, so there is nothing to rewrite.
    static let protectedReleaseRefusal =
        "that path is or contains the installed Iris app's directory (~/.iris)"

    /// #1478: under an `IRIS_DEV_HOME` override, the dev builds' usual home is protected like the release one.
    static let protectedDevHomeRefusal =
        "that path is or contains the dev builds' usual home (~/.iris-dev), which this dev build, on another home, may not use"

    /// Why `canonical` may not be watched, or nil when it may. Checked in the order a reader would
    /// want the answer: a root that is too broad is told so even when it also contains Iris's
    /// directory (the home directory does), because "name a specific folder" is the fix for both.
    ///
    /// Both sides go through `IrisPaths.canonicalPath` and are compared case-insensitively — the
    /// same rule as `IrisPaths.isUnderProtectedWriteDir`, and for the same reason: the default
    /// volume is case-insensitive and `/var` is a symlink. Unlike that check, this one refuses in
    /// both directions — a root that *contains* Iris's directory sees every write into it — which is
    /// why it is not written as a call to it.
    ///
    /// A volume root is too broad whichever way it is spelled. Two rules, because neither alone is
    /// enough: a mount point is what the file system says it is (`isVolume`), which is the only
    /// rule that catches `/System/Volumes/Data` — the data volume on every supported macOS, left
    /// unchanged by symlink resolution and the real container of `~/.iris` (R-D4-13) — and any
    /// SMB share or DMG mounted somewhere unexpected; the lexical `/Volumes/<name>` rule stays for
    /// a volume that is not mounted right now, which cannot be stat'ed and should still not be
    /// registered as a watch waiting for the day it is.
    ///
    /// The two ways a root can be too much to hand over: `tooBroad` (a system root, a volume,
    /// the home directory) or `protectedIris` (`~/.iris`, in either direction). One kind, shared
    /// by every caller that has its own sentences for the same rule — a watch refuses in its
    /// words (`refusal`), a job grant in its own (`JobGrant.resolve`) — so the rule itself is
    /// never copied.
    /// `protectedDevHome`: `~/.iris-dev` when this process's home is an `IRIS_DEV_HOME` override (#1478).
    enum BreadthProblem { case tooBroad, protectedIris, protectedRelease, protectedDevHome }

    /// The breadth problem `canonical` has, if any. Checked in the order a reader would want the
    /// answer: a root that is too broad is reported so even when it also contains Iris's
    /// directory (the home directory does), because "name a specific folder" is the fix for both.
    ///
    /// Both sides go through `IrisPaths.canonicalPath` and are compared case-insensitively — the
    /// same rule as `IrisPaths.isUnderProtectedWriteDir`, and for the same reason: the default
    /// volume is case-insensitive and `/var` is a symlink. Unlike that check, this one flags in
    /// both directions — a root that *contains* Iris's directory sees every write into it — which
    /// is why it is not written as a call to it.
    ///
    /// A volume root is too broad whichever way it is spelled. Two rules, because neither alone is
    /// enough: a mount point is what the file system says it is (`isVolume`), which is the only
    /// rule that catches `/System/Volumes/Data` — the data volume on every supported macOS, left
    /// unchanged by symlink resolution and the real container of `~/.iris` (R-D4-13) — and any
    /// SMB share or DMG mounted somewhere unexpected; the lexical `/Volumes/<name>` rule stays for
    /// a volume that is not mounted right now, which cannot be stat'ed and should still not be
    /// registered as a watch waiting for the day it is.
    ///
    /// - Parameters:
    ///   - paths: where Iris's own directory is; injected so a test can refuse a temp root.
    ///   - home: the user's home directory, injected for the same reason.
    ///   - isVolume: whether a canonical path is a mount point; injected so a test can make a temp
    ///     directory one without mounting anything. The default asks the file system. A throw is a
    ///     root we cannot ask about, and a root we cannot ask about is not one we watch: it is
    ///     reported as too broad rather than let through.
    ///   - identity, release: in a dev process the installed app's home is Iris's own directory
    ///     too — a watch there reacts to the release app's writes, and a job mounting it hands the
    ///     release home to a dev run. Injected so a test decides it without the real `~/.iris`.
    static func breadthProblem(for canonical: String, paths: IrisPaths, home: String,
                               isVolume: (String) throws -> Bool = { try isMountPoint($0) },
                               identity: BuildIdentity = .current,
                               release: IrisPaths = .release,
                               devHome: IrisPaths? = IrisPaths.overriddenDevHome) -> BreadthProblem? {
        // The string comparisons are case-insensitive; the file system is asked with the spelling
        // the path actually has, because on a case-sensitive volume the lower-cased spelling is a
        // path that does not exist and the question would fail for the wrong reason.
        let canonicalRoot = IrisPaths.canonicalPath(canonical)
        let root = FilesystemFold.fold(canonicalRoot)
        let broad = (tooBroad + [home]).map { FilesystemFold.fold(IrisPaths.canonicalPath($0)) }
        if broad.contains(root) { return .tooBroad }
        let components = URL(fileURLWithPath: root).pathComponents
        if components.count == 3, components[1] == "volumes" { return .tooBroad }
        if (try? isVolume(canonicalRoot)) ?? true { return .tooBroad }
        let iris = FilesystemFold.fold(IrisPaths.canonicalPath(paths.root.path))
        if root == iris || root.hasPrefix(iris + "/") || iris.hasPrefix(root + "/") {
            return .protectedIris
        }
        if identity == .dev {
            let releaseIris = FilesystemFold.fold(IrisPaths.canonicalPath(release.root.path))
            if root == releaseIris || root.hasPrefix(releaseIris + "/") || releaseIris.hasPrefix(root + "/") {
                return .protectedRelease
            }
            if let devHome {
                let devIris = FilesystemFold.fold(IrisPaths.canonicalPath(devHome.root.path))
                if root == devIris || root.hasPrefix(devIris + "/") || devIris.hasPrefix(root + "/") {
                    return .protectedDevHome
                }
            }
        }
        return nil
    }

    /// Why `canonical` may not be watched, or nil when it may. `breadthProblem`'s rule, worded for
    /// a watch; the parameters are `breadthProblem`'s.
    static func refusal(for canonical: String, paths: IrisPaths, home: String,
                        isVolume: (String) throws -> Bool = { try isMountPoint($0) },
                        identity: BuildIdentity = .current, release: IrisPaths = .release,
                        devHome: IrisPaths? = IrisPaths.overriddenDevHome) -> String? {
        switch breadthProblem(for: canonical, paths: paths, home: home, isVolume: isVolume,
                              identity: identity, release: release, devHome: devHome) {
        case .tooBroad: return tooBroadRefusal
        case .protectedIris: return protectedRefusal
        case .protectedRelease: return protectedReleaseRefusal
        case .protectedDevHome: return protectedDevHomeRefusal
        case nil: return nil
        }
    }

    /// What the file system says: `true` for `/`, `/System/Volumes/Data`, anything under `/Volumes`
    /// that is mounted, and any other mount point; `false` for a path that is not there (the
    /// lexical rule in `refusal` speaks for those). A path that is there but will not answer
    /// throws, so the caller can fail closed instead of taking silence for "not a mount".
    static func isMountPoint(_ path: String) throws -> Bool {
        guard FileManager.default.fileExists(atPath: path) else { return false }
        return try URL(fileURLWithPath: path).resourceValues(forKeys: [.isVolumeKey]).isVolume ?? false
    }
}
