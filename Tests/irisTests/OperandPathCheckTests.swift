import Foundation
import Testing
@testable import IrisKit

/// Every word a host read could open as a file gets the secret-path check, however it's spelled.
@Suite("operand parsing: every operand of a host read gets the secret-path check")
struct OperandPathCheckTests {
    /// A home of its own: a workspace `proj` with plain folders `-x` and `x`, a hidden folder and `Library`.
    private static func fixture() throws -> (home: URL, ws: URL, host: ReadOnlyCommand.HostLookup) {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent("iris-operands-\(UUID().uuidString)").resolvingSymlinksInPath()
        let ws = home.appendingPathComponent("proj")
        for dir in ["proj/-x", "proj/x/a=b", ".hidden", "Library"] {
            try fm.createDirectory(at: home.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        try "a".write(to: ws.appendingPathComponent("plain"), atomically: true, encoding: .utf8)
        let host = ReadOnlyCommand.HostLookup(path: "/bin:/usr/bin", cwd: ws.path, home: home.path, writableRoots: [],
                                              isExecutable: { _ in true })
        return (home, ws, host)
    }

    private static func gate(_ command: String, ws: URL, host: ReadOnlyCommand.HostLookup) -> ReadOnlyCommand.VibecopGate {
        ReadOnlyCommand.vibecopGate(toolName: "run_command", details: command, inSandbox: false, isOwner: true,
                                    cwd: ws.path, workspace: ws.path, lookup: host)
    }

    /// Each names a file outside the workspace that asks when named plainly.
    static let rows: [String] = [
        "cat -- -x/../../.hidden/n", "cat -- -x/../../Library/n",
        "head -n 5 -- -x/../../.hidden/n", "head -n 5 -- -x/../../Library/n",
        "grep -e k -- -x/../../.hidden/n", "grep -e k -- -x/../../Library/n",
        "grep -fx/../../.hidden/n plain", "grep -fx/../../Library/n plain",
        // An attached value with no path character is still judged as a path.
        "grep -fid_rsa plain",
        // An attached value holding a `=` is judged whole, not only past the `=` (dev-1's review).
        "grep -fx/a=b/../../../.hidden/n plain",
    ]

    @Test("each operand form asks, as the plain path does", arguments: rows)
    func asks(_ command: String) throws {
        let (home, ws, host) = try Self.fixture()
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(Self.gate("cat ../.hidden/n", ws: ws, host: host) == .ask, "control: the plain path asks")
        #expect(Self.gate(command, ws: ws, host: host) == .ask, "\(command)")
    }

    @Test("an operand after -- that looks like an option asks, whatever it names")
    func optionShapedOperandAsks() {
        // Fail-closed, apart from the path check: even a workspace file of that shape.
        #expect(!ReadOnlyCommand.isReadOnly("cat -- -plain"))
        #expect(!ReadOnlyCommand.isReadOnly("head -n 5 -- -plain"))
        #expect(ReadOnlyCommand.isReadOnly("cat -- plain") && ReadOnlyCommand.isReadOnly("cat -- -"), "control")
    }

    @Test("rg lists none of its options that take a file or run a program")
    func rgTakesNoFile() {
        let rg = ReadOnlyCommand.programs["rg"]!
        for args in [["-f", "x"], ["-fx"], ["--file", "x"], ["--file=x"], ["--ignore-file", "x"], ["--ignore-file=x"], ["--pre=x"], ["--pre", "x"]] {
            #expect(!ReadOnlyCommand.flagsAllowed(args + ["p"], rg), "\(args)")
        }
    }

    @Test("an ordinary operand in the workspace, after -- or attached, still runs silently")
    func controls() throws {
        let (home, ws, host) = try Self.fixture()
        defer { try? FileManager.default.removeItem(at: home) }
        for command in ["cat -- plain", "grep -e a -- plain", "grep -fplain plain", "grep -f plain plain", "cat - plain"] {
            #expect(Self.gate(command, ws: ws, host: host) == .runRestricted(path: ["/bin", "/usr/bin"]), "\(command)")
        }
    }
}
