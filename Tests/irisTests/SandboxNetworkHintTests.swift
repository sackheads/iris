import Testing
import Foundation
@testable import IrisKit

/// #1635: a sandboxed run that isn't the owner's has no network since S3 (#1629), so when one of its commands fails on
/// the network the tool result says that's policy, not an outage. The owner's runs, a grant's own choice and a failure
/// that isn't a network one get no hint.
@Suite("a non-owner run's network failure says it's policy (#1635)", .timeLimit(.minutes(1)))
struct SandboxNetworkHintTests {
    /// The tool result of a sandboxed `run_command` whose command printed `output` and failed, or with `failed: false`
    /// exited 0.
    private func result(_ output: String, isOwner: Bool, grant: JobGrant? = nil, failed: Bool = true) async -> String {
        var executor = ToolExecutor()
        executor.sandboxSession = { _, _, _, _, _, _ in SandboxRun(output: output, failed: failed) }
        executor.isOwnerTurn = { _ in isOwner }
        return await executor.execute(name: "run_command", args: ["command": .string("curl https://example.com")], cwd: "/ws",
                                      conversationId: UUID(), useSandbox: true, grant: grant)
    }

    static let failures = [
        "curl: (6) Could not resolve host: example.com",
        "fatal: unable to access 'https://github.com/x/y.git/': Could not resolve host: github.com",
        "WARNING: Retrying ... NewConnectionError: Failed to establish a new connection: [Errno -3] Temporary failure in name resolution",
        "npm ERR! code EAI_AGAIN",
        "go: example.com/m: dial tcp: lookup proxy.golang.org: no such host",
        "ping: connect: Network is unreachable",
        "Err:1 http://archive.ubuntu.com/ubuntu noble InRelease\n  Temporary failure resolving 'archive.ubuntu.com'",
        "--2026-12-08--  https://example.com/\nResolving example.com... failed: Name or service not known.\nwget: unable to resolve host address 'example.com'",
    ]

    @Test("a non-owner run's failed fetch gets the hint", arguments: failures)
    func nonOwnerFailureHinted(_ output: String) async {
        let out = await result(output, isOwner: false)
        #expect(out.hasPrefix(output) && out.hasSuffix(ToolExecutor.networkPolicyHint), "\(out)")
    }

    @Test("the owner's run, a grant's off network, and a failure that isn't a network one get no hint")
    func noHintElsewhere() async {
        let failed = Self.failures[0]
        #expect(await result(failed, isOwner: true) == failed, "the owner's run has the network; its failure is a real one")
        #expect(await result(failed, isOwner: false, grant: JobGrant(network: false)) == failed, "the owner's grant chose it")
        for other in ["make: *** [all] Error 2", "curl: (7) Failed to connect to localhost port 8080: Connection refused", "Success",
                      // dev-3's review: Go's refusal to a service on the Mac, and C source that names the resolver.
                      "Get \"http://192.168.64.1:8080/\": dial tcp 192.168.64.1:8080: connect: connection refused",
                      "int rc = getaddrinfo(host, port, &hints, &res);"] {
            #expect(await result(other, isOwner: false) == other, "\(other)")
        }
    }

    @Test("a run that exited 0 gets no hint, whatever it printed: a grep, a log or a test's expected output (#1903)",
          arguments: failures + ["Sources/IrisKit/ToolExecutor.swift:1452: \"could not resolve host\", \"no such host\","])
    func successNotHinted(_ output: String) async {
        #expect(await result(output, isOwner: false, failed: false) == output, "exit 0")
        #expect(await result(output, isOwner: false, failed: true).hasSuffix(ToolExecutor.networkPolicyHint), "the same text, failed")
    }

    @Test("the hint names no setting or file and says to ask the owner")
    func wording() {
        let hint = ToolExecutor.networkPolicyHint
        #expect(hint.contains("isn't the owner's") && hint.contains("no internet") && hint.contains("isn't an outage"))
        // The review-minder's review: what won't help, what to do instead, and no one to ask (nothing grants it yet, #1634).
        #expect(hint.contains("won't help") && hint.contains("this step needs the internet and stop"))
        #expect(!hint.lowercased().contains("ask the owner"))
        #expect(!hint.contains("Settings") && !hint.contains(".json") && !hint.contains("grant"))
    }
}
