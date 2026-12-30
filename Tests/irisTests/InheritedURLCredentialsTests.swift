import Foundation
import Testing
@testable import IrisKit

/// #1844: what a process Iris starts for a model inherits keeps a variable whose value is a URL, but not the credentials
/// in it: a role command and `delegate_external`'s child get the one strip (`ToolExecutor.inheritedEnvironment`). A hook,
/// the owner's own script, keeps its narrower strip (I-460).
@Suite("An inherited URL keeps its host, not its credentials; roles and delegates share one strip, hooks keep theirs (#1844)")
struct InheritedURLCredentialsTests {
    /// (value, what's inherited). Spelled out, not computed, so a change to the rule shows as a row.
    static let rows: [(String, String)] = [
        // Another scheme with a password: the password goes, the user stays.
        ("postgres://app:s3cret@db.example:5432/app", "postgres://app@db.example:5432/app"),
        ("redis://:s3cret@cache.internal:6379/0", "redis://cache.internal:6379/0"),
        ("mongodb+srv://app:p%40ss@cluster0.example.net/db?retryWrites=true", "mongodb+srv://app@cluster0.example.net/db?retryWrites=true"),
        ("amqp://guest:guest@[::1]:5672/vhost", "amqp://guest@[::1]:5672/vhost"),
        ("ssh://git:hunter2@host.example/repo.git", "ssh://git@host.example/repo.git"),
        // A password holding a raw @: everything to the authority's last @ goes.
        ("postgres://app:p@ss@db.example/app", "postgres://app@db.example/app"),
        // http(s) and +http(s): the whole userinfo, a bare user (a token) included.
        ("https://__token__:pypi-AgEIcHlwaS5vcmc@pypi.example/simple", "https://pypi.example/simple"),
        ("https://ghp_abcdefghijklmnopqrstuvwxyz0123456789@github.com/o/r.git", "https://github.com/o/r.git"),
        ("http://u:p%3Ass@[2001:db8::1]:8080/x", "http://[2001:db8::1]:8080/x"),
        ("git+https://tok123@github.com/o/r@v1.0#egg=r", "git+https://github.com/o/r@v1.0#egg=r"),
        ("HTTPS://User:Pw@Proxy.Example:3128", "HTTPS://Proxy.Example:3128"),
        ("wss://tok123@stream.example/feed", "wss://stream.example/feed"),
        // `,` and `;` may be in a password, so a list joined by them loses a stretch to the next @: the safe side (dev-2).
        ("https://u:p,w;x@host.example/", "https://host.example/"),
        ("https://pypi.org,admin@corp.com", "https://corp.com"),
        ("http://proxyuser:proxypass@proxy.corp:3128", "http://proxy.corp:3128"),
        // Two URLs in one value (pip's extra index takes a list).
        ("https://a:1@one.example/simple https://b:2@two.example/simple", "https://one.example/simple https://two.example/simple"),
        // Left as written: a bare user on another scheme, no userinfo, and what isn't a URL.
        ("ssh://git@github.com/o/r.git", "ssh://git@github.com/o/r.git"),
        ("postgres://alice@db.example/app", "postgres://alice@db.example/app"),
        ("http://[::1]:8080/", "http://[::1]:8080/"),
        ("https://host.example/a@b", "https://host.example/a@b"),
        ("https://host.example/?to=a@b", "https://host.example/?to=a@b"),
        ("alice@example.com", "alice@example.com"),
        ("git@github.com:o/r.git", "git@github.com:o/r.git"),
        ("localhost,127.0.0.1,.internal", "localhost,127.0.0.1,.internal"),
        // Out of scope, said in the PR: a token in a query string isn't looked for.
        ("https://host.example/x?access_token=abc", "https://host.example/x?access_token=abc"),
        // Also out of scope (dev-3): a raw /, ? or # in a password ends the authority, and another scheme's bare user stays.
        ("https://u:ab/cd@h.example/", "https://u:ab/cd@h.example/"),
        ("socks5://tok@proxy.example:1080", "socks5://tok@proxy.example:1080"),
    ]

    @Test("each value keeps its host and loses its credentials, by the table", arguments: rows)
    func strips(_ row: (String, String)) {
        #expect(ToolExecutor.withoutURLCredentials(row.0) == row.1, "\(row.0)")
    }

    /// Every way a process inherits Iris's environment, by name.
    private func paths(_ base: [String: String]) throws -> [(String, [String: String])] {
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("iris-1844-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: made) }
        let shims = FileManager.default.temporaryDirectory.appendingPathComponent("iris-1844-shims-\(UUID().uuidString)")
        let spawned = (executable: "/bin/zsh", arguments: ["-f", "-c", "true"], environment: base)
        guard case .boxed(let spawn, let run) = ToolExecutor.roleBox(spawned, workspace: IrisPaths.realPath(made.path),
                                                                      routingPath: nil, shims: shims) else {
            Issue.record("the role box refused"); return []
        }
        try? FileManager.default.removeItem(at: run)
        return [("role", spawn.environment), ("delegate", ExternalHarness.childEnvironment(base: base))]
    }

    @Test("a role command and delegate_external's child get the same value for every row")
    func pathsAgree() throws {
        var base = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory()]
        for (i, row) in Self.rows.enumerated() { base["IRIS_1844_URL_\(i)"] = row.0 }
        let all = try paths(base)
        #expect(all.count == 2)
        for (name, env) in all {
            for (i, row) in Self.rows.enumerated() {
                #expect(env["IRIS_1844_URL_\(i)"] == row.1, "\(name): \(row.0) became \(env["IRIS_1844_URL_\(i)"] ?? "nil")")
            }
        }
    }

    /// What `HookManager.sensitiveEnvKeys` stripped before it joined the shared list, spelled out (dev-1's parity rows).
    static let hookKeys = ["ANTHROPIC_API_KEY", "OPENAI_API_KEY", "GEMINI_API_KEY", "GOOGLE_CLIENT_ID", "GOOGLE_CLIENT_SECRET",
                           "GOOGLE_ACCESS_TOKEN", "GOOGLE_REFRESH_TOKEN"]

    @Test("every key hooks strip is stripped from hooks, roles and delegates alike", arguments: hookKeys)
    func hookParity(_ key: String) throws {
        #expect(ToolExecutor.isInheritedSecretName(key), "\(key) is named a secret")
        #expect(HookManager.sensitiveEnvKeys.sorted() == Self.hookKeys.sorted(), "hooks' list is the 7 keys")
        let base = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), key: "value-of-\(key)"]
        for (name, env) in try paths(base) + [("hook", HookManager.hookEnvironment(base))] {
            #expect(env[key] == nil, "\(name) inherited \(key)")
        }
    }

    @Test("a hook process keeps what its owner may need: another token and a URL's credentials arrive, a provider key doesn't (I-460)")
    func hookProcessKeepsTheOwnersVariables() async throws {
        let base = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "GITHUB_TOKEN": "ghp_hooktoken",
                    "ANTHROPIC_API_KEY": "sk-ant-hookkey", "SLACK_TOKEN": "xoxb-hookslack",
                    "HTTPS_PROXY": "http://proxyuser:proxypass@proxy.corp:3128",
                    "IRIS_1844_URL": "https://u:pw@index.example/simple", "IRIS_1844_PLAIN": "kept"]
        let outcome = await HookManager.runHookProcess(executable: "/usr/bin/env", arguments: [], payload: nil,
                                                       timeoutSeconds: 10, base: base)
        guard case .success(let output) = outcome else { Issue.record("the hook didn't run: \(outcome)"); return }
        let seen = String(decoding: output.stdout, as: UTF8.self)
        #expect(seen.contains("GITHUB_TOKEN=ghp_hooktoken\n"), "another token reaches the owner's hook")
        #expect(seen.contains("IRIS_1844_URL=https://u:pw@index.example/simple\n"), "a URL's credentials reach it too")
        #expect(seen.contains("SLACK_TOKEN=xoxb-hookslack\n"), "the planner's case: an inherited SLACK_TOKEN")
        #expect(seen.contains("HTTPS_PROXY=http://proxyuser:proxypass@proxy.corp:3128\n"), "and a credentialed proxy URL")
        #expect(!seen.contains("ANTHROPIC_API_KEY") && !seen.contains("sk-ant-hookkey"), "a provider key doesn't")
        #expect(seen.contains("IRIS_1844_PLAIN=kept\n"), "the control: a plain variable arrives")
    }

    @Test("the control: a plain variable reaches a role and a delegate as it was")
    func plainKept() throws {
        for (name, env) in try paths(["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "IRIS_1844_PLAIN": "kept as is"]) {
            #expect(env["IRIS_1844_PLAIN"] == "kept as is", "\(name)")
        }
    }
}
