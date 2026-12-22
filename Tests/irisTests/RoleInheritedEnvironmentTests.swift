import Foundation
import Testing
@testable import IrisKit

/// A role command never inherits anything named like a secret from the app's own environment: a run the judge didn't
/// approve (an Inbox "Run it", an allowlist rule) keeps the app's whole environment, so a dev build started from a
/// terminal handed that terminal's tokens and keys to its role sessions' commands. `roleBox` drops them before the box;
/// a toolchain's own variables still arrive. Nothing here runs `sandbox-exec`.
@Suite("A role command inherits no secret-shaped variable from the app")
struct RoleInheritedEnvironmentTests {
    /// Spelled out here, not read from the pattern lists, so a pattern dropped from those is caught.
    private static let dropped = ["GH_TOKEN", "GITHUB_TOKEN", "GH_ENTERPRISE_TOKEN", "NPM_TOKEN", "SLACK_BOT_TOKEN", "TOKEN",
                                  "ANTHROPIC_API_KEY", "OPENAI_API_KEY", "GEMINI_APIKEY", "api_key",
                                  "CLIENT_SECRET", "AWS_SECRET_ACCESS_KEY", "AWS_ACCESS_KEY_ID", "AWS_SESSION_TOKEN", "AWS_PROFILE",
                                  "DB_PASSWORD", "SMTP_PASSWD", "PGPASSWORD", "MYSQL_PWD", "DATABASE_URL",
                                  "GOOGLE_APPLICATION_CREDENTIALS", "AZURE_CREDENTIAL", "DEPLOY_PRIVATE_KEY", "STRIPE_SECRET_KEY",
                                  "MINIO_ACCESS_KEY", "GH_CONFIG_DIR", "GH_HOST"]
    /// A toolchain's and git's own, and names that only contain a pattern's word.
    private static let kept = ["PATH", "HOME", "LANG", "LC_ALL", "TMPDIR", "DEVELOPER_DIR", "SDKROOT", "CC", "SWIFTPM_ENABLE_PLUGINS",
                               "GIT_ASKPASS", "SSH_ASKPASS", "GIT_TERMINAL_PROMPT", "GIT_CONFIG_COUNT", "GIT_CONFIG_KEY_0",
                               "GIT_CONFIG_VALUE_0", "IRIS_SANDBOXED", "TOKENIZERS_PARALLELISM", "PASSWORD_STORE_DIR",
                               "MY_SECRETARY", "AWSOME_FLAG"]

    @Test("the pattern list names every secret-shaped variable and leaves a toolchain's own alone")
    func patterns() {
        for name in Self.dropped { #expect(ToolExecutor.isInheritedSecretName(name), "\(name) is kept") }
        for name in Self.kept { #expect(!ToolExecutor.isInheritedSecretName(name), "\(name) is dropped") }
    }

    @Test("roleBox drops them all from what a role command runs with, and keeps the rest")
    func roleBoxDropsThem() throws {
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("iris-inherited-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: made) }
        let shims = FileManager.default.temporaryDirectory.appendingPathComponent("iris-inherited-shims-\(UUID().uuidString)")
        var inherited: [String: String] = [:]
        for name in Self.dropped + Self.kept { inherited[name] = "inherited-\(name)" }
        inherited["PATH"] = "/usr/bin:/bin"
        let spawned = (executable: "/bin/zsh", arguments: ["-f", "-c", "true"], environment: inherited)

        guard case .boxed(let spawn, let run) = ToolExecutor.roleBox(spawned, workspace: IrisPaths.realPath(made.path),
                                                                      routingPath: nil, shims: shims) else {
            Issue.record("the role box refused"); return
        }
        defer { try? FileManager.default.removeItem(at: run) }
        for name in Self.dropped { #expect(spawn.environment[name] == nil, "\(name) reached the role command") }
        // PATH, TMPDIR and the sandbox marker are the box's own, and the git config keys carry the role's overrides too.
        for name in Self.kept where !["PATH", "TMPDIR", "IRIS_SANDBOXED"].contains(name) && !name.hasPrefix("GIT_CONFIG_") {
            #expect(spawn.environment[name] == "inherited-\(name)", "\(name) didn't arrive")
        }
    }
}
