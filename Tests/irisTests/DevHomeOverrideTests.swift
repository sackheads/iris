import Testing
import Foundation
@testable import IrisKit

/// #1478: `IRIS_DEV_HOME` points a dev build at another home; never a release build, never inside a real home.
@Suite("IRIS_DEV_HOME (#1478)")
struct DevHomeOverrideTests {
    /// A fake user home holding both real homes, so nothing touches the machine's.
    private func fakeHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("iris-1478-\(UUID().uuidString)")
        for name in [".iris", ".iris-dev"] {
            try FileManager.default.createDirectory(at: home.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        return home
    }

    private func resolve(_ value: String?, identity: BuildIdentity = .dev, home: URL) -> DevHomeOverride.Resolution {
        DevHomeOverride.resolve(value.map { [DevHomeOverride.variable: $0] } ?? [:], identity: identity, homeDirectory: home)
    }

    private func refused(_ r: DevHomeOverride.Resolution) -> Bool {
        if case .refused = r { return true }
        return false
    }

    @Test("unset or empty is no override, and a release build ignores the variable")
    func unsetAndRelease() throws {
        let home = try fakeHome(); defer { try? FileManager.default.removeItem(at: home) }
        #expect(resolve(nil, home: home) == DevHomeOverride.Resolution.none)
        #expect(resolve("  ", home: home) == DevHomeOverride.Resolution.none)
        #expect(resolve(home.appendingPathComponent("scratch").path, identity: .release, home: home) == .ignoredInRelease)
    }

    @Test("a folder outside both homes is used, existing or not, and ~ expands")
    func outsideIsUsed() throws {
        let home = try fakeHome(); defer { try? FileManager.default.removeItem(at: home) }
        let scratch = home.appendingPathComponent("scratch/dry-run")
        guard case .home(let url) = resolve(scratch.path, home: home) else { Issue.record("should be used"); return }
        #expect(url.path == DevHomeOverride.realPath(scratch.path))
        guard case .home(let tilde) = resolve("~/scratch/dry-run", home: home) else { Issue.record("~ should expand"); return }
        #expect(tilde.path == url.path)
    }

    @Test("a path inside either real home is refused, through a symlink too; so are a relative path and a file")
    func refusals() throws {
        let home = try fakeHome(); defer { try? FileManager.default.removeItem(at: home) }
        #expect(refused(resolve(home.appendingPathComponent(".iris-dev").path, home: home)), "the dev home itself")
        #expect(refused(resolve(home.appendingPathComponent(".iris-dev/sub").path, home: home)))
        #expect(refused(resolve(home.appendingPathComponent(".iris").path, home: home)), "the release home")
        #expect(refused(resolve(home.appendingPathComponent(".IRIS/x").path, home: home)), "case doesn't hide it")
        // Resolution canonicalises case only for a path that exists; a dev home not made yet relies on the compare.
        try FileManager.default.removeItem(at: home.appendingPathComponent(".iris-dev"))
        #expect(refused(resolve(home.appendingPathComponent(".IRIS-DEV/x").path, home: home)), "case, with no dev home yet")
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".iris-dev"), withIntermediateDirectories: true)
        let link = home.appendingPathComponent("innocent")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: home.appendingPathComponent(".iris-dev"))
        #expect(refused(resolve(link.appendingPathComponent("x").path, home: home)), "a symlink into the dev home")
        #expect(refused(resolve("scratch/rel", home: home)), "relative")
        let file = home.appendingPathComponent("a-file")
        try Data().write(to: file)
        #expect(refused(resolve(file.path, home: home)), "a file, not a folder")
    }

    @Test("with an override, ~/.iris-dev's protected folders stay off limits, as ~/.iris's are")
    func devHomeStaysProtected() throws {
        let home = try fakeHome(); defer { try? FileManager.default.removeItem(at: home) }
        let override = IrisPaths(root: home.appendingPathComponent("scratch"))
        let dev = IrisPaths.home(for: .dev, homeDirectory: home), release = IrisPaths.home(for: .release, homeDirectory: home)
        let guarded = PermissionManager(paths: override, identity: .dev, release: release, devHome: dev)
        let target = dev.configDir.appendingPathComponent("permissions.json").path
        #expect(guarded.isProtectedWrite(toolName: "write_file", path: target))
        #expect(guarded.isProtectedWrite(toolName: "write_file", path: release.configDir.appendingPathComponent("x").path))
        #expect(guarded.isProtectedWrite(toolName: "write_file", path: override.configDir.appendingPathComponent("x").path))
        let unguarded = PermissionManager(paths: override, identity: .dev, release: release, devHome: nil)
        #expect(!unguarded.isProtectedWrite(toolName: "write_file", path: target), "the control: without the dev home listed, it isn't")
    }

    @Test("with an override, a watch, job or gate mount on ~/.iris-dev, inside it or above it is refused; without one, it isn't")
    func devHomeMountsRefused() throws {
        let home = try fakeHome(); defer { try? FileManager.default.removeItem(at: home) }
        let override = IrisPaths(root: home.appendingPathComponent("scratch"))
        let dev = IrisPaths.home(for: .dev, homeDirectory: home), release = IrisPaths.home(for: .release, homeDirectory: home)
        try FileManager.default.createDirectory(at: dev.memoryDir, withIntermediateDirectories: true)
        let above = home.appendingPathComponent("holder")
        let nested = IrisPaths(root: above.appendingPathComponent(".iris-dev"))
        try FileManager.default.createDirectory(at: nested.root, withIntermediateDirectories: true)
        let notVolume: (String) throws -> Bool = { _ in false }
        let userHome = home.appendingPathComponent("not-this").path
        // equal, inside, and (with the dev home nested one level down) above
        for (root, devHome) in [(dev.root.path, dev), (dev.memoryDir.path, dev), (above.path, nested)] {
            #expect(WatchRoot.breadthProblem(for: root, paths: override, home: userHome, isVolume: notVolume,
                                             identity: .dev, release: release, devHome: devHome) == .protectedDevHome, "\(root)")
            #expect(WatchRoot.breadthProblem(for: root, paths: override, home: userHome, isVolume: notVolume,
                                             identity: .dev, release: release, devHome: nil) == nil, "control, no override: \(root)")
            #expect(GateEvaluator.mountRefusal(root, paths: override, identity: .dev, release: release, devHome: devHome)?
                        .contains("~/.iris-dev") == true, "gate: \(root)")
            #expect(GateEvaluator.mountRefusal(root, paths: override, identity: .dev, release: release, devHome: nil) == nil,
                    "gate control: \(root)")
        }
        #expect(WatchRoot.refusal(for: dev.root.path, paths: override, home: userHome, isVolume: notVolume,
                                  identity: .dev, release: release, devHome: dev) == WatchRoot.protectedDevHomeRefusal)
        #expect(JobGrant.protectedDevHome("/x").hasSuffix("."))
    }

    @Test("a sandbox home mount on ~/.iris-dev's settings is refused under an override")
    func homeMountGuardsDevHome() throws {
        let home = try fakeHome(); defer { try? FileManager.default.removeItem(at: home) }
        let override = IrisPaths(root: home.appendingPathComponent("scratch"))
        let dev = IrisPaths.home(for: .dev, homeDirectory: home)
        try FileManager.default.createDirectory(at: dev.configDir, withIntermediateDirectories: true)
        let userHome = home.appendingPathComponent("not-this").path
        #expect(HomeMount.reason(for: dev.configDir.path, home: userHome, paths: override, release: nil, devHome: dev, loginPath: [])
                    != nil)
        #expect(HomeMount.reason(for: dev.configDir.path, home: userHome, paths: override, release: nil, devHome: nil, loginPath: [])
                    == nil, "the control")
    }

    /// The next guard that takes the release home must take the overridden dev home too (#1480 review): a file that
    /// names `release: IrisPaths` or checks `release.` against a path also names `devHome` or `overriddenDevHome`.
    @Test("every file guarding the release home also guards the overridden dev home")
    func everyReleaseGuardHasTheDevHome() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/IrisKit")
        let exempt: Set<String> = ["DevHomeSeeder.swift", "IrisPaths.swift"]   // a seeding warning; the definitions
        var missing: [String] = []
        for name in try FileManager.default.contentsOfDirectory(atPath: sources.path) where name.hasSuffix(".swift") {
            guard !exempt.contains(name) else { continue }
            let text = try String(contentsOf: sources.appendingPathComponent(name), encoding: .utf8)
            let guardsRelease = text.contains("release: IrisPaths") || text.contains("IrisPaths.release.is")
            if guardsRelease, !(text.contains("devHome") || text.contains("overriddenDevHome") || text.contains("otherProtectedHomes")) {
                missing.append(name)
            }
        }
        #expect(missing.isEmpty, "guards the release home but not the overridden dev home: \(missing)")
    }
}
