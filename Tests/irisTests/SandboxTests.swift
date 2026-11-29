import Testing
import Foundation
@testable import IrisKit

/// None of these touches `ConfigManager.shared`: it is process-global and suites run
/// concurrently, so mutating it races and its setters persist beyond the test (#109, invariant 7).
@Suite("Sandbox config", .timeLimit(.minutes(1)))
struct SandboxTests {
    @Test("sandbox config written by one ConfigManager is visible to another over the same store")
    func testSandboxConfigPersists() throws {
        let name = "iris-sandbox-\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: name))
        defer {
            store.removePersistentDomain(forName: name)
            IrisDefaults.removeSuiteFile(named: name, in: IrisDefaults.preferencesDirectory)
        }

        let config = ConfigManager(store: store)
        #expect(config.enableSandboxing == false)
        #expect(config.sandboxImage == SandboxImage.irisReference)

        config.enableSandboxing = true
        config.sandboxImage = "alpine:3.18"

        // Simulates an app restart: a fresh instance reading the same backing store.
        let restarted = ConfigManager(store: store)
        #expect(restarted.enableSandboxing == true)
        #expect(restarted.sandboxImage == "alpine:3.18")
    }

    /// A stub `container` CLI in a temp directory: it prints each argument on its own line and
    /// then whatever `body` adds. The test used to boot a real VM through the installed runtime,
    /// so it passed or failed on the machine's VM, and on a machine without the runtime it could
    /// not pass at all — the message it accepted was not the one the branch returns (#374).
    private func stubContainer(_ body: String = "") throws -> (binary: String, dir: URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("iris-sandbox-stub-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let script = dir.appendingPathComponent("container")
        try "#!/bin/sh\nfor a in \"$@\"; do echo \"arg:$a\"; done\n\(body)\n".write(to: script, atomically: true, encoding: .utf8)
        #expect(chmod(script.path, 0o755) == 0)
        return (script.path, dir)
    }

    @Test("run_command hits the sandbox branch when useSandbox is set")
    func testSandboxCommandBranch() async throws {
        // `useSandbox` is an explicit parameter and the binary is injected, so the sandbox branch
        // is exercised without ConfigManager.shared, the installed runtime or a VM.
        let stub = try stubContainer()
        defer { try? FileManager.default.removeItem(at: stub.dir) }
        let workspace = stub.dir.path
        var executor = ToolExecutor()
        executor.containerBinaryPath = { stub.binary }
        let result = await executor.execute(name: "run_command", args: ["command": .string("echo 'hello'")],
                                            cwd: workspace, useSandbox: true)

        let args = result.split(separator: "\n").filter { $0.hasPrefix("arg:") }.map { String($0.dropFirst(4)) }
        try #require(args.count == 14, "got: \(result)")
        #expect(Array(args[0...2]) == ["run", "--rm", "--name"], "got: \(result)")
        #expect(args[3].hasPrefix("\(SandboxSessionManager.namePrefix)run-"))
        #expect(Array(args[4...5]) == ["-v", "\(workspace):\(workspace)"])
        // #617: the workspace's .iris/ read-only over it, created first if missing.
        #expect(Array(args[6...7]) == ["--mount", "type=virtiofs,source=\(workspace)/.iris,target=\(workspace)/.iris,readonly"])
        #expect(Array(args[8...9]) == ["--workdir", workspace])
        // #1435 slice 4: Iris's image resolves to its built tag (the shared builder never builds under test).
        let image = ConfigManager.shared.sandboxImage
        #expect(args[10] == (image == SandboxImage.irisReference ? SandboxImage.tag : image))
        #expect(Array(args[11...13]) == ["bash", "-c", "echo 'hello'"])
    }

    @Test("with no container runtime the sandbox branch says so instead of running on the host")
    func testSandboxBranchWithoutRuntime() async {
        var executor = ToolExecutor()
        executor.containerBinaryPath = { nil }
        let result = await executor.execute(name: "run_command", args: ["command": .string("echo 'hello'")],
                                            cwd: "/tmp", useSandbox: true)
        #expect(result.hasPrefix("Error: sandboxing is on but the container runtime isn't installed"), "got: \(result)")
        #expect(!result.contains("hello"))
    }

    /// #377: the one-off container is deleted by the runner's kill ladder, once the client is dead,
    /// and its name is then given back to the sweep. The stub's `run` stands in for a client that
    /// never returns.
    @Test("a timed-out one-off container is deleted by the kill ladder, then released", .timeLimit(.minutes(1)))
    func ephemeralDeletedOnTimeout() async throws {
        let nap = "30.\(Int.random(in: 100_000...999_999))"
        let stub = try stubContainer("echo \"$*\" >> \"$(dirname \"$0\")/calls\"\n[ \"$1\" = run ] && exec sleep \(nap)\nexit 0")
        defer {
            try? FileManager.default.removeItem(at: stub.dir)
            RunCommandProcessGroupTests.killAll(nap)
        }
        // Exec'd once before the 1 s deadline starts: a new file's first exec can wait seconds on
        // the host's check of new executables, and the deadline then killed the stub before it had
        // logged its `run` (#387, as in `KillEscalationPoolStarvationTests`).
        #expect(BlockingSpawn.run(stub.binary, ["warm-up"], timeoutSeconds: 30) == 0)
        var executor = ToolExecutor()
        executor.containerBinaryPath = { stub.binary }
        // 5 s, not 1 (#763): `runCommand`'s deadline runs from the call, and its work starts in a
        // `Task` that can wait seconds for a pool thread under load (#429). A deadline that beat
        // it left nothing spawned and nothing to delete: the right ending, but not this test's.
        let timeout: Double = 5
        let result = await executor.runCommand("true", cwd: stub.dir.path, useSandbox: true, timeoutSeconds: timeout)
        #expect(result == ToolExecutor.commandTimedOutMessage(seconds: timeout))

        let log = stub.dir.appendingPathComponent("calls")
        func calls() -> [String] {
            ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }
        // The name from the kill ladder's own `delete --force`, a `container` call of its own that
        // logs however far the first got (#763): under load the stub could still be starting when
        // the 1 s deadline killed it, and never log its `run`. The kill is what's under test.
        let deleteDeadline = TestClock.deadline(ProcessGroupRunner.terminateGraceSeconds + 5)
        while TestClock.now() < deleteDeadline, !calls().contains(where: { $0.hasPrefix("delete --force ") }) {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let name = try #require(calls().first { $0.hasPrefix("delete --force ") }.map { String($0.dropFirst("delete --force ".count)) },
                                calls() == ["warm-up"] ? "nothing was spawned before the \(timeout) s deadline (the work never got a pool thread, #429)"
                                                      : "got: \(calls())")
        #expect(name.hasPrefix("\(SandboxSessionManager.namePrefix)run-"))
        if let run = calls().first(where: { $0.hasPrefix("run ") }) {
            #expect(run.split(separator: " ").dropFirst(3).first.map(String.init) == name, "the container it ran is the one deleted")
        }
        let deadline = TestClock.deadline(1 + ProcessGroupRunner.terminateGraceSeconds + 5)
        while TestClock.now() < deadline {
            let registered = await EphemeralContainerRegistry.shared.current().contains(name)
            if calls().contains("delete --force \(name)"), !registered { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(calls().contains("delete --force \(name)"), "got: \(calls())")
        #expect(!(await EphemeralContainerRegistry.shared.current().contains(name)))
    }

    /// #377 review: a caller already cancelled never starts `withTimeout`'s work, so a name
    /// registered before it was never given back, and the sweep spared a container that did not
    /// exist for the rest of the process. Read through a registry of the test's own.
    @Test("a call cancelled before it starts leaves no name registered and spawns nothing")
    func cancelledCallLeavesNoName() async throws {
        let stub = try stubContainer("echo \"$*\" >> \"$(dirname \"$0\")/calls\"")
        defer { try? FileManager.default.removeItem(at: stub.dir) }
        let registry = EphemeralContainerRegistry()
        var executor = ToolExecutor()
        executor.containerBinaryPath = { stub.binary }
        executor.ephemeralRegistry = registry
        let call = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await executor.runCommand("true", cwd: stub.dir.path, useSandbox: true, timeoutSeconds: 5)
        }
        _ = try await value(of: call)
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(await registry.current().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: stub.dir.appendingPathComponent("calls").path))
    }

    @Test("a runtime that is installed but not started gets the setup hint, not its raw error")
    func testSandboxBranchRuntimeNotReady() async throws {
        let stub = try stubContainer("echo 'Error: unauthorized request' >&2\nexit 1")
        defer { try? FileManager.default.removeItem(at: stub.dir) }
        var executor = ToolExecutor()
        executor.containerBinaryPath = { stub.binary }
        let result = await executor.execute(name: "run_command", args: ["command": .string("true")],
                                            cwd: stub.dir.path, useSandbox: true)
        #expect(result.contains("container system start"), "got: \(result)")
    }
}
