import Foundation

/// #925 (dev-3, planner): where under an Iris home a `read_file` reads text that may have come from outside, for its
/// taint (`IrisEngine.taintSource`). Everything under the home is, unless it's one of the few folders whose bytes only
/// the owner writes (`ownerWritten`): an agent's write there is a protected write a person decides (`config/`,
/// `profiles/`), or it's a workspace, which #925 counts as local by design (`workspaces/`, the doc's named miss). The
/// rest (the exchange that `iris-artifact://` names, memory, rules, plugins, the vcs mirrors, any folder added later)
/// is outside, so a new store can't be missed the way the exchange was. The release and dev homes both count. It
/// names the folders only to compare a path; it never reads them, which is why `LibraryHoldTripwireTests` allows it.
enum HeldOutsideText {
    /// The folders under a home whose bytes the owner wrote or approved. `rules/` isn't one: a conversation that
    /// read nothing from outside can write it unasked (`ContextHolds.heldWritePath` holds only a tainted one).
    static func ownerWritten(_ home: IrisPaths) -> [URL] { [home.configDir, home.profilesDir, home.workspacesDir] }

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
