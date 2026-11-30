import Foundation

/// #974 Task 9b (F6 / Invariant 6): the access-policy stores, `profiles/` (the `AccessProfileStore`:
/// each named `AccessProfile` and the identity-to-profile mappings) and `config/a2a-peers/` (the
/// peer keys). Both are already inside `IrisPaths.protectedWriteDirs`, so a `write_file` there is a
/// protected write; what this adds is the text side: naming them for the approval dialog, and
/// recognizing a host command that writes one, which `isProtectedWrite` (path-based, file tools
/// only) cannot see. Best effort on the text, like `WorkspaceIrisDir.commandNamesWorkspaceIris`.
/// #1115 widened it to every protected directory (`config/`, `plugins/`, `exchange/`): a shell
/// write there grants permission as a `write_file` would, and YOLO must not approve it.
enum PolicyStores {
    /// The stores' directory names, for the tests that pin them to `IrisPaths`.
    static let directoryNames = ["profiles", "a2a-peers", "config", "plugins", "exchange", "vcs", "staging"]

    /// #1115's three, and #1435's `vcs` mirrors: common words, so only spelled under the home (`.iris/config`)
    /// counts as naming one.
    private static let homeSpelledNames = ["config", "plugins", "exchange", "vcs", "staging"]

    /// What the shell would see: quotes and backslashes removed, case folded (APFS is
    /// case-insensitive).
    private static func plain(_ text: String) -> String {
        text.filter { $0 != "'" && $0 != "\"" && $0 != "\\" }.lowercased()
    }

    private static func isNameCharacter(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "_" || c == "-" || c == "." }

    /// Whether `word` appears in `text` as a whole path component: not inside `user_profiles`,
    /// `profiles-old` or `profiles.json`.
    private static func hasWord(_ word: String, in text: String) -> Bool {
        var rest = Substring(text)
        var previous: Character?
        while let range = rest.range(of: word) {
            let before = rest[..<range.lowerBound].last ?? previous
            let after = rest[range.upperBound...].first
            if !(before.map(isNameCharacter) ?? false), !(after.map(isNameCharacter) ?? false) { return true }
            previous = rest[range.lowerBound...].first
            rest = rest[range.upperBound...]
        }
        return false
    }

    /// Whether `name/` starts a path component in `text` (`config/x`, `./config/x`, `../config/x`):
    /// not the bare word, which `git config` or `--plugins` would match.
    private static func hasDirectory(_ name: String, in text: String) -> Bool {
        var rest = Substring(text)
        var previous: Character?
        while let range = rest.range(of: name + "/") {
            let before = rest[..<range.lowerBound].last ?? previous
            if !(before.map(isNameCharacter) ?? false) { return true }
            previous = rest[range.lowerBound...].first
            rest = rest[range.upperBound...]
        }
        return false
    }

    /// The store a text names, for the dialog's warning: `a2a-peers`, or `profiles` spelled under
    /// Iris's home (`~/.iris[-dev]/profiles`, `$HOME/.iris/profiles`, a `cd` into the home followed by
    /// a relative `profiles/`). nil for the same words elsewhere (`~/profiles`, `user_profiles`).
    static func named(in text: String) -> String? {
        let plain = plain(text)
        if plain.contains("a2a-peers") { return "config/a2a-peers/" }
        if plain.contains(".iris"), hasWord("profiles", in: plain) { return "profiles/" }
        for name in homeSpelledNames {
            for home in [".iris/", ".iris-dev/"] {
                var rest = Substring(plain)
                while let range = rest.range(of: home + name) {
                    if !(rest[range.upperBound...].first.map(isNameCharacter) ?? false) { return name + "/" }
                    rest = rest[range.upperBound...]
                }
            }
        }
        return nil
    }

    /// Whether a host command names a store by any spelling: the text forms above, the absolute path
    /// of either home's store (and its real path), or a command run from inside a store directory.
    static func commandNamesStore(_ command: String, paths: IrisPaths, release: IrisPaths, workspace: String?) -> Bool {
        if named(in: command) != nil { return true }
        if commandNamesFirstParty(command, paths: paths, release: release, workspace: workspace) { return true }
        let plainCommand = plain(command)
        // #1478: with an IRIS_DEV_HOME override, ~/.iris-dev's stores count too (`overriddenDevHome`).
        let dirs = ([paths, release] + [IrisPaths.overriddenDevHome].compactMap { $0 })
            .flatMap { [$0.profilesDir, $0.a2aPeersDir] + $0.protectedWriteDirs }
        for dir in dirs {
            for spelled in Set([dir.path, IrisPaths.realPath(dir.path)]) {
                let lowered = spelled.lowercased()
                var rest = Substring(plainCommand)
                while let range = rest.range(of: lowered) {
                    if !(rest[range.upperBound...].first.map(isNameCharacter) ?? false) { return true }
                    rest = rest[range.upperBound...]
                }
            }
        }
        if let workspace {
            let here = plain(IrisPaths.realPath(workspace))
            for dir in dirs {
                for spelled in Set([dir.path, IrisPaths.realPath(dir.path)]) {
                    let lowered = spelled.lowercased()
                    if here == lowered || here.hasPrefix(lowered + "/") { return true }
                }
            }
            // A command run from the Iris home or anywhere under it (its `config/` too) can name a
            // store by a bare component, `profiles/y` or `../profiles/y`, with no `.iris` in its text
            // and the workspace a PARENT of the store, not inside it (dev-2's review of #1221).
            for root in [paths, release] {
                for spelled in Set([root.root.path, IrisPaths.realPath(root.root.path)]) {
                    let lowered = spelled.lowercased()
                    guard here == lowered || here.hasPrefix(lowered + "/") else { continue }
                    if ["profiles", "a2a-peers"].contains(where: { hasWord($0, in: plainCommand) }) { return true }
                    if homeSpelledNames.contains(where: { hasDirectory($0, in: plainCommand) }) { return true }
                }
            }
        }
        return false
    }

    // MARK: - #814 A: what every conversation reads as Iris's own

    /// The files `IrisEngine.isFirstPartyRead` returns unguarded, relative to a home (less `config/`, a store above).
    /// Every model-tool route to them is held on a tainted turn (#813), but a shell write ran unasked under YOLO or an
    /// allow rule. Only these: `memory/library/`, `memory/artifacts/` and the fact stores aren't read first-party, and a
    /// second brain writes them all day (#814).
    static let firstPartyFiles = ["memory/soul.md", "memory/user.md", "memory/memory.md"]
    static let firstPartyDirectories = ["memory/skills", "rules"]
    /// What holds them: removing, moving or copying over one of these writes them all.
    static let firstPartyAncestors = ["", "memory"]

    /// The first-party path a text names, for the dialog's warning; nil when it names none. The same match as the gate,
    /// against this build's homes, so whatever asks says why (dev-3's review).
    static func firstPartyNamed(in text: String) -> String? {
        let homes = [IrisPaths.default, IrisPaths.release] + [IrisPaths.overriddenDevHome].compactMap { $0 }
        return firstPartyMatch(text, roots: roots(of: homes), base: nil)
    }

    /// Whether a host command names a first-party path by any spelling: under `.iris/` or `.iris-dev/`, by a home's
    /// absolute or real path, or relative to a workspace inside a home. Best effort, like the stores above: a path
    /// built at run time (`$(…)`, a variable, or a `cd` inside the command) is not seen; a glob or brace in a folder
    /// that holds one of them counts as naming it.
    static func commandNamesFirstParty(_ command: String, paths: IrisPaths, release: IrisPaths, workspace: String?) -> Bool {
        let roots = roots(of: [paths, release] + [IrisPaths.overriddenDevHome].compactMap { $0 })
        let base = workspace.flatMap { homeRelative(plain(IrisPaths.realPath($0)), roots: roots) }
        // Run from inside a first-party folder, any write is to it.
        if let base, firstPartyDirectories.contains(where: { base == $0 || base.hasPrefix($0 + "/") }) { return true }
        return firstPartyMatch(command, roots: roots, base: base) != nil
    }

    private static func roots(of homes: [IrisPaths]) -> [String] {
        Array(Set(homes.flatMap { [$0.root.path, IrisPaths.realPath($0.root.path)] }.map { $0.lowercased() }))
    }

    /// The first-party path `command` writes, named for the dialog, or nil. `base` is the workspace's path in a home.
    private static func firstPartyMatch(_ command: String, roots: [String], base: String?) -> String? {
        // A pipeline is one unit, so `echo ~/.iris/memory | xargs rm -rf` is seen whole.
        for segment in plain(command).split(whereSeparator: { ";&()`\n".contains($0) }) {
            let words = tokens(String(segment))
            // A folder that holds them counts only where a command that replaces, unpacks into or removes a folder runs in
            // the pipeline (`rm -rf ~/.iris/memory`, `tar -x -C ~/.iris`, `sudo mv x ~/.iris`, `… | xargs rm -rf`): `cd
            // ~/.iris`, a read of the folder, or `grep tar` doesn't write it (dev-1's and dev-3's reviews).
            let replaces = segment.split(separator: "|").contains { stage in
                commandWords(of: stage).contains { ancestorWriters.contains(String($0.split(separator: "/").last ?? "")) }
            }
            for token in words {
                if let rel = homeRelative(token, roots: roots), let hit = firstPartyHit(rel), !hit.isAncestor || replaces { return hit.path }
                // A relative path from a workspace in a home: `memory/SOUL.md` from the home, `SOUL.md` from `memory/`. A
                // bare word naming a folder (`rules`, `memory`) is that folder only as a `replaces` operand: from a home
                // pinned as a second brain's workspace, `echo my rules > memory/library/n.md` writes a note.
                if let base, !token.hasPrefix("/"), !token.hasPrefix("~"), !token.hasPrefix("$"),
                   let rel = normalized(base.isEmpty ? token : base + "/" + token), let hit = firstPartyHit(rel) {
                    let bareFolder = !token.contains("/") && (hit.isAncestor || !firstPartyFiles.contains(hit.path))
                    if bareFolder ? replaces : (!hit.isAncestor || replaces) { return hit.path }
                }
            }
        }
        return nil
    }

    /// The commands that replace, unpack into or remove a whole folder they're given.
    private static let ancestorWriters: Set<String> = ["rm", "mv", "cp", "rsync", "ditto", "ln", "tar", "bsdtar", "unzip", "find"]

    /// The words of a pipeline stage that may be the program it runs: its first word, or, when that's a wrapper (`sudo`,
    /// `env`, `xargs`, …), every word after it, since an option's argument (`sudo -u bob rm`, `xargs -I{} rm`) can't be
    /// told from the program by text (dev-3's review). A wrapped read that names a writer's name asks: rare, and safe.
    private static func commandWords(of stage: Substring) -> [String] {
        // A leading `NAME=value` sets the program's environment; it isn't the program (`FOO=1 rm …`, dev-3).
        let words = stage.split(whereSeparator: \.isWhitespace).drop { $0.contains("=") && !$0.hasPrefix("-") }
            .map { String($0.split(separator: "/").last ?? "") }
        guard let first = words.first else { return [] }
        return wrappers.contains(first) ? words : [first]
    }

    private static let wrappers: Set<String> = ["sudo", "env", "command", "xargs", "nohup", "time", "nice", "exec", "doas",
                                                "timeout", "caffeinate", "stdbuf", "arch"]

    /// A command's words: split on whitespace and redirections, and on `=` (`of=path`).
    private static func tokens(_ text: String) -> [String] {
        text.split { $0.isWhitespace || "<>=".contains($0) }.map(String.init)
    }

    /// `token`'s path inside an Iris home, normalized (`""` for the home itself), or nil when it isn't in one.
    private static func homeRelative(_ token: String, roots: [String]) -> String? {
        for root in roots where token == root || token.hasPrefix(root + "/") {
            return normalized(String(token.dropFirst(root.count)))
        }
        for home in [".iris", ".iris-dev"] {
            var rest = Substring(token)
            while let range = rest.range(of: home) {
                let before = range.lowerBound == token.startIndex ? nil : token[token.index(before: range.lowerBound)]
                let after = rest[range.upperBound...]
                if before == nil || before == "/", after.isEmpty || after.hasPrefix("/") { return normalized(String(after)) }
                rest = rest[range.upperBound...]
            }
        }
        return nil
    }

    /// Without `.` and empty components, `..` applied; nil when `..` climbs out of the start.
    private static func normalized(_ path: String) -> String? {
        var parts: [Substring] = []
        for part in path.split(separator: "/") where part != "." {
            if part == ".." { if parts.popLast() == nil { return nil } } else { parts.append(part) }
        }
        return parts.joined(separator: "/")
    }

    /// The first-party path `rel` writes, if any: one of the five or under one, an ancestor, or a glob in a component
    /// that one of the five or an ancestor sits in (`memory/*.md`, `.iris/*`).
    private static func firstPartyHit(_ rel: String) -> (path: String, isAncestor: Bool)? {
        if let file = firstPartyFiles.first(where: { rel == $0 }) { return (file, false) }
        if let dir = firstPartyDirectories.first(where: { rel == $0 || rel.hasPrefix($0 + "/") }) { return (dir + "/", false) }
        if firstPartyAncestors.contains(rel) { return (rel.isEmpty ? "Iris's folder" : rel + "/", true) }
        let parts = rel.split(separator: "/", omittingEmptySubsequences: false)
        if let glob = parts.firstIndex(where: { $0.contains(where: { "*?[{".contains($0) }) }),
           firstPartyAncestors.contains(parts[..<glob].joined(separator: "/")) {
            return (rel, false)
        }
        return nil
    }
}
