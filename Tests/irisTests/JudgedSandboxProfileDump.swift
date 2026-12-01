import Foundation
import Testing
@testable import IrisKit

/// Opt-in, like `IRIS_REAL_VM`: writes the role sandbox's profile, as the code builds it, to the file
/// `IRIS_DUMP_JUDGED_PROFILE` names, so a whole-suite run inside the profile uses that and not a hand copy (#1534 S4;
/// the command is in AGENTS.md). It can't drift from what `ToolExecutor.roleBox` runs.
@Suite("The role sandbox's profile, written out on request",
       .enabled(if: ProcessInfo.processInfo.environment["IRIS_DUMP_JUDGED_PROFILE"] != nil, "opt-in: IRIS_DUMP_JUDGED_PROFILE=<file>"))
struct JudgedSandboxProfileDump {
    @Test("writes JudgedSandbox.profile() to IRIS_DUMP_JUDGED_PROFILE")
    func dump() throws {
        let path = try #require(ProcessInfo.processInfo.environment["IRIS_DUMP_JUDGED_PROFILE"])
        try JudgedSandbox.profile().write(toFile: path, atomically: true, encoding: .utf8)
        #expect(try String(contentsOfFile: path, encoding: .utf8) == JudgedSandbox.profile())
    }
}
