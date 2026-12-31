import CryptoKit
import Foundation

/// What a git read in a workspace repository last ran on with the owner's approval (planner's ruling (a)): a fingerprint of
/// every file in its git dir that can make a read run a program, and of the git dir itself. While a repository a sandbox
/// can reach still matches it, a Vibecop-approved read there runs without asking (`GitRead.ownRepository`); anything that
/// changed them, a VM, `delegate_external`'s child or an edit of the owner's own, makes the next one ask again. Taken only
/// from the owner's own approval, never from a silent run, and kept under Iris's home, which no role box or VM can write.
final class GitReadBaselines: @unchecked Sendable {
    static let shared = GitReadBaselines(file: file(in: .default))

    /// Where `paths`' home keeps them.
    static func file(in paths: IrisPaths) -> URL { paths.configDir.appendingPathComponent("git-read-baselines.json") }

    let file: URL
    private let lock = NSLock()

    init(file: URL) { self.file = file }

    /// The files a read can be made to run a program through, relative to a git dir: the config git reads, the pointers
    /// that say which git dir is which, and the attributes and hooks folders, whole.
    static let files = ["config", "config.worktree", "commondir", "gitdir"]
    static let folders = ["info", "hooks"]

    /// `repo`'s fingerprint, or nil when there's nothing safe to fingerprint: a file that can't be read, a symlink anywhere
    /// in what's covered (it could point at a folder a sandbox writes), or a config `GitConfigFile` can't parse or that isn't
    /// `trustable`. Nil means the read asks, each time.
    static func fingerprint(_ repo: GitRead.Repository) -> String? {
        var hasher = SHA256()
        let fm = FileManager.default
        func add(_ text: String) { hasher.update(data: Data((text + "\u{0}").utf8)) }
        for dir in Set([repo.gitDir, repo.commonDir]).sorted() {
            var info = stat()
            guard lstat(dir, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
            add("dir \(dir) \(info.st_dev) \(info.st_ino)")
            var covered: [String] = []
            for name in files { covered.append(name) }
            for folder in folders {
                let root = (dir as NSString).appendingPathComponent(folder)
                guard lstat(root, &info) == 0 else { continue }
                guard info.st_mode & S_IFMT == S_IFDIR, let walk = fm.enumerator(atPath: root) else { return nil }
                covered.append(folder)
                while let next = walk.nextObject() as? String { covered.append(folder + "/" + next) }
            }
            for relative in covered.sorted() {
                let path = (dir as NSString).appendingPathComponent(relative)
                guard lstat(path, &info) == 0 else {
                    guard errno == ENOENT else { return nil }
                    add("absent \(relative)")
                    continue
                }
                switch info.st_mode & S_IFMT {
                case S_IFDIR: add("folder \(relative)")
                case S_IFREG:
                    guard let data = fm.contents(atPath: path) else { return nil }
                    if relative == "config" || relative == "config.worktree" {
                        guard let entries = GitConfigFile.parse(data), trustable(entries, config: path, repo: repo) else { return nil }
                    }
                    add("file \(relative) \(info.st_mode & 0o7777)")
                    hasher.update(data: data)
                default: return nil
                }
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Whether a config can be vouched for by one approved read: it names no program of the repository's choosing that a
    /// silent read could run (a filter driver, which `git status` and `git diff` run even with GitRead's flags: dev-3's
    /// #1960 review, probed on git 2.54; a textconv, a diff or merge driver, a tool) and nothing Iris can't override (an
    /// include, a worktree outside, `core.bare`), as `WorkspaceGit.classify` reads them, git-lfs's exact values allowed.
    /// An alias is let through: GitRead runs built-in subcommands only, which no alias can replace.
    private static func trustable(_ entries: [GitConfigFile.Entry], config: String, repo: GitRead.Repository) -> Bool {
        let classified = WorkspaceGit.classify(entries, config: config, source: repo.workTree ?? repo.gitDir)
        return classified.unsafe.isEmpty && classified.found.allSatisfy { $0.hasPrefix("alias.") }
    }

    /// Records `repo` as it is now, on the owner's approval of a read in it. False when it can't be fingerprinted.
    @discardableResult
    func record(_ repo: GitRead.Repository) -> Bool {
        guard let print = Self.fingerprint(repo) else { return false }
        return lock.withLock {
            var all = load()
            all[repo.gitDir] = print
            return save(all)
        }
    }

    /// Whether `repo` is as the owner's last approved read in it found it.
    func matches(_ repo: GitRead.Repository) -> Bool {
        guard let stored = lock.withLock({ load()[repo.gitDir] }) else { return false }
        return Self.fingerprint(repo) == stored
    }

    private func load() -> [String: String] {
        guard let data = try? Data(contentsOf: file),
              let all = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return all
    }

    private func save(_ all: [String: String]) -> Bool {
        guard let data = try? JSONEncoder().encode(all) else { return false }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        return (try? data.write(to: file, options: .atomic)) != nil
    }
}
