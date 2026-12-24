import Foundation
import Testing
@testable import IrisKit

/// #1861: `vcs` and `github_approve` follow Settings without a restart. The token, the allowed repos and the login are
/// read again on every Settings save; a change drops the identity check, and nothing is offered for the new values
/// until `GET /user` matches them. A plain owner-typed turn on a partly set-up install is told which piece is missing.
@Suite("GitHub tools follow Settings live (#1861)", .timeLimit(.minutes(1)))
@MainActor
struct GitHubLiveToolsTests {
    private static let token = "ghp_TestToken1234567890abcdef"

    private struct Rig {
        let config: ConfigManager
        let keychain: KeychainManager
        let model: GitHubSettingsModel
        let store: UserDefaults
        let name: String
        func teardown() {
            store.removePersistentDomain(forName: name)
            IrisDefaults.removeSuiteFile(named: name, in: IrisDefaults.preferencesDirectory)
        }
    }

    /// Nothing set up: an empty store and keychain, as a fresh install.
    private func rig() -> Rig {
        let name = "iris-1861-\(UUID().uuidString)"
        let store = UserDefaults(suiteName: name)!
        let keychain = KeychainManager(serviceSuffix: ".test-\(UUID().uuidString)", inMemory: true)
        let config = ConfigManager(store: store, guardedSecrets: keychain)
        return Rig(config: config, keychain: keychain, model: GitHubSettingsModel(config: config, keychain: keychain, transport: NoNetworkTransport()), store: store, name: name)
    }

    private struct User: GitHubTransport {
        let login: String
        var status = 200
        func send(_ request: URLRequest, bearer: String) async throws -> (Data, HTTPURLResponse) {
            let body: [String: Any] = status == 200 ? ["login": login, "id": 7] : ["message": "Bad credentials"]
            return (try JSONSerialization.data(withJSONObject: body),
                    HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }

    private func check(_ r: Rig, says login: String) async {
        _ = await GitHubIdentityMonitor.verify(config: r.config, keychain: r.keychain, transport: User(login: login))
    }

    private func setUp(_ r: Rig) {
        _ = r.model.saveToken(Self.token)
        _ = r.model.addRepo("sackheads/iris")
        _ = r.model.saveLogin("acme-bot")
    }

    @Test("unset, then set: configured at once, declared only once the check matches")
    func unsetSetMatchDeclared() async {
        let r = rig(); defer { r.teardown() }
        #expect(!r.config.githubToolsConfigured)
        setUp(r)
        #expect(r.config.githubConfigured && !r.config.githubToolsConfigured, "set, not yet checked: off")
        await check(r, says: "acme-bot")
        #expect(r.config.githubToolsConfigured, "set and matched: declared, with no relaunch")
    }

    @Test("a new login drops the tools until a check matches the new one, and the old account's match doesn't count")
    func loginChangeNeedsRematch() async {
        let r = rig(); defer { r.teardown() }
        setUp(r)
        await check(r, says: "acme-bot")
        _ = r.model.saveLogin("other-bot")
        #expect(!r.config.githubToolsConfigured && r.config.githubIdentity == nil, "the old match is gone at once")
        await check(r, says: "acme-bot")
        #expect(!r.config.githubToolsConfigured, "the token's account isn't the new login: still off")
        await check(r, says: "other-bot")
        #expect(r.config.githubToolsConfigured)
    }

    @Test("one token swapped for another, both present, drops the tools until a check matches the new one")
    func tokenSwapNeedsRematch() async {
        let r = rig(); defer { r.teardown() }
        setUp(r)
        await check(r, says: "acme-bot")
        _ = r.model.saveToken("ghp_AnotherToken0987654321fedcba")
        #expect(r.config.hasGitHubToken, "still a token: the presence didn't change")
        #expect(!r.config.githubToolsConfigured && r.config.githubIdentity == nil, "the old token's match is gone at once")
        await check(r, says: "acme-bot")
        #expect(r.config.githubToolsConfigured)
    }

    @Test("removing the token drops the tools at once, before any check")
    func tokenRemovalDropsAtOnce() async {
        let r = rig(); defer { r.teardown() }
        setUp(r)
        await check(r, says: "acme-bot")
        _ = r.model.clearToken()
        #expect(!r.config.githubToolsConfigured && !r.config.hasGitHubToken)
    }

    @Test("emptying the allowed repos drops the tools; putting one back offers them again on the same match, which asks only whose token it is")
    func reposChangeKeepsMatch() async {
        let r = rig(); defer { r.teardown() }
        setUp(r)
        await check(r, says: "acme-bot")
        _ = r.model.removeRepo("sackheads/iris")
        #expect(!r.config.githubToolsConfigured, "no repo to act on")
        _ = r.model.addRepo("sackheads/iris")
        #expect(r.config.githubToolsConfigured && r.config.githubIdentity == .match)
    }

    @Test("set up top to bottom, account, token and a check, then the first repo: the tools are on at once (the minder's review)")
    func firstRepoAfterVerifiedToken() async {
        let r = rig(); defer { r.teardown() }
        _ = r.model.saveLogin("acme-bot")
        _ = r.model.saveToken(Self.token)
        await check(r, says: "acme-bot")
        #expect(!r.config.githubToolsConfigured, "no repo yet")
        _ = r.model.addRepo("sackheads/iris")
        #expect(r.config.githubToolsConfigured, "the first turn after setup has vcs")
        #expect(r.config.githubToolsOffReason == nil)
    }

    @Test("a token gone from the Keychain behind the pane: its next re-read shows the check dropped, not the old green (the minder's review)")
    func paneShowsDroppedCheck() async {
        let r = rig(); defer { r.teardown() }
        setUp(r)
        await check(r, says: "acme-bot")
        r.model.refresh()
        #expect(r.model.identity == .match)
        r.keychain.replaceSecrets([:], service: KeychainManager.githubService)
        r.model.refresh()
        #expect(r.config.githubIdentity == nil && r.model.identity == .unchecked, "\(r.model.identity)")
    }

    @Test("a change lets the next turn's check start at once, not after the retry interval")
    func changeRearmsTheCheck() async {
        let r = rig(); defer { r.teardown() }
        setUp(r)
        let first = r.config.beginGitHubIdentityCheck(minInterval: GitHubIdentityMonitor.retryInterval)
        #expect(first != nil)
        if let first { r.config.finishGitHubIdentityCheck(first, .unverified("offline")) }
        #expect(r.config.beginGitHubIdentityCheck(minInterval: GitHubIdentityMonitor.retryInterval) == nil, "control: held back")
        _ = r.model.saveLogin("other-bot")
        #expect(r.config.beginGitHubIdentityCheck(minInterval: GitHubIdentityMonitor.retryInterval) != nil, "a change asks again now")
    }

    @Test("a re-read that changes nothing keeps a match: opening Settings doesn't turn the tools off")
    func unchangedRereadKeepsMatch() async {
        let r = rig(); defer { r.teardown() }
        setUp(r)
        await check(r, says: "acme-bot")
        r.model.refresh()
        #expect(r.config.githubToolsConfigured)
    }

    // MARK: the reason line

    @Test("a refused token (401) reads as not confirmed, never as a network problem (dev-2's review)")
    func refusedTokenReason() async {
        let r = rig(); defer { r.teardown() }
        setUp(r)
        _ = await GitHubIdentityMonitor.verify(config: r.config, keychain: r.keychain, transport: User(login: "", status: 401))
        guard case .unverified? = r.config.githubIdentity else { Issue.record("\(String(describing: r.config.githubIdentity))"); return }
        #expect(r.config.githubToolsOffReason
                == "GitHub tools are off: the identity check didn't confirm the token (it may be wrong or revoked, or GitHub may be unreachable); it's retried.")
        #expect(!r.config.githubToolsConfigured)
    }

    @Test("the reason names the missing piece in fixed words, is nil with nothing set up or with the tools on, and never names an unverified login")
    func reason() async {
        let r = rig(); defer { r.teardown() }
        #expect(r.config.githubToolsOffReason == nil, "nothing set up: nothing said (Invariant 6)")
        _ = r.model.saveToken(Self.token)
        #expect(r.config.githubToolsOffReason == "GitHub tools are off: allowed repos, account login not set.")
        _ = r.model.addRepo("sackheads/iris")
        #expect(r.config.githubToolsOffReason == "GitHub tools are off: account login not set.")
        _ = r.model.saveLogin("acme-bot")
        #expect(r.config.githubToolsOffReason == "GitHub tools are off: the identity check is pending.")
        await check(r, says: "someone-else")
        let failed = r.config.githubToolsOffReason ?? ""
        #expect(failed.contains("identity check failed") && !failed.contains("someone-else") && !failed.contains("acme-bot"))
        #expect(!failed.contains(Self.token))
        await check(r, says: "acme-bot")
        #expect(r.config.githubToolsOffReason == nil)
    }

    // MARK: what the turn carries

    private final class Recorder: LLMClientProtocol, @unchecked Sendable {
        private let lock = NSLock()
        private var texts: [String] = []
        var firstText: String { lock.withLock { texts.first ?? "" } }
        func generateContent(request: GeminiRequest, tier: ModelTier) async throws -> GeminiResponse {
            let text = request.contents.flatMap(\.parts).compactMap(\.text).joined(separator: "\n")
            lock.withLock { texts.append(text) }
            return GeminiResponse(candidates: [Candidate(content: Content(role: "model", parts: [Part(text: "ok")]))], usageMetadata: nil)
        }
    }

    private func turnText(source: String, role: String? = nil, loop: Bool = false, reason: String?) async throws -> String {
        let state = AppState(store: try ConversationStore.inMemory(), tier2Provisioning: .provisioned, tier3Provisioning: .provisioned,
                             createIfEmpty: false, emitLaunchNotices: false)
        let id = state.createNewConversation(isBackground: false, select: false)
        let idx = try #require(state.conversations.firstIndex { $0.id == id })
        state.conversations[idx].role = role
        if loop { state.conversations[idx].loop = ConversationLoop(prompt: "tick", intervalSeconds: 600, cap: 5, unattended: true) }
        let client = Recorder()
        let engine = IrisEngine(state: state, tier: .medium, client: client, retryDelays: [], protectionEnabled: false,
                                githubOffReason: { reason })
        await engine.processInput("hello", source: source, conversationId: id)
        return client.firstText
    }

    @Test("a plain owner-typed turn carries the line; a tick, a role's session and an unset install don't")
    func turnLine() async throws {
        let why = "GitHub tools are off: account login not set."
        #expect(try await turnText(source: "UI", reason: why).contains(why))
        #expect(try await !turnText(source: IrisEngine.loopSource, loop: true, reason: why).contains("GitHub tools are off"), "a tick")
        #expect(try await !turnText(source: "UI", role: "reviewer", reason: why).contains("GitHub tools are off"), "a role's session")
        #expect(try await !turnText(source: "UI", reason: nil).contains("GitHub tools are off"), "nothing set up")
    }
}
