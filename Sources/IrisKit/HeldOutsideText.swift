import Foundation

/// #925 (dev-3): the stores where Iris keeps other people's text: the artifacts and the library (what `artifact://`
/// names) and plugin files. A `read_file` of one, by its real path, is outside input (`IrisEngine.taintSource`). A
/// workspace under the home stays `.local`, like any workspace. It names the folders only to compare a path; it never
/// reads them, which is why `LibraryHoldTripwireTests` allows this file.
enum HeldOutsideText {
    static func contains(_ path: String, paths: IrisPaths = .default) -> Bool {
        let target = IrisPaths.realPath(path).lowercased()
        return [paths.artifactsDir, paths.libraryDir, paths.pluginsDir].contains { dir in
            let root = IrisPaths.realPath(dir.path).lowercased()
            return target == root || target.hasPrefix(root + "/")
        }
    }
}
