import CryptoKit
import Foundation
import Testing
@testable import IrisKit

/// #1914: the identity check (#1184) verifies one token, but every call reads the stored token afresh, and another
/// process (`iris --set-github-token`) can replace it while Iris runs. The check keeps that token's SHA-256, and a call
/// whose token differs drops the match and refuses, so a swapped-in token never acts under the old token's check.
@Suite("GitHub: a token swapped in after the identity check (#1914)", .timeLimit(.minutes(1)))
struct GitHubTokenSwapTests {
    private static let first = "ghp_FirstToken1234567890abcdef"
    private static let second = "ghp_SecondToken0987654321fedcba"

    private struct Rig {
        let config: ConfigManager
        let keychain: KeychainManager
        let store: UserDefaults
        let transport: Recording
        var client: GitHubProxyClient {
            let config = config
            return GitHubProxyClient(keychain: keychain, isRepoAllowed: { $0 == "sackheads/iris" }, transport: transport,
                                     tokenRefusal: { config.gitHubTokenRefusal($0) })
        }
        func swap(to token: String) { keychain.replaceSecrets(["token": token], service: KeychainManager.githubService) }
    }

    /// GitHub: `GET /user` names acme-bot; anything else is an empty issue list. Records the bearer of every request.
    private final class Recording: GitHubTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var _sent: [(path: String, bearer: String)] = []
        var sent: [(path: String, bearer: String)] { lock.withLock { _sent } }
        func send(_ request: URLRequest, bearer: String) async throws -> (Data, HTTPURLResponse) {
            let path = request.url?.path ?? ""
            lock.withLock { _sent.append((path, bearer)) }
            let body: Any = path == "/user" ? ["login": "acme-bot", "id": 354191490] as [String: Any] : [] as [Any]
            return (try JSONSerialization.data(withJSONObject: body),
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    /// Configured (first token, one repo, login acme-bot) over its own store and keychain, and checked: a match.
    private func checked() async -> Rig {
        let name = "iris-1914-\(UUID().uuidString)"
        let store = UserDefaults(suiteName: name)!
        let keychain = KeychainManager(serviceSuffix: ".test-\(UUID().uuidString)", inMemory: true)
        keychain.replaceSecrets(["token": Self.first], service: KeychainManager.githubService)
        let seed = ConfigManager(store: store, guardedSecrets: keychain)
        seed.setGuardedBlob(.githubAllowedRepos, "[\"sackheads/iris\"]")
        seed.setGuardedBlob(.githubLogin, GitHubProxyClient.loginBlob("acme-bot"))
        let rig = Rig(config: ConfigManager(store: store, guardedSecrets: keychain), keychain: keychain, store: store,
                      transport: Recording())
        _ = await GitHubIdentityMonitor.verify(config: rig.config, keychain: keychain, transport: rig.transport)
        return rig
    }

    private func list(_ rig: Rig) async -> String {
        await rig.client.listIssues(repo: "sackheads/iris", state: "open", label: nil)
    }

    @Test("the checked token is used as before")
    func checkedTokenUsed() async {
        let rig = await checked()
        #expect(rig.config.githubToolsConfigured)
        #expect(await list(rig) != GitHubProxyClient.tokenChangedRefusal)
        #expect(rig.transport.sent.last.map { $0.path.hasSuffix("/issues") && $0.bearer == Self.first } == true)
    }

    @Test("a token swapped in from another process is refused, never sent, and the match is dropped for a re-check")
    func swapRefused() async {
        let rig = await checked()
        rig.swap(to: Self.second)
        let before = rig.transport.sent.count
        #expect(await list(rig) == GitHubProxyClient.tokenChangedRefusal)
        #expect(rig.transport.sent.count == before, "nothing was sent with the new token")
        #expect(rig.config.githubIdentity == nil && !rig.config.githubToolsConfigured && rig.config.githubAccountId == nil)
        #expect(GitHubIdentityMonitor.kickIfNeeded(config: rig.config, keychain: rig.keychain, transport: rig.transport) != nil,
                "rearmed: the next turn re-checks at once")
    }

    @Test("after the re-check passes for the new token, it's used")
    func newTokenUsedAfterRecheck() async {
        let rig = await checked()
        rig.swap(to: Self.second)
        #expect(await list(rig) == GitHubProxyClient.tokenChangedRefusal)
        #expect(await GitHubIdentityMonitor.verify(config: rig.config, keychain: rig.keychain, transport: rig.transport) == .match)
        #expect(rig.transport.sent.last.map { $0.path == "/user" && $0.bearer == Self.second } == true)
        #expect(await list(rig) != GitHubProxyClient.tokenChangedRefusal)
        #expect(rig.transport.sent.last.map { $0.path.hasSuffix("/issues") && $0.bearer == Self.second } == true)
    }

    @Test("a change made through Settings' path, then its re-check, never trips the refusal")
    func settingsChangeNotRefused() async {
        let rig = await checked()
        rig.config.changingGitHubIdentityInputs { rig.swap(to: Self.second) }
        #expect(await GitHubIdentityMonitor.verify(config: rig.config, keychain: rig.keychain, transport: rig.transport) == .match)
        #expect(await list(rig) != GitHubProxyClient.tokenChangedRefusal)
        #expect(rig.config.githubToolsConfigured)
    }

    @Test("later calls with the swapped token refuse too, without restarting the re-check they wait for")
    func burstKeepsTheRecheck() async throws {
        let rig = await checked()
        rig.swap(to: Self.second)
        #expect(await list(rig) == GitHubProxyClient.tokenChangedRefusal)
        let generation = try #require(rig.config.beginGitHubIdentityCheck())
        #expect(await list(rig) == GitHubProxyClient.tokenChangedRefusal, "still refused while the re-check runs")
        rig.config.finishGitHubIdentityCheck(generation, .match, accountId: 1,
                                             tokenFingerprint: ConfigManager.gitHubTokenFingerprint(Self.second))
        #expect(rig.config.githubIdentity == .match, "the in-flight re-check's answer was kept")
    }

    @Test("a role command's token (#1837) isn't handed on once swapped; the checked one is")
    func roleTokenChecked() async {
        let rig = await checked()
        #expect(GitHubProxyClient.checkedToken(keychain: rig.keychain, config: rig.config) == Self.first)
        rig.swap(to: Self.second)
        #expect(GitHubProxyClient.checkedToken(keychain: rig.keychain, config: rig.config) == nil)
        #expect(rig.config.githubIdentity == nil)
    }

    @Test("after a swap, a re-check that doesn't match the new token keeps it unused everywhere; a match control (dev-1's and dev-2's reviews)",
          arguments: [200, 503, nil] as [Int?])
    func swappedTokenUnusedUnlessMatched(_ status: Int?) async throws {
        let rig = await checked()
        rig.swap(to: Self.second)
        #expect(await list(rig) == GitHubProxyClient.tokenChangedRefusal)
        let other = Other(status: status ?? 200, login: status == nil ? "acme-bot" : "someone-else")
        let result = try #require(await GitHubIdentityMonitor.verify(config: rig.config, keychain: rig.keychain, transport: other))
        let role = GitHubProxyClient.checkedToken(keychain: rig.keychain, config: rig.config)
        let helper = GitCredentialHelperCLI.respond(fields: ["protocol": "https", "host": "github.com", "path": "sackheads/iris.git"],
                                                    keychain: rig.keychain, login: "acme-bot", isRepoAllowed: { _ in true },
                                                    expectedFingerprint: rig.config.gitHubCredentialFingerprint)
        let before = rig.transport.sent.count
        let listed = await list(rig)
        if status == nil {
            #expect(result == .match && role == Self.second && helper.contains("password=\(Self.second)"))
            #expect(listed != GitHubProxyClient.tokenUnconfirmedRefusal && rig.transport.sent.count == before + 1, "the control")
        } else {
            #expect(result != .match, "\(result)")
            #expect(role == nil && helper.isEmpty, "a role command and git get nothing")
            #expect(listed == GitHubProxyClient.tokenUnconfirmedRefusal && rig.transport.sent.count == before, "nothing sent")
        }
    }

    /// GitHub's `GET /user` naming `login`, or failing with `status`.
    private struct Other: GitHubTransport {
        let status: Int
        let login: String
        func send(_ request: URLRequest, bearer: String) async throws -> (Data, HTTPURLResponse) {
            (try JSONSerialization.data(withJSONObject: ["login": login, "id": 7]),
             HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }

    @Test("before any check has run, a token isn't refused: nothing is offered then that this guards")
    func uncheckedNotRefused() {
        let config = ConfigManager(store: UserDefaults(suiteName: "iris-1914u-\(UUID().uuidString)")!,
                                   guardedSecrets: KeychainManager(serviceSuffix: ".test-\(UUID().uuidString)", inMemory: true))
        #expect(config.gitHubTokenRefusal(Self.first) == nil && config.gitHubCredentialFingerprint == nil)
    }

    @Test("only a SHA-256 of the token is kept, in memory: never the token, and nothing is written to the settings")
    func noTokenStored() async {
        let rig = await checked()
        let hex = rig.config.gitHubCredentialFingerprint
        #expect(hex == GitCredentialHelperCLI.hex(Data(SHA256.hash(data: Data(Self.first.utf8)))))
        #expect(hex?.contains(Self.first) == false)
        let written = rig.store.dictionaryRepresentation().map { "\($0.key)=\($0.value)" }.joined(separator: "\n")
        #expect(!written.contains(Self.first) && !written.contains(hex ?? "?"))
    }

    @Test("the git credential helper answers only for the token whose fingerprint Iris passed it")
    func helperChecksFingerprint() {
        let keychain = KeychainManager(serviceSuffix: ".test-\(UUID().uuidString)", inMemory: true)
        keychain.replaceSecrets(["token": Self.second], service: KeychainManager.githubService)
        let fields = ["protocol": "https", "host": "github.com", "path": "sackheads/iris.git"]
        func respond(_ expected: String?) -> String {
            GitCredentialHelperCLI.respond(fields: fields, keychain: keychain, login: "acme-bot",
                                           isRepoAllowed: { $0 == "sackheads/iris" }, expectedFingerprint: expected)
        }
        #expect(respond(GitCredentialHelperCLI.hex(ConfigManager.gitHubTokenFingerprint(Self.first))) == "", "swapped: nothing")
        #expect(respond(GitCredentialHelperCLI.hex(ConfigManager.gitHubTokenFingerprint(Self.second))).contains("password=\(Self.second)"))
        #expect(respond(nil).contains("password="), "no fingerprint passed: as before")
    }
}
