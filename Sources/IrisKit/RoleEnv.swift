import Foundation

/// #1847: secrets an agent profile passes to its role sessions' host commands by name (`env: [NPM_TOKEN]`). The values
/// live in one Iris Keychain item, a name-to-value map set in Settings → Models → Secrets for agent profiles, shared by every profile
/// that names them: no patterns, no per-profile values, nothing for jobs. A role command gets them on an owner turn no
/// guest or peer steered (as #1837's switches), set after #1843's strip, so a name that strip would remove still arrives.
enum RoleEnv {
    /// The Keychain item, `KeychainManager` adding the build's suffix (`.dev` in a dev build).
    static let keychainService = "iris.role-env"
    /// At most this many names in one profile.
    static let maxNames = 16
    /// What the role sandbox sets or removes itself (planner's ruling): a pass-through of one of these would undo the box,
    /// so a profile naming one doesn't read. `RoleEnvTests` pins it to what `hostSpawn` and `roleBox` actually set
    /// (`SSH_ASKPASS` is `HostVCSCommands.withoutCredentials`'s).
    static let boxNames: Set<String> = ["PATH", "HOME", "TMPDIR", "SHELL", "ZDOTDIR", "BASH_ENV", "ENV", "SSH_ASKPASS"]
    static let boxPrefixes = ["GIT_", "GH_", "IRIS_", "XDG_", "DYLD_", "LD_"]
    /// What a passed value is replaced with in a command's result.
    static func placeholder(_ name: String) -> String { "[secret \(name)]" }

    /// Why `name` can't be passed, or nil when it can.
    static func refusal(_ name: String) -> String? {
        let scalars = Array(name.unicodeScalars)
        let valid = (1...64).contains(scalars.count)
            && scalars.allSatisfy { ("A"..."Z").contains($0) || ("0"..."9").contains($0) || $0 == "_" }
            && !("0"..."9").contains(scalars[0])
        guard valid else {
            return "`\(name)` isn't an environment variable name: capital letters, digits and `_`, not starting with a digit, at most 64"
        }
        if boxNames.contains(name) || boxPrefixes.contains(where: { name.hasPrefix($0) }) {
            return "`\(name)` can't be passed: the role sandbox sets this"
        }
        return nil
    }

    /// The values of `names` found in `stored`, and the names with none.
    static func split(_ names: [String], stored: [String: String]) -> (values: [String: String], missing: [String]) {
        var values: [String: String] = [:]
        var missing: [String] = []
        for name in names where refusal(name) == nil {
            if let value = stored[name], !value.isEmpty { values[name] = value } else { missing.append(name) }
        }
        return (values, missing.sorted())
    }

    /// `output` with each passed value of `SecretScrub.minLength` or more replaced by its name, in each spelling
    /// `SecretScrub` knows (as given, percent-encoded, JSON-escaped, base64, hex), longest first. A convenience, not a
    /// boundary: the command can send the value anywhere it reaches, or transform it another way.
    static func scrubbing(_ output: String, _ values: [String: String]) -> String {
        values.filter { $0.value.count >= SecretScrub.minLength }
            .flatMap { name, value in SecretScrub.spellings(of: value).map { (spelling: $0, name: name) } }
            .sorted { $0.spelling.count > $1.spelling.count }
            .reduce(output) { $0.replacingOccurrences(of: $1.spelling, with: placeholder($1.name)) }
    }

    /// One line on a failed owner-turn command naming what its profile passes but has no value for.
    static func missingNotice(_ missing: [String]) -> String? {
        missing.isEmpty ? nil
            : "\n\n[env] not given to this command: \(missing.joined(separator: ", ")) (no value set in Settings → Models → Secrets for agent profiles)"
    }

    /// The line on a failed command of a turn the secrets aren't passed on. It names none of them (the planner's review):
    /// a guest-steered turn needn't learn which names the owner's next turn carries.
    static let notThisTurnNotice = "\n\n[env] this profile's named secrets aren't passed on this turn: only on the owner's own turns"
}
