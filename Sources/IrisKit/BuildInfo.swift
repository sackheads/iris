import Foundation

/// #1894: the build hosting a session, told to it in one system-prompt line, so it needn't run a command (which a role
/// session may not have, and which taints a clean one) to learn whether it's behind `main`. Read once per process:
/// none of it changes while Iris runs.
enum BuildInfo {
    /// The Info.plist key `scripts/build-app.sh` and `scripts/release.sh` stamp with the short commit, `-dirty` when a
    /// tracked file differed from it (`git_commit_stamp` in `scripts/lib.sh`).
    static let commitKey = "IrisGitCommit"

    static let line = line(info: Bundle.main.infoDictionary, isApp: Bundle.main.bundleURL.pathExtension == "app", identity: .current)

    /// `Iris 0.2.0 (2856), release, commit 1a2b3c4d`. A bare `swift run` or test binary has no app bundle, so no version
    /// or commit to read.
    static func line(info: [String: Any]?, isApp: Bool, identity: BuildIdentity) -> String {
        let flavor = identity == .release ? "release" : "dev"
        guard isApp, let info else { return "Iris \(flavor), unbundled, commit unknown" }
        func field(_ key: String) -> String? { (info[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        return "Iris \(field("CFBundleShortVersionString") ?? "?") (\(field("CFBundleVersion") ?? "?")), \(flavor), commit \(field(commitKey) ?? "unknown")"
    }

    /// The system prompt's line: one, and the same for the whole process, so the cached prefix doesn't move.
    static func promptLine(_ line: String = line) -> String { "This session runs in \(line)." }
}
