import Foundation

/// #1847: secrets an agent profile passes to its role sessions' host commands by name (`env: [NPM_TOKEN]`). The values
/// live in one Iris Keychain item, a name-to-value map set in Settings → Models → Agent profiles, shared by every profile
/// that names them: no patterns, no per-profile values, nothing for jobs. A role command gets them on an owner turn no
/// guest or peer steered (as #1837's switches), set after #1843's strip, so a name that strip would remove still arrives.
enum RoleEnv {
    /// The Keychain item, `KeychainManager` adding the build's suffix (`.dev` in a dev build).
    static let keychainService = "iris.role-env"
    /// At most this many names in one profile.
    static let maxNames = 16
    /// What the role sandbox sets or removes itself (planner's ruling): a pass-through of one of these would undo the box,
    /// so a profile naming one doesn't read. `RoleEnvTests` pins it to what `roleBox` actually sets.
    static let boxNames: Set<String> = ["PATH", "HOME", "TMPDIR", "SHELL", "ZDOTDIR", "BASH_ENV", "ENV"]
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

    /// `output` with each passed value of `SecretScrub.minLength` or more replaced by its name, longest first. A convenience,
    /// not a boundary: the command can send the value anywhere it reaches, or print it transformed.
    static func scrubbing(_ output: String, _ values: [String: String]) -> String {
        values.filter { $0.value.count >= SecretScrub.minLength }
            .sorted { $0.value.count > $1.value.count }
            .reduce(output) { $0.replacingOccurrences(of: $1.value, with: placeholder($1.key)) }
    }

    /// One line on a failed command for names its profile passes that it didn't get: no value set, or not on this turn.
    static func notGivenNotice(missing: [String], notThisTurn: [String]) -> String? {
        var parts: [String] = []
        if !missing.isEmpty {
            parts.append("\(missing.joined(separator: ", ")) (no value set in Settings → Models → Agent profiles)")
        }
        if !notThisTurn.isEmpty {
            parts.append("\(notThisTurn.joined(separator: ", ")) (passed only on the owner's own turns)")
        }
        return parts.isEmpty ? nil : "\n\n[env] not given to this command: " + parts.joined(separator: "; ")
    }
}
