import Foundation

/// #925 (dev-3, planner): where under an Iris home a `read_file` reads text that may have come from outside, for its
/// taint (`IrisEngine.taintSource`). Everything under the home is, unless it's one of the two folders whose bytes aren't
/// a conversation's (`ownerWritten`): `config/`, where an agent's write is a protected write a person decides, or a
/// workspace, which #925 counts as local by design (`workspaces/`, the doc's named miss). `profiles/` is outside
/// though protected: a bound profile's memory and staged notes live under `profiles/<id>/`, written from its turns
/// (#1517 review). Not
/// every byte in `config/` is the owner's: Iris itself writes the fetched price feed (`model-prices.json`) there (dev-2).
/// A `read_file` of `config/` is first-party, though, and never taints at all (`isFirstPartyRead`), so listing it here
/// would change nothing: that's #814's parked case (#1515 for the feed). The owner's staged compaction notes moved out
/// of `config/` to `staging/` for exactly this reason (#1514). The rest (the exchange that `iris-artifact://` names,
/// memory, profiles, staging, rules, plugins, the vcs mirrors, any folder added later)
/// is outside, so a new store can't be missed the way the exchange was. The release and dev homes both count. It
/// names the folders only to compare a path; it never reads them, which is why `LibraryHoldTripwireTests` allows it.
enum HeldOutsideText {
    /// The folders under a home whose bytes the owner wrote or approved. `rules/` isn't one: a conversation that
    /// read nothing from outside can write it unasked (`ContextHolds.heldWritePath` holds only a tainted one). A read of
    /// `rules/` (or `skills/`, `config/` or memory's three files) is first-party and never taints whatever is said here,
    /// the same #814 case as `config/` below (dev-2).
    static func ownerWritten(_ home: IrisPaths) -> [URL] { [home.configDir, home.workspacesDir] }

    static func contains(_ path: String, paths: IrisPaths = .default) -> Bool {
        let target = IrisPaths.realPath(path).lowercased()
        func under(_ dir: URL) -> Bool {
            let root = IrisPaths.realPath(dir.path).lowercased()
            return target == root || target.hasPrefix(root + "/")
        }
        for home in [paths, IrisPaths.standard, IrisPaths.release] where under(home.root) {
            return !ownerWritten(home).contains(where: under)
        }
        return false
    }
}
