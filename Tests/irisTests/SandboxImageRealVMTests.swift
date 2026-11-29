import Testing
import Foundation
@testable import IrisKit

/// #1435 slice 4 on a real VM: Iris's image, as built, gives `git` to the wrapper and keeps the real one off `PATH`,
/// refuses transports, runs no planted hook, and still serves `ContainerVMGit`. Opt-in like `SandboxRealVMTests`, and
/// skipped unless the image for this build's tag is already local (planner, G6): nothing here builds it. Build it with
/// a sandboxed command in a dev build, or let a launch's background build finish.
enum RealSandboxImage {
    static let isAvailable: Bool = {
        guard ProcessInfo.processInfo.environment["IRIS_REAL_VM"] == "1",
              FileManager.default.isExecutableFile(atPath: RealContainer.binary) else { return false }
        return BlockingSpawn.run(RealContainer.binary, ["system", "status"], timeoutSeconds: 15) == 0
            && BlockingSpawn.run(RealContainer.binary, ["image", "inspect", SandboxImage.tag], timeoutSeconds: 15) == 0
    }()
}

@Suite("Iris's sandbox image on a real VM (#1435 slice 4)",
       .enabled(if: RealSandboxImage.isAvailable, "opt-in: IRIS_REAL_VM=1, with the runtime started and \(SandboxImage.tag) local"),
       .timeLimit(.minutes(2)))
struct SandboxImageRealVMTests {
    private func session() async throws -> (CLIContainerRuntime, String) {
        let runtime = RealContainer.runtime()
        let name = RealContainer.uniqueName(1435)
        try await runtime.createDetached(name: name, image: SandboxImage.tag, mounts: [], workdir: "/", network: .default)
        return (runtime, name)
    }

    private func sh(_ runtime: CLIContainerRuntime, _ name: String, _ command: String) async throws -> (out: String, err: String, status: Int32) {
        let r = try await runtime.exec(name: name, workdir: "/", command: command, timeoutSeconds: 60)
        return (r.stdout, r.stderr, r.exitCode)
    }

    @Test("git on PATH is the wrapper; the real one is off it and still works through it")
    func wrapperIsGit() async throws {
        let (runtime, name) = try await session()
        defer { RealContainer.delete(name) }
        #expect(try await sh(runtime, name, "command -v git").out.trimmingCharacters(in: .whitespacesAndNewlines) == "/usr/local/bin/git")
        #expect(try await sh(runtime, name, "test -x \(SandboxImage.realGit) && ! test -e /usr/bin/git").status == 0)
        #expect(try await sh(runtime, name, "git --version").out.hasPrefix("git version"))
    }

    @Test("a clone or fetch fails, and a planted hook or a -c core.hooksPath doesn't run")
    func containedInTheVM() async throws {
        let (runtime, name) = try await session()
        defer { RealContainer.delete(name) }
        let clone = try await sh(runtime, name, "git clone https://github.com/git/git.git /tmp/c")
        #expect(clone.status != 0 && clone.err.contains("not allowed"), "\(clone.err)")
        let setup = """
            set -e; mkdir -p /tmp/r && cd /tmp/r && git init -q -b main
            printf '#!/bin/sh\\ntouch /tmp/hook-ran\\n' > .git/hooks/pre-commit && chmod +x .git/hooks/pre-commit
            git -c user.name=a -c user.email=a@b commit -q --allow-empty -m x
            """
        #expect(try await sh(runtime, name, setup).status == 0)
        #expect(try await sh(runtime, name, "test -e /tmp/hook-ran").status != 0, "a planted hook ran in the VM")
        let override = try await sh(runtime, name, "cd /tmp/r && git -c core.hooksPath=/tmp/r/.git/hooks commit --allow-empty -m y")
        #expect(override.status == 128)
        #expect(try await sh(runtime, name, "test -e /tmp/hook-ran").status != 0)
    }

    @Test("ContainerVMGit still reads a repository's state and writes its bundle through the wrapper")
    func vmGitStillWorks() async throws {
        let (runtime, name) = try await session()
        defer { RealContainer.delete(name) }
        let setup = "set -e; mkdir -p /tmp/w && cd /tmp/w && git init -q -b main && git -c user.name=a -c user.email=a@b commit -q --allow-empty -m x"
        #expect(try await sh(runtime, name, setup).status == 0)
        let repo = SandboxGit.Repo(source: "/tmp/w", target: "/tmp/w", hostCommonDir: "/tmp/w/.git", hostGitDir: "/tmp/w/.git",
                                   isWorktree: false, vmDir: "/tmp/w/.git", vmCommonDir: "/tmp/w/.git", hostMount: "/tmp/w-host")
        let vm = ContainerVMGit(repo: repo) { script in
            guard let r = try? await runtime.exec(name: name, workdir: "/", command: script, timeoutSeconds: 60) else { return nil }
            return (r.stdout, r.exitCode)
        }
        let state = try #require(await vm.state())
        #expect(state.headBranch == "main" && state.headSha != nil && state.branches["main"] == state.headSha)
        #expect(await vm.writeBundle(branches: ["main"], excluding: []))
    }
}
