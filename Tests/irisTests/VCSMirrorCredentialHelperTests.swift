import Foundation
import Testing
@testable import IrisKit

/// #1513: under `swift test`, Iris's own executable is the test runner, so the mirror's credential helper must never
/// point at it: a git that asked would run the whole suite again, nested.
@Suite("The mirror's credential helper under test (#1513)", .timeLimit(.minutes(1)))
struct VCSMirrorCredentialHelperTests {
    @Test("outside tests the helper is Iris's own executable, as before, for the release and the dev build alike")
    func productHelperUnchanged() {
        for exe in ["/Applications/Iris.app/Contents/MacOS/Iris", "/Applications/Iris Dev.app/Contents/MacOS/Iris Dev",
                    "/Users/someone/src/iris/.build/debug/iris"] {
            let pairs = VCSMirror.helperConfig(underTest: false, executable: exe)
            #expect(pairs.map(\.key) == ["credential.helper", "credential.helper", "credential.useHttpPath"], "\(exe)")
            #expect(pairs.map(\.value) == ["", "!\(PluginAuthRunner.shellQuoted(exe)) --git-credential-helper", "true"], "\(exe)")
        }
        #expect(VCSMirror.helperConfig(underTest: false, executable: nil).isEmpty)
    }

    @Test("under test the helper list is only emptied: nothing that could run, no executable named")
    func underTestNoHelper() throws {
        let pairs = VCSMirror.helperConfig()   // this process links XCTest, so the default is "under test"
        #expect(pairs.map(\.key) == ["credential.helper"] && pairs.map(\.value) == [""])
        let exe = try #require(Bundle.main.executablePath)
        #expect(!pairs.contains { $0.value.contains(exe) || $0.value.hasPrefix("!") })
    }

    @Test("a git asking for a credential with that config is refused at once, and starts no test runner", JudgedSandboxSkip.trait("VCSMirrorCredentialHelperTests.credentialAskFailsFast"))
    func credentialAskFailsFast() throws {
        let git = try #require(["/usr/bin/git", "/opt/homebrew/bin/git"].first { FileManager.default.isExecutableFile(atPath: $0) })
        let pairs = VCSMirror.helperConfig()
        var env = ["PATH": "/usr/bin:/bin", "HOME": FileManager.default.temporaryDirectory.path, "GIT_CONFIG_NOSYSTEM": "1",
                   "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_TERMINAL_PROMPT": "0", "GIT_ASKPASS": "/usr/bin/false",
                   "SSH_ASKPASS": "/usr/bin/false", "GIT_CONFIG_COUNT": String(pairs.count)]
        for (i, pair) in pairs.enumerated() { env["GIT_CONFIG_KEY_\(i)"] = pair.key; env["GIT_CONFIG_VALUE_\(i)"] = pair.value }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: git)
        process.arguments = ["credential", "fill"]
        process.environment = env
        let input = Pipe(), output = Pipe(), errors = Pipe()
        process.standardInput = input; process.standardOutput = output; process.standardError = errors
        let start = TestClock.now()
        try process.run()
        input.fileHandleForWriting.write(Data("protocol=https\nhost=github.com\npath=sackheads/iris.git\n\n".utf8))
        try input.fileHandleForWriting.close()
        let deadline = TestClock.deadline(10)
        while process.isRunning, TestClock.now() < deadline { usleep(20_000) }
        if process.isRunning { process.terminate() }
        process.waitUntilExit()

        #expect(TestClock.seconds(since: start) < 10, "refused fast, not waiting on a helper")
        #expect(process.terminationStatus != 0, "no credential came back")
        let said = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(!said.contains("password="))
        let runner = try #require(Bundle.main.executablePath)
        let spawned = try ProcessListing.children(of: ProcessInfo.processInfo.processIdentifier).filter { $0.contains(runner) }
        #expect(spawned.isEmpty, "no nested test runner: \(spawned)")
    }
}

/// The command lines of this process's live children, from `ps`, for the no-nested-runner check.
enum ProcessListing {
    static func children(of pid: Int32) throws -> [String] {
        let ps = Process()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-o", "pid=,ppid=,command=", "-g", String(getpgid(pid))]
        let out = Pipe()
        ps.standardOutput = out
        try ps.run()
        ps.waitUntilExit()
        // Children only: this process itself is the runner, and `ps` lists itself.
        return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .compactMap { line -> String? in
                let fields = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
                guard fields.count == 3, Int32(fields[1]) == pid else { return nil }
                return fields[2].hasPrefix("/bin/ps") ? nil : String(fields[2])
            }
    }
}
