import Foundation
import Testing
@testable import IrisKit

/// #1851 slice 1: the external harness's arguments, environment and output parsing (pure), and its runner against stub
/// binaries: a closed stdin, the workspace as its directory, the whole process group killed on the deadline or on Stop.
@Suite("External harness runner and adapters (#1851)", .timeLimit(.minutes(1)))
struct ExternalHarnessTests {
    typealias H = ExternalHarness

    @Test("claude's arguments: print, JSON, prompts answered by nobody, the user's settings only, each mode")
    func claudeArguments() {
        for (mode, flag) in [(H.Mode.plan, "plan"), (.acceptEdits, "acceptEdits"), (.auto, "auto")] {
            let args = H.claude.arguments(task: "do it", mode: mode, timeoutSeconds: 900)
            #expect(args == ["-p", "--output-format", "json", "--permission-prompts", "none", "--permission-mode", flag,
                             "--no-session-persistence", "--no-chrome", "--setting-sources", "user", "--strict-mcp-config",
                             "--", "do it"], "\(mode)")
            #expect(!args.contains("--mcp-config"), "strict with no list: no MCP server from any config, the repo's .mcp.json included")
        }
    }

    @Test("agy's arguments: print, JSON, its own mode names, a print timeout inside Iris's, an embedded server")
    func agyArguments() {
        for (mode, flag) in [(H.Mode.plan, "plan"), (.acceptEdits, "accept-edits"), (.auto, "auto")] {
            let args = H.agy.arguments(task: "do it", mode: mode, timeoutSeconds: 900)
            #expect(args == ["-p", "--output-format", "json", "--mode", flag, "--print-timeout", "885s", "--no-server",
                             "--disable-slash-commands", "--", "do it"], "\(mode)")
        }
        #expect(H.agy.arguments(task: "t", mode: .plan, timeoutSeconds: 5).contains("1s"), "never below a second")
    }

    @Test("extra roots, a known effort and a model id pass through; an unknown effort or a flag-shaped model doesn't")
    func passThroughs() {
        let args = H.claude.arguments(task: "t", mode: .plan, effort: "high", model: "claude-sonnet-5-6", addDirs: ["/a", "/b"],
                                      timeoutSeconds: 60)
        #expect(args.suffix(10) == ["--add-dir", "/a", "--add-dir", "/b", "--effort", "high", "--model", "claude-sonnet-5-6", "--", "t"])
        let bad = H.claude.arguments(task: "t", mode: .plan, effort: "ludicrous", model: "--dangerously-skip-permissions",
                                     timeoutSeconds: 60)
        #expect(!bad.contains("--effort") && !bad.contains("--model"))
        for model in ["-x", "a b", "", String(repeating: "m", count: 65), "mödel"] { #expect(H.modelRefusal(model) != nil, "\(model)") }
        for model in ["opus", "gemini-4-hydrogen", "claude-opus-5-6@20261201", "anthropic/claude-haiku-5-5"] {
            #expect(H.modelRefusal(model) == nil, "\(model)")
        }
    }

    @Test("a task that looks like a flag is never read as one: it always comes after --")
    func taskAfterDoubleDash() {
        for harness in H.allCases {
            let args = harness.arguments(task: "--dangerously-skip-permissions", mode: .auto, timeoutSeconds: 60)
            #expect(args.suffix(2) == ["--", "--dangerously-skip-permissions"], "\(harness)")
        }
    }

    @Test("no banned argument appears for any harness, mode, effort or model, however a call spells them")
    func bannedNeverAppear() {
        let models: [String?] = [nil, "--bare", "--dangerously-skip-permissions", "host", "opus"]
        for harness in H.allCases {
            for mode in H.Mode.allCases {
                for effort in [nil, "max", "--bare"] as [String?] {
                    for model in models {
                        let args = harness.arguments(task: "x", mode: mode, effort: effort, model: model,
                                                     addDirs: ["/tmp"], timeoutSeconds: 60)
                        let flags = Array(args.dropLast(2))   // the task, after `--`, is data
                        #expect(H.bannedFlags.isDisjoint(with: flags), "\(harness) \(mode) \(effort ?? "-") \(model ?? "-"): \(flags)")
                        if let i = flags.firstIndex(of: "--permission-prompts") {
                            #expect(flags[i + 1] == "none", "never host: \(flags)")
                        }
                        #expect(harness == .agy || flags.contains("--permission-prompts"), "claude always says who answers")
                        #expect(!flags.contains { $0.hasPrefix("--dangerously") || $0 == "bypassPermissions" })
                    }
                }
            }
        }
    }

    @Test("a mode is clamped to the ceiling, never raised")
    func clamp() {
        #expect(H.Mode.auto.clamped(to: .plan) == .plan)
        #expect(H.Mode.acceptEdits.clamped(to: .auto) == .acceptEdits)
        #expect(H.Mode.plan.clamped(to: .auto) == .plan)
        #expect(H.Mode.auto.clamped(to: .acceptEdits) == .acceptEdits)
    }

    @Test("the child's environment has the login PATH and no provider API key, so it uses its subscription login")
    func environment() {
        let env = H.childEnvironment(base: ["HOME": "/Users/x", "PATH": "/usr/bin", "ANTHROPIC_API_KEY": "sk-a",
                                            "GEMINI_API_KEY": "g", "OPENAI_API_KEY": "o", "GOOGLE_API_KEY": "k",
                                            "ANTHROPIC_AUTH_TOKEN": "t", "LANG": "en_US.UTF-8"])
        #expect(env["HOME"] == "/Users/x" && env["LANG"] == "en_US.UTF-8" && env["PATH"]?.contains("/usr/bin") == true)
        for key in ["ANTHROPIC_API_KEY", "GEMINI_API_KEY", "OPENAI_API_KEY", "GOOGLE_API_KEY", "ANTHROPIC_AUTH_TOKEN"] {
            #expect(env[key] == nil, "\(key)")
        }
    }

    @Test("the result is the JSON envelope's result, its is_error, a last-line object after log lines, or the raw text")
    func parse() {
        let ok = ExternalHarnessRunner.parse(Data(#"{"type":"result","is_error":false,"result":"done: 3 files"}"#.utf8))
        #expect(ok.text == "done: 3 files" && !ok.isError)
        #expect(ExternalHarnessRunner.parse(Data(#"{"is_error":true,"result":"auth failed"}"#.utf8)).isError)
        #expect(ExternalHarnessRunner.parse(Data("log line\n{\"result\":\"last\"}".utf8)).text == "last")
        #expect(ExternalHarnessRunner.parse(Data("plain words".utf8)) == ("plain words", false))
    }

    @Test("agy above plan runs in plan where the workspace has its own .gemini config, a link included, and says so")
    func agyWorkspaceConfig() throws {
        let ws = FileManager.default.temporaryDirectory.appendingPathComponent("iris-1851-ws-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: ws) }
        let none = H.agy.workspaceClamp(mode: .auto, workspace: ws.path)
        #expect(none.mode == .auto && none.note == nil, "no .gemini")
        try FileManager.default.createSymbolicLink(at: ws.appendingPathComponent(".gemini"),
                                                   withDestinationURL: URL(fileURLWithPath: "/nonexistent"))
        let clamped = H.agy.workspaceClamp(mode: .auto, workspace: ws.path)
        #expect(clamped.mode == .plan && clamped.note?.contains("plan mode, not auto") == true, "a dangling link counts")
        #expect(H.agy.workspaceClamp(mode: .acceptEdits, workspace: ws.path).mode == .plan)
        #expect(H.agy.workspaceClamp(mode: .plan, workspace: ws.path).note == nil)
        let claude = H.claude.workspaceClamp(mode: .auto, workspace: ws.path)
        #expect(claude.mode == .auto && claude.note == nil, "claude skips it with --setting-sources")
    }

    @Test("a nested workspace is clamped by its repository's .gemini, up to the first .git, never past it or the home folder")
    func agyConfigAbove() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("iris-1851-up-\(UUID().uuidString)")
        let repo = root.appendingPathComponent("repo"), nested = repo.appendingPathComponent("pkg/sub")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let fakeHome = root.path
        #expect(H.agyConfigFolder(above: nested.path, home: fakeHome) == nil)
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".gemini"), withIntermediateDirectories: true)
        #expect(H.agyConfigFolder(above: nested.path, home: fakeHome) == repo.appendingPathComponent(".gemini").path, "the repo's, from below")
        #expect(H.agy.workspaceClamp(mode: .auto, workspace: nested.path, home: fakeHome).mode == .plan)
        // A .git between them ends the walk: the repository's root is the last folder checked.
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("pkg/.git"), withIntermediateDirectories: true)
        #expect(H.agyConfigFolder(above: nested.path, home: fakeHome) == nil, "a nested repo's root stops the walk")
        // The home folder's own .gemini is the person's, never a reason to clamp.
        try FileManager.default.removeItem(at: repo.appendingPathComponent("pkg/.git"))
        try FileManager.default.removeItem(at: repo.appendingPathComponent(".gemini"))
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".gemini"), withIntermediateDirectories: true)
        #expect(H.agyConfigFolder(above: nested.path, home: fakeHome) == nil, "home's .gemini")
    }

    // MARK: the runner, against stub binaries

    private struct Stub {
        let dir: URL
        var path: String { dir.appendingPathComponent("stub").path }
        init(_ script: String) throws {
            dir = FileManager.default.temporaryDirectory.appendingPathComponent("iris-1851-stub-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent("stub")
            try ("#!/bin/sh\n" + script).write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        func remove() { try? FileManager.default.removeItem(at: dir) }
    }

    @Test("a run gets the workspace as its directory, a closed stdin, the arguments and the stripped environment")
    func runsInWorkspace() async throws {
        let stub = try Stub(#"""
            in=$(cat)
            for a; do last=$a; done
            printf '{"is_error":false,"result":"cwd=%s stdin=[%s] key=[%s] last=%s"}' "$(pwd -P)" "$in" "$ANTHROPIC_API_KEY" "$last"
            """#)
        defer { stub.remove() }
        let runner = ExternalHarnessRunner(registry: LiveProcessGroups(), baseEnvironment: ["PATH": "/usr/bin:/bin", "ANTHROPIC_API_KEY": "sk-x"])
        let result = try await runner.run(harness: .claude, executable: stub.path, task: "the task", mode: .plan,
                                          workspace: stub.dir.path, timeoutSeconds: 20).get()
        // realpath(3), as `pwd -P` reports it: `resolvingSymlinksInPath` turns /private/var back into /var.
        #expect(result.text.contains("cwd=\(IrisPaths.realPath(stub.dir.path))"), "\(result.text)")
        #expect(result.text.contains("stdin=[]") && result.text.contains("key=[]") && result.text.contains("last=the task"), "\(result.text)")
        #expect(!result.failed && result.exitStatus == 0 && !result.timedOut && !result.stopped)
    }

    @Test("a failure keeps the child's is_error or exit status, with stderr's tail")
    func failure() async throws {
        let stub = try Stub(#"echo 'please run claude auth login' >&2; printf '{"is_error":true,"result":"Not logged in"}'; exit 1"#)
        defer { stub.remove() }
        let result = try await ExternalHarnessRunner(registry: LiveProcessGroups(), baseEnvironment: ["PATH": "/usr/bin:/bin"])
            .run(harness: .claude, executable: stub.path, task: "t", mode: .plan, workspace: stub.dir.path, timeoutSeconds: 20).get()
        #expect(result.failed && result.exitStatus == 1 && result.text == "Not logged in")
        #expect(result.errorTail == "please run claude auth login")
    }

    /// A stub that starts a grandchild, records both pids, and waits: what a CLI running a tool looks like.
    private func hangingStub() throws -> Stub {
        try Stub(#"""
            sleep 300 &
            echo $! > "$(dirname "$0")/grandchild"
            echo $$ > "$(dirname "$0")/leader"
            wait
            """#)
    }

    private func alive(_ pidFile: URL) -> Bool {
        guard let text = try? String(contentsOf: pidFile, encoding: .utf8), let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
        else { return false }
        return kill(pid, 0) == 0
    }

    @Test("the deadline kills the whole group, the grandchild a tool started included")
    func timeoutKillsGroup() async throws {
        let stub = try hangingStub()
        defer { stub.remove() }
        let result = try await ExternalHarnessRunner(registry: LiveProcessGroups(), baseEnvironment: ["PATH": "/usr/bin:/bin"])
            .run(harness: .agy, executable: stub.path, task: "t", mode: .plan, workspace: stub.dir.path, timeoutSeconds: 1).get()
        #expect(result.timedOut && result.failed)
        #expect(!alive(stub.dir.appendingPathComponent("grandchild")), "the tool's process went with the group")
    }

    @Test("Stop (the calling task cancelled) kills the whole group too, and says it was stopped")
    func stopKillsGroup() async throws {
        let stub = try hangingStub()
        defer { stub.remove() }
        let runner = ExternalHarnessRunner(registry: LiveProcessGroups(), baseEnvironment: ["PATH": "/usr/bin:/bin"])
        let task = Task {
            await runner.run(harness: .claude, executable: stub.path, task: "t", mode: .plan, workspace: stub.dir.path,
                             timeoutSeconds: 120)
        }
        let start = TestClock.now()
        while !FileManager.default.fileExists(atPath: stub.dir.appendingPathComponent("grandchild").path),
              TestClock.seconds(since: start) < 10 {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        task.cancel()
        let result = try await value(of: task, within: 30).get()
        #expect(result.stopped && result.failed && !result.timedOut)
        #expect(!alive(stub.dir.appendingPathComponent("grandchild")))
    }

    @Test("agy asked for auto in a workspace with a .gemini runs in plan, and the result's first line says so")
    func clampedRun() async throws {
        let stub = try Stub(#"for a; do case "$prev" in --mode) m=$a;; esac; prev=$a; done; printf '{"result":"mode=%s"}' "$m""#)
        defer { stub.remove() }
        try FileManager.default.createDirectory(at: stub.dir.appendingPathComponent(".gemini"), withIntermediateDirectories: true)
        let result = try await ExternalHarnessRunner(registry: LiveProcessGroups(), baseEnvironment: ["PATH": "/usr/bin:/bin"])
            .run(harness: .agy, executable: stub.path, task: "t", mode: .auto, workspace: stub.dir.path, timeoutSeconds: 20).get()
        #expect(result.text.hasPrefix("[agy ran in plan mode, not auto:"), "\(result.text)")
        #expect(result.text.hasSuffix("mode=plan"), "the child got plan: \(result.text)")
    }
}
