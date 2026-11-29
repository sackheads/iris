import Foundation

/// #1478: `IRIS_DEV_HOME=/path` points a dev build at another home, for dry runs and GUI checks that need a clean one
/// without moving the developer's `~/.iris-dev` aside. A release build ignores it: the home holds the protected
/// `config/` and the allowlist, which no environment variable may move for the installed app.
///
/// An override home starts empty (it's never seeded on its own; `--seed-dev-home` seeds it only when run by hand), and
/// by default it shares nothing with `~/.iris-dev`: its secrets are in memory, as in tests, and its settings are a
/// volatile copy of the dev settings, so nothing it writes reaches either. `IRIS_DEV_HOME_SHARE_DEV_STATE=1` shares
/// both instead, the dev Keychain items and the dev settings domain.
enum DevHomeOverride {
    static let variable = "IRIS_DEV_HOME"
    static let shareVariable = "IRIS_DEV_HOME_SHARE_DEV_STATE"

    enum Resolution: Equatable {
        case none
        case home(URL)
        /// Set, but no use: the launch refuses, with this reason.
        case refused(String)
        /// Set on a release build, which never reads it.
        case ignoredInRelease
    }

    static func resolve(_ environment: [String: String], identity: BuildIdentity,
                        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> Resolution {
        guard let raw = environment[variable]?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return .none }
        guard identity == .dev else { return .ignoredInRelease }
        let expanded = raw == "~" ? homeDirectory.path : raw.hasPrefix("~/") ? homeDirectory.path + raw.dropFirst(1) : raw
        guard expanded.hasPrefix("/") else { return .refused("\(variable) must be an absolute path, not \(raw)") }
        let resolved = realPath(expanded)
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: resolved, isDirectory: &isDirectory), !isDirectory.boolValue {
            return .refused("\(variable) is a file, not a folder: \(raw)")
        }
        // Not inside either real home, after every symlink: an override there is the developer's own state by another name.
        for identity in [BuildIdentity.release, .dev] {
            let home = realPath(IrisPaths.home(for: identity, homeDirectory: homeDirectory).root.path)
            let a = resolved.lowercased(), b = home.lowercased()
            if a == b || a.hasPrefix(b + "/") {
                return .refused("\(variable) is inside \(identity == .release ? "~/.iris" : "~/.iris-dev") (\(raw)); use a folder outside both homes")
            }
        }
        return .home(URL(fileURLWithPath: resolved, isDirectory: true))
    }

    /// `path` with every symlink in its existing part followed; a part that doesn't exist yet is appended as written.
    static func realPath(_ path: String) -> String {
        var existing = URL(fileURLWithPath: path).standardizedFileURL
        var missing: [String] = []
        while !FileManager.default.fileExists(atPath: existing.path), existing.path != "/" {
            missing.insert(existing.lastPathComponent, at: 0)
            existing.deleteLastPathComponent()
        }
        var real = existing.resolvingSymlinksInPath()
        for part in missing { real.appendPathComponent(part) }
        return real.path
    }

    static let current = resolve(ProcessInfo.processInfo.environment, identity: .current)

    /// The override home in use, if any.
    static var active: URL? {
        if case .home(let url) = current { return url }
        return nil
    }

    /// An override home that shares nothing with `~/.iris-dev`: in-memory secrets and a volatile settings copy.
    static var isolatesState: Bool {
        active != nil && ProcessInfo.processInfo.environment[shareVariable] != "1"
    }

    /// The launch notice naming the home, or nil when there's no override.
    static var launchNotice: String? {
        guard let active else { return nil }
        return isolatesState
            ? "This dev build is using \(active.path) as its home (\(variable)). Its secrets are in memory and its settings are a throwaway copy of your dev settings, so nothing here reaches ~/.iris-dev or the dev Keychain. \(shareVariable)=1 shares them instead."
            : "This dev build is using \(active.path) as its home (\(variable)), sharing your dev settings and dev Keychain items (\(shareVariable)=1)."
    }
}
