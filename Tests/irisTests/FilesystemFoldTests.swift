import Testing
import Foundation
@testable import IrisKit

/// A host command's paths and program names are matched against Iris's denylists the way the filesystem compares
/// names (`FilesystemFold`). Every spelling here is built in code: the scalars that fold onto ASCII are derived from the
/// fold itself, and ASCII case variants from the names, so no test lists a character.
@Suite("Denylists compare paths and program names the way the filesystem folds them")
struct FilesystemFoldTests {
    /// Every non-ASCII scalar whose folding yields ASCII, with what it folds to.
    static let derived: [(scalar: Unicode.Scalar, folded: String)] = (UInt32(0x80)...UInt32(0x10FFFF)).compactMap { value in
        guard let scalar = Unicode.Scalar(value), FilesystemFold.foldsOntoASCII(scalar) else { return nil }
        return (scalar, FilesystemFold.fold(String(scalar)))
    }

    /// The spellings of `text` that put one derived scalar in place of what it folds to, or an ASCII letter in the
    /// other case, at each place it fits.
    static func variants(of text: String) -> [String] {
        var out: [String] = []
        let lower = text.lowercased()
        for (scalar, folded) in derived where !folded.isEmpty {
            var from = lower.startIndex
            while let range = lower.range(of: folded, range: from..<lower.endIndex) {
                var spelled = text
                spelled.replaceSubrange(range, with: String(scalar))
                out.append(spelled)
                from = range.upperBound
            }
        }
        for (i, c) in text.enumerated() where c.isASCII && c.isLetter {
            var chars = Array(text)
            chars[i] = Character(c.isUppercase ? c.lowercased() : c.uppercased())
            out.append(String(chars))
        }
        return out
    }

    @Test("the derived set isn't empty, and the fold leaves plain ASCII and a different non-ASCII name as they are")
    func foldBasics() {
        #expect(!Self.derived.isEmpty, "the fold maps some non-ASCII scalars onto ASCII")
        #expect(FilesystemFold.fold("Config/Plugins") == "config/plugins")
        let different = "caf\u{E9}"
        #expect(FilesystemFold.fold(different) != FilesystemFold.fold("cafe"), "an accent is a different name")
    }

    private func manager() throws -> (PermissionManager, IrisPaths, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("iris-fold-\(UUID().uuidString)")
        let paths = IrisPaths(root: root.appendingPathComponent(".iris"))
        return (PermissionManager(paths: paths), paths, root)
    }

    @Test("every folded spelling of every protected store's path is a store write, through the text check a host command meets")
    func protectedStores() throws {
        let (permissions, paths, root) = try manager(); defer { try? FileManager.default.removeItem(at: root) }
        let targets = [paths.configDir, paths.pluginsDir, paths.profilesDir, paths.exchangeDir].map(\.path)
            + ["memory/SOUL.md", "memory/USER.md", "memory/memory.md", "memory/skills/s.md", "rules/r.md", "config/a2a-peers/p.json"]
                .map { paths.root.appendingPathComponent($0).path }
        var rows = 0
        for target in targets {
            let leaf = target.hasSuffix(".md") || target.hasSuffix(".json") ? "" : "/f"
            #expect(permissions.writesPolicyStore(toolName: "run_command", details: "cp x '\(target)\(leaf)'", workspace: nil, inSandbox: false),
                    "the plain spelling: \(target)")
            // Only the part under the temporary root, so a variant is the store's spelling, not the temp folder's.
            let below = String(target.dropFirst(root.path.count))
            for variant in Self.variants(of: below) {
                rows += 1
                #expect(permissions.writesPolicyStore(toolName: "run_command", details: "cp x '\(root.path)\(variant)\(leaf)'",
                                                      workspace: nil, inSandbox: false), "row \(rows) of \(target)")
            }
        }
        #expect(rows > 0)
    }

    @Test("a path elsewhere, or a store's name with a different letter, isn't a store write")
    func notAStore() throws {
        let (permissions, paths, root) = try manager(); defer { try? FileManager.default.removeItem(at: root) }
        #expect(!permissions.writesPolicyStore(toolName: "run_command", details: "cp x '\(root.path)/other/config/f'", workspace: nil, inSandbox: false))
        let accented = paths.root.deletingLastPathComponent().appendingPathComponent(".ir\u{EC}s/config/f").path
        #expect(!permissions.writesPolicyStore(toolName: "run_command", details: "cp x '\(accented)'", workspace: nil, inSandbox: false))
    }

    @Test("every folded spelling of a file a program runs later is one")
    func runFiles() {
        for path in ["/Users/x/.ssh/config", "/Users/x/.zshrc", "/Users/x/.bash_profile", "/Users/x/Library/LaunchAgents/a.plist",
                     "/Users/x/r/.git/hooks/pre-commit", "/Users/x/.config/git/config"] {
            #expect(HostRunFiles.isRunFile(path), "plain: \(path)")
            for variant in Self.variants(of: String(path.dropFirst("/Users/x".count))) {
                #expect(HostRunFiles.isRunFile("/Users/x" + variant), "\(path)")
            }
        }
    }

    @Test("every folded spelling of gh, git or security, run bare or behind a wrapper, still needs the person")
    func codeHostPrograms() {
        for (program, rest) in [("gh", "pr merge 5"), ("git", "push origin x"), ("security", "find-generic-password -s x"),
                                ("git-credential-osxkeychain", "get")] {
            #expect(HostVCSCommands.needsPerson("\(program) \(rest)"), "plain \(program)")
            for variant in Self.variants(of: program) {
                #expect(HostVCSCommands.needsPerson("\(variant) \(rest)"), "a spelling of \(program)")
                #expect(HostVCSCommands.needsPerson("ENV \(variant) \(rest)"), "behind a wrapper spelled another way")
                #expect(HostVCSCommands.needsPerson("\(variant) \(rest) > /tmp/out"), "the text fallback, for a command it can't model")
            }
        }
        for wrapper in Self.variants(of: "env") + Self.variants(of: "sudo") {
            #expect(HostVCSCommands.needsPerson("\(wrapper) gh pr merge 5"), "a wrapper's spelling")
        }
    }

    @Test("a code-host program spelled another way that posts is still counted as posting")
    func codeHostPostsFold() {
        for variant in Self.variants(of: "gh") {
            #expect(HostVCSCommands.ghPosts("\(variant) issue create -t x -b y"), "spelling \(variant.unicodeScalars.map(\.value))")
            #expect(!HostVCSCommands.ghPosts("\(variant) issue list"), "a read still isn't a post")
        }
    }

    @Test("a job a crontab or launchctl spelled another way plants is still one")
    func plantedJobs() {
        for variant in Self.variants(of: "crontab") { #expect(HostRunFiles.commandWrites("\(variant) /tmp/jobs"), "\(variant.count)") }
        for variant in Self.variants(of: "launchctl") { #expect(HostRunFiles.commandWrites("\(variant) load /tmp/a.plist")) }
    }

    @Test("a saved rule never names a program spelled another way, so the prefix checks that compare it exactly can't be stepped around")
    func rulesNameFoldedPrograms() {
        #expect(CommandPattern.alwaysAllowPrefixes("git show HEAD") != nil, "the plain spelling gets its prefix")
        for program in ["git", "bash", "python3", "sh"] {
            for variant in Self.variants(of: program) {
                #expect(CommandPattern.alwaysAllowPrefixes("\(variant) show HEAD") == nil, "no rule for a spelling of \(program)")
                #expect(CommandPattern.matchedPrefixes("\(variant) show --output=/tmp/x HEAD", prefixes: [[variant, "show"]]) == nil,
                        "a rule written by hand for one doesn't match either")
            }
        }
    }

    @Test("a granted path in a folded spelling isn't under the mount: the allow side stays exact")
    func grantAllowStaysExact() {
        let multi = Self.derived.filter { $0.folded.count > 1 }
        #expect(!multi.isEmpty)
        for (scalar, folded) in multi {
            let v = String(Character(scalar))
            let grant = JobGrant(mounts: [ContainerMount(source: "/x/" + folded, target: "/w")])
            #expect(grant.relativeComponents(of: "/x/" + v + "/notes/a.txt", cwd: nil, under: grant.mounts[0]) == nil, "scalar \(scalar.value)")
            #expect(grant.relativeComponents(of: "/x/" + folded + "/notes/a.txt", cwd: nil, under: grant.mounts[0]) == ["notes", "a.txt"], "the mount's own spelling")
            let doubled = JobGrant(mounts: [ContainerMount(source: "/tmp/" + folded + folded, target: "/w")])
            for spelled in ["/tmp/\(v)\(v)/secret", "/tmp/\(v)\(v)/../x", "/tmp/\(folded)\(v)/a/b", "/tmp/\(v)\(folded)/a"] {
                #expect(doubled.relativeComponents(of: spelled, cwd: nil, under: doubled.mounts[0]) == nil, "scalar \(scalar.value), row \(spelled.count)")
            }
        }
        let grant = JobGrant(mounts: [ContainerMount(source: "/x/Proj", target: "/w")])
        #expect(grant.relativeComponents(of: "/x/proj/a.txt", cwd: nil, under: grant.mounts[0]) == ["a.txt"], "ASCII case aside, as before")
    }

    /// The filesystem itself, not the fold's idea of it: every spelling this volume opens as an ASCII name, the derived
    /// scalars' and a decomposed one's, is the same name to the fold. Skipped on a case-sensitive volume, where no
    /// spelling aliases another.
    @Test("every spelling this volume opens as an ASCII name, the fold treats as that name")
    func filesystemAgrees() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("iris-fold-fs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("probe"), withIntermediateDirectories: false)
        guard FileManager.default.fileExists(atPath: dir.appendingPathComponent("PROBE").path) else { return }   // case-sensitive
        var confirmed = 0
        for (scalar, folded) in Self.derived where folded.allSatisfy({ $0.isLetter }) {
            let ascii = "n\(folded)x", spelled = "n\(Character(scalar))x"
            try FileManager.default.createDirectory(at: dir.appendingPathComponent(ascii), withIntermediateDirectories: true)
            guard FileManager.default.fileExists(atPath: dir.appendingPathComponent(spelled).path) else { continue }
            confirmed += 1
            #expect(FilesystemFold.fold(spelled) == FilesystemFold.fold(ascii), "a confirmed alias of \(ascii)")
        }
        let composed = "caf\u{E9}", decomposed = composed.decomposedStringWithCanonicalMapping
        try FileManager.default.createDirectory(at: dir.appendingPathComponent(composed), withIntermediateDirectories: false)
        if FileManager.default.fileExists(atPath: dir.appendingPathComponent(decomposed).path) {
            confirmed += 1
            #expect(FilesystemFold.fold(decomposed) == FilesystemFold.fold(composed))
        }
        #expect(confirmed > 0, "this volume aliases at least one spelling")
    }

    // MARK: the guard

    /// The files whose matchers are denylists over a host command's paths and program names.
    static let denylistFiles = ["HostVCSCommands", "HostRunFiles", "PolicyStores", "WorkspaceIrisDir", "WorkspaceGitDir",
                                "JudgeHardLines", "ContextHolds", "SecretReadShape", "IrisPaths",
                                // The deny side of grants, mounts, watches and reads.
                                "JobGrant", "HomeMount", "WatchRoot", "FilesystemPolicy", "HeldOutsideText"]

    @Test("no denylist matcher compares by lowercased(), every program name it takes from a path is folded, and rules name folded programs only")
    func denylistsFold() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/IrisKit")
        // CommandPattern's prefix checks compare a program exactly; that holds only behind the fold guard.
        let pattern = try String(contentsOf: sources.appendingPathComponent("CommandPattern.swift"), encoding: .utf8)
        #expect(pattern.contains("guard FilesystemFold.fold(program) == program else { return nil }"),
                "CommandPattern.canonicalWords lets a rule name a program spelled another way")
        for file in Self.denylistFiles {
            let text = try String(contentsOf: sources.appendingPathComponent(file + ".swift"), encoding: .utf8)
            for (n, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                // An allow-side compare stays exact, marked so: a variant there fails closed.
                #expect(!line.contains(".lowercased()") || line.contains("// allow-side"),
                        "\(file).swift:\(n + 1) compares by lowercased(): fold it (FilesystemFold)")
                if ["HostVCSCommands", "HostRunFiles", "JudgeHardLines"].contains(file) {
                    if line.contains("lastPathComponent") {
                        #expect(line.contains("FilesystemFold.fold("), "\(file).swift:\(n + 1) takes a program name unfolded")
                    }
                    // A program name is compared through FilesystemFold, never with `==` on a command's first word.
                    #expect(line.range(of: #"(words\[0\]|words\.first|segment\[i\])(, [a-z]+)? == ""#, options: .regularExpression) == nil,
                            "\(file).swift:\(n + 1) compares a program name raw")
                }
            }
        }
    }
}

/// Through the approval ladder: a derived spelling of a protected-store write takes the same path as its plain spelling.
@MainActor
@Suite("A folded spelling takes the same approval path as the plain one", .timeLimit(.minutes(1)))
struct FilesystemFoldLadderTests {
    @Test("the plain spelling and every derived one ask the person, in every session mode")
    func sameApprovalPath() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("iris-fold-ladder-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let state = AppState(store: try ConversationStore.inMemory(), tier2Provisioning: .provisioned, tier3Provisioning: .provisioned,
                             createIfEmpty: false, emitLaunchNotices: false)
        state.permissions = PermissionManager(paths: IrisPaths(root: root.appendingPathComponent("iris-home")))
        let cid = state.createNewConversation(isBackground: false, select: true)
        state.setWorkspace(for: cid, path: root.path)
        state.sendMessage("/yolo on")
        let below = "/iris-home/config/settings.json"
        let spellings = [below] + FilesystemFoldTests.variants(of: below).filter { $0.unicodeScalars.contains { !$0.isASCII } }
        #expect(spellings.count > 1)
        for spelled in spellings {
            let details = "cp /tmp/x '\(root.path)\(spelled)'"
            let task = Task { @MainActor in
                await state.requestApprovalSource(toolName: "run_command", details: details, workspace: root.path, conversationId: cid,
                                                  vibecopEnabled: false, isOwner: true)
            }
            let deadline = TestClock.deadline(5)
            while state.pendingApprovals.isEmpty, TestClock.now() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
            let asked = state.pendingApprovals.first
            if let asked { state.resolveApproval(id: asked.id, .deny) } else { state.denyPendingApprovals(for: cid) }
            let source = try await value(of: task)
            #expect(asked?.humanOnly == true && source == nil, "asked, person-only: spelling \(spellings.firstIndex(of: spelled) ?? -1)")
        }
    }
}
