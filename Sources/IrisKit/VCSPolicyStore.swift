import Foundation

/// #1435: the `vcs` tool's push and PR policy, set only from Settings. It lives in `config/`, a protected
/// directory like `library-guard.json`: `write_file` there is a protected write and a host command naming it is
/// a person's call (best effort for a path built at run time). A missing file is the defaults. One that is
/// there but doesn't decode refuses every `vcs` action that writes, since which paths were meant to be
/// protected can't be told.
final class VCSPolicyStore: @unchecked Sendable {
    static let shared = VCSPolicyStore(file: IrisPaths.default.configDir.appendingPathComponent("vcs-policy.json"))

    struct Policy: Codable, Equatable, Sendable {
        /// A changed file at one of these paths, or under one ending in `/`, refuses the PR (compared ignoring case).
        var protectedPaths: [String]

        static let defaults = Policy(protectedPaths: [
            ".github/workflows/", ".github/actions/", ".github/CODEOWNERS", "CODEOWNERS", "docs/CODEOWNERS",
            "docs/plans/", "docs/specs/", ".gitmodules",
        ])

        /// #1420: per repository (`owner/name`, compared ignoring case). Absent in older files.
        var repos: [String: RepoPolicy]? = nil

        struct RepoPolicy: Codable, Equatable, Sendable {
            /// false says only collaborators can write to the repository: its issues, pull requests and comments.
            var strangersCanWrite: Bool?
            /// The day GitHub's collaborators-only interaction limit ends (`yyyy-MM-dd`). That limit expires, so
            /// `strangersCanWrite: false` holds only strictly before this day, from midnight UTC on it.
            var collaboratorsOnlyUntil: String?
        }

        private func entry(_ repo: String) -> RepoPolicy? {
            repos?.first { $0.key.lowercased() == repo.lowercased() }?.value
        }

        /// Whether only collaborators can write to `repo` now: marked so, with a limit date still ahead. Anything
        /// else, a missing date, a past one, or one that doesn't read, is the cautious answer, no.
        func collaboratorsOnly(_ repo: String, now: Date = Date()) -> Bool {
            guard let entry = entry(repo), entry.strangersCanWrite == false,
                  let until = entry.collaboratorsOnlyUntil.flatMap(Self.day) else { return false }
            return now < until
        }

        /// Marked collaborators-only, but the limit's date has passed or is missing: the person should renew it.
        func collaboratorsOnlyLapsed(_ repo: String, now: Date = Date()) -> Bool {
            guard let entry = entry(repo), entry.strangersCanWrite == false else { return false }
            return !collaboratorsOnly(repo, now: now)
        }

        static func day(_ text: String) -> Date? {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "UTC")
            formatter.dateFormat = "yyyy-MM-dd"
            formatter.isLenient = false
            return formatter.date(from: text)
        }

        func protects(_ path: String) -> Bool {
            let p = path.lowercased()
            return protectedPaths.contains { entry in
                let e = entry.lowercased()
                return e.hasSuffix("/") ? p.hasPrefix(e) : p == e
            }
        }
    }

    enum Loaded: Equatable { case policy(Policy), unreadable }

    let file: URL
    private let lock = NSLock()

    init(file: URL) {
        self.file = file
    }

    func load() -> Loaded {
        lock.withLock {
            guard FileManager.default.fileExists(atPath: file.path) else { return .policy(.defaults) }
            guard let data = try? Data(contentsOf: file), let policy = try? JSONDecoder().decode(Policy.self, from: data) else {
                return .unreadable
            }
            return .policy(policy)
        }
    }
}

/// A hand-written file holding only `repos` (#1420's owner step) gets the default protected paths, not a decode failure
/// that refuses every `vcs` write (the planner's #1466 kit review). An explicit list, even an empty one, is kept.
extension VCSPolicyStore.Policy {
    private enum CodingKeys: String, CodingKey { case protectedPaths, repos }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        protectedPaths = try c.decodeIfPresent([String].self, forKey: .protectedPaths) ?? Self.defaults.protectedPaths
        repos = try c.decodeIfPresent([String: RepoPolicy].self, forKey: .repos)
    }
}
