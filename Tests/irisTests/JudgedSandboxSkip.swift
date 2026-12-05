import Foundation
import Testing
@testable import IrisKit

/// A test that needs what a judged run's sandbox denies (#1534 S4) skips itself under it: a skip, never a known issue,
/// which fails CI (#1348). CI and attended runs aren't sandboxed, so they still run all of it.
/// `JudgedSandboxSkipListTests` pins this list to its uses, so it can't quietly grow.
enum JudgedSandboxSkip {
    static let active = ProcessInfo.processInfo.environment[JudgedSandbox.environmentKey] == "1"

    /// Why each one skips. A key is a suite's type, or `Type.method` for a single test. A suite whose oracle needs
    /// what is denied skips whole: under the sandbox its "zero lookups" tests would pass without proving anything.
    static let reasons: [String: String] = [
        "LiveContainerNamesTests.deletesInParallelInTheirOwnGroups": "lists processes (ps)",
        "VCSMirrorCredentialHelperTests.credentialAskFailsFast": "lists processes",
        "VolatileDefaultsTests.removeVolatileCopyDeletesTheNamedPlist": "writes ~/Library/Preferences",
        "A2APeerTaskTests.approvedWriteLandsInRealScratch": "writes ~/Library/Caches",
        "RawHTMLSanitizerLiveOracleTests": "resolves names (DNS), and its oracle guards every test in it",
        "ViewerZeroLookupTests": "resolves names (DNS), and its sanity check guards every test in it",
        "ViewerZeroConnectionsTests": "resolves names (DNS), and its unblocked arm guards the rest",
        "JudgedSandboxTests": "runs sandbox-exec, which can't nest",
        "RoleSandboxTests": "runs sandbox-exec, which can't nest",
        "RoleGitOverridesTests": "its role rows run in the role sandbox, which can't nest",
        "ViewerContentRulesTests.compiles": "compiles a WebKit content rule list, which writes ~/Library/Caches",
        "ViewerContentRulesTests.documentURLLoadsUnderTheRuleList": "compiles a WebKit content rule list, which writes ~/Library/Caches",
        "ViewerDocumentInitiatedNavigationTests.metaRefreshToAppScheme": "compiles a WebKit content rule list, which writes ~/Library/Caches",
        "ViewerDocumentInitiatedNavigationTests.metaRefreshToHTTP": "compiles a WebKit content rule list, which writes ~/Library/Caches",
    ]

    static func trait(_ key: String) -> ConditionTrait {
        .disabled(if: active && reasons[key] != nil,
                  "judged sandbox (\(JudgedSandbox.environmentKey)=1): \(reasons[key] ?? "not listed")")
    }
}

@Suite("The judged sandbox's skip list (#1534 S4)")
struct JudgedSandboxSkipListTests {
    /// Every `JudgedSandboxSkip.trait("…")` in the tests, keyed by the declaration it sits on.
    private static func uses() throws -> [(key: String, declared: String)] {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" && $0.lastPathComponent != "JudgedSandboxSkip.swift" }
        let use = try Regex(#"JudgedSandboxSkip\.trait\("([^"]+)"\)"#)
        let type = try Regex(#"^\s*(?:final\s+)?(?:struct|class|enum)\s+(\w+)"#)
        let function = try Regex(#"^\s*(?:@\w+\s+)*(?:private\s+|nonisolated\s+)*func\s+(\w+)"#)
        // A suite is declared at the top level; a helper type nested inside it isn't the owner.
        let topLevelType = try Regex(#"^(?:final\s+)?(?:struct|class|enum)\s+(\w+)"#)
        var found: [(String, String)] = []
        for file in files {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            for (index, line) in lines.enumerated() {
                guard let match = line.firstMatch(of: use), let key = match.output[1].substring else { continue }
                // The declaration the trait sits on is the next type or func; a func's key is prefixed by the type
                // that holds it.
                for next in lines[index...] {
                    if let t = next.firstMatch(of: type), let name = t.output[1].substring {
                        found.append((String(key), String(name))); break
                    }
                    if let f = next.firstMatch(of: function), let name = f.output[1].substring {
                        let owner = lines[..<index].reversed().lazy.compactMap { $0.firstMatch(of: topLevelType)?.output[1].substring }.first
                        found.append((String(key), "\(owner.map(String.init) ?? "?").\(name)")); break
                    }
                }
            }
        }
        return found
    }

    @Test("the list is exactly the suites and tests ruled for #1534 S4")
    func listIsPinned() {
        #expect(Set(JudgedSandboxSkip.reasons.keys) == [
            "LiveContainerNamesTests.deletesInParallelInTheirOwnGroups",
            "VCSMirrorCredentialHelperTests.credentialAskFailsFast",
            "VolatileDefaultsTests.removeVolatileCopyDeletesTheNamedPlist",
            "RawHTMLSanitizerLiveOracleTests",
            "ViewerZeroLookupTests",
            "ViewerZeroConnectionsTests",
            "JudgedSandboxTests",
            "RoleSandboxTests",
            "RoleGitOverridesTests",
            "ViewerContentRulesTests.compiles",
            "ViewerContentRulesTests.documentURLLoadsUnderTheRuleList",
            "ViewerDocumentInitiatedNavigationTests.metaRefreshToAppScheme",
            "ViewerDocumentInitiatedNavigationTests.metaRefreshToHTTP",
            "A2APeerTaskTests.approvedWriteLandsInRealScratch",   // #931 B2b-1 (dev-3's review): the real ~/Library/Caches
        ])
    }

    @Test("every listed key is used once, on the declaration it names, and nothing unlisted is used")
    func usesMatchTheList() throws {
        let uses = try Self.uses()
        for use in uses {
            #expect(use.key == use.declared, "the trait for \(use.key) sits on \(use.declared)")
        }
        #expect(uses.map(\.key).sorted() == JudgedSandboxSkip.reasons.keys.sorted())
    }
}
