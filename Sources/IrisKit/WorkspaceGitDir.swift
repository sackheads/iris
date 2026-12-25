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
            candidate.split(separator: "/").contains { FilesystemFold.fold($0) == name }
        } || insideGitDirByStructure(real) || completesGitDir(real)
    }

    /// What makes a folder a git dir: `HEAD`, plus `objects/` and `refs/` or a `commondir` file (a linked worktree's
    /// git dir, whose config and hooks come from the dir it names). Writing one of these counts as a git-dir write
    /// when the folder already holds another, or a `config`; writing anything else git reads there counts when it
    /// holds one. So `write_file` alone, which makes missing parent folders, can't build a git dir around a planted
    /// config in any order (#907; dev-2's, dev-3's and the planner's reviews), and a lone `config` beside a
    /// `src/hooks/` folder stays plain.
    private static let coreFiles = ["head", "commondir"]
    private static let coreFolders = ["objects", "refs"]
    /// What git reads from a git dir that isn't itself core: its config (`config.worktree` when the common repo turns
    /// worktree config on), the worktree pointer, packed refs, hooks and `info/`.
    static let rootFiles: Set<String> = ["config", "config.worktree", "gitdir", "packed-refs"]
    static let rootFolders = ["hooks/", "info/"]

    /// Whether writing `realPath` adds to a folder that is, or with this write could become, a git dir.
    private static func completesGitDir(_ realPath: String) -> Bool {
        let fm = FileManager.default
        func has(_ dir: String, file name: String) -> Bool {
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: dir + "/" + name, isDirectory: &isDir) && !isDir.boolValue
        }
        func has(_ dir: String, folder name: String) -> Bool {
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: dir + "/" + name, isDirectory: &isDir) && isDir.boolValue
        }
        var dir = (realPath as NSString).deletingLastPathComponent
        while dir != "/" && !dir.isEmpty {
            // Case-insensitive, as APFS is: `CONFIG` is the file git reads as `config`.
            let rel = FilesystemFold.fold(String(realPath.dropFirst(dir.count + 1)))
            let top = rel.split(separator: "/").first.map(String.init) ?? rel
            let isCore = coreFiles.contains(rel) || coreFolders.contains { rel.hasPrefix($0 + "/") }
            // `$0 != top`: a write's own marker doesn't count against it, so a second file into an `objects/` that is the
            // folder's only marker stays allowed. That's safe: a git dir needs a *different* core element too, and
            // writing one of those is what's refused (dev-3).
            let otherCore = coreFiles.contains { $0 != top && has(dir, file: $0) }
                || coreFolders.contains { $0 != top && has(dir, folder: $0) }
            if isCore, otherCore || has(dir, file: "config") { return true }
            if !isCore, rootFiles.contains(rel) || rootFolders.contains(where: { rel.hasPrefix($0) }), otherCore { return true }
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
