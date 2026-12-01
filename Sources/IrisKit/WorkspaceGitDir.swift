import Foundation

/// A `.git` in a workspace is code the person's next `git` command runs: hooks, and the programs a
/// repository's config names (`core.fsmonitor`, `core.sshCommand`, `core.pager`, `alias.*` that start
/// with `!`, `core.hooksPath`). The VM sees the mount's `.git/hooks` read-only (#623), but a granted
/// job's `write_file` runs on the host, where nothing stood in front of those files (#867).
enum WorkspaceGitDir {
    static let name = ".git"

    /// Whether writing `path` lands in a `.git` anywhere under it: a `.git` component in the path as
    /// spelled or in its real path (a link into a `.git` must not hide it), in a nested repository
    /// as much as at the mount's root, and a `.git` that is a file (a worktree's gitdir pointer) as
    /// much as a directory. Case-insensitive: APFS is, so `.GIT` is the same folder.
    static func isGitPath(_ path: String, cwd: String?) -> Bool {
        let spelled = ToolExecutor.resolvePath(path, cwd: cwd)
        let real = IrisPaths.realPath(spelled)
        return [spelled, real].contains { candidate in
            candidate.split(separator: "/").contains { $0.lowercased() == name }
        } || insideGitDirByStructure(real) || completesGitDir(real)
    }

    /// What makes a folder a git dir, or makes git run something from one: a write to any of these in a folder that
    /// already has a *different* marker is a git-dir write, whatever it lacks yet. Judging only the finished shape let a
    /// config be written first and the git dir completed around it, in either order, since `write_file` makes missing
    /// parent folders (#907; dev-2's and the planner's review). The markers are the three things git needs, `HEAD`,
    /// `objects/` and `refs/`, plus `config`: with one already there, a second can't be written, so `write_file` alone
    /// never completes one. `hooks/` and `info/` are written-to only, never markers, so a `src/hooks/` folder stays plain.
    static let rootFiles: Set<String> = ["config", "head", "packed-refs"]
    static let rootFolders = ["hooks/", "info/", "objects/", "refs/"]
    private static let markerFiles = ["head", "config"]
    private static let markerFolders = ["objects", "refs"]

    /// Whether `realPath` is one of `rootFiles`, or under `rootFolders`, of an ancestor holding a marker other than the
    /// one this write would make.
    private static func completesGitDir(_ realPath: String) -> Bool {
        let fm = FileManager.default
        var dir = (realPath as NSString).deletingLastPathComponent
        while dir != "/" && !dir.isEmpty {
            // Case-insensitive, as APFS is: `CONFIG` is the file git reads as `config`.
            let rel = String(realPath.dropFirst(dir.count + 1)).lowercased()
            let top = rel.split(separator: "/").first.map(String.init) ?? rel
            if rootFiles.contains(rel) || rootFolders.contains(where: { rel.hasPrefix($0) }) {
                var isDir: ObjCBool = false
                let others = markerFiles.contains { $0 != top && fm.fileExists(atPath: dir + "/" + $0, isDirectory: &isDir) && !isDir.boolValue }
                    || markerFolders.contains { $0 != top && fm.fileExists(atPath: dir + "/" + $0, isDirectory: &isDir) && isDir.boolValue }
                if others { return true }
            }
            dir = (dir as NSString).deletingLastPathComponent
        }
        return false
    }

    /// A git dir is not always named `.git`: a bare repository (`x.git/`, or any name) and the
    /// separate dir a `.git` gitfile points at (`store/real/`) hold the same hooks and config. An
    /// ancestor of the real path that has a `HEAD` file and `objects/` and `refs/` folders is one
    /// (the shape `ParentMount` finds a bare repository by); a plain folder named `a.git` is not.
    private static func insideGitDirByStructure(_ realPath: String) -> Bool {
        let fm = FileManager.default
        var dir = (realPath as NSString).deletingLastPathComponent
        while dir != "/" && !dir.isEmpty {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: dir + "/HEAD", isDirectory: &isDir), !isDir.boolValue,
               fm.fileExists(atPath: dir + "/objects", isDirectory: &isDir), isDir.boolValue,
               fm.fileExists(atPath: dir + "/refs", isDirectory: &isDir), isDir.boolValue { return true }
            dir = (dir as NSString).deletingLastPathComponent
        }
        return false
    }
}
