import Foundation
import SwiftUI
import CryptoKit

public enum LLMProvider: String, CaseIterable, Identifiable, Sendable {
    case gemini = "Gemini"
    case anthropic = "Anthropic"
    case openai = "OpenAI"
    
    public var id: String { rawValue }
}

public enum GeminiAuthMode: String, CaseIterable, Identifiable, Sendable {
    case apiKey = "API Key"
    case adc = "Application Default Credentials (ADC)"

    public var id: String { rawValue }
}

/// How the Anthropic provider authenticates (#181). `vertex` calls Claude models hosted in a
/// Google Cloud project through Vertex AI with Application Default Credentials, the same `gcloud`
/// login the Gemini ADC mode uses; the provider, tiers and tools stay Anthropic's.
public enum AnthropicAuthMode: String, CaseIterable, Identifiable, Sendable {
    case apiKey = "API Key"
    case vertex = "Vertex AI (ADC)"

    public var id: String { rawValue }
}

/// Settings' "Archive idle sessions" row (#231): days a session goes untouched before the sweep
/// archives it. On at 14 by default (Brian's ruling), so the peer set stays bounded without
/// depending on anyone archiving by hand.
enum AutoArchiveDays: Int, CaseIterable, Sendable {
    case never = 0, week = 7, twoWeeks = 14, month = 30, quarter = 90
}

/// Settings' "Notifications" row (D6 decision 7).
enum NotificationMode: String, CaseIterable, Sendable {
    case off, needsAttention
}

/// Records each resolution of `ConfigManager.shared` inside a task tree, so a test can prove a
/// path never reaches it (#805): resolving it reads the secrets item, which asks for Keychain
/// access, and the home's settings, which `iris --eval` must never use. A task-local reaches child
/// and unstructured tasks, but not a `Task.detached` or a dispatch hop: a resolution there goes
/// unrecorded, so a clean count proves only the structured path.
final class ConfigManagerAccess: @unchecked Sendable {
    @TaskLocal static var recorder: ConfigManagerAccess?
    private let lock = NSLock()
    private var resolved = 0
    var count: Int { lock.withLock { resolved } }
    func record() { lock.withLock { resolved += 1 } }
}

@Observable
class ConfigManager: @unchecked Sendable {
    @ObservationIgnored private static let sharedInstance = ConfigManager()
    static var shared: ConfigManager {
        ConfigManagerAccess.recorder?.record()
        return sharedInstance
    }

    /// The suite this instance was constructed with. `nil` — what `shared` and every production
    /// call site get — means "whatever `IrisDefaults` resolves at the moment of the write".
    @ObservationIgnored private let storeOverride: UserDefaults?

    /// Where the guarded settings (#678) live: the secrets item. Nil only for a test's manager
    /// over its own suite that passes no keychain, which keeps them in that suite as before.
    @ObservationIgnored let guardedKeychain: KeychainManager?
    /// The three GitHub inputs (#966, #1184), read at launch and again whenever Settings saves one
    /// (`noteGitHubInputs`, #1861), never per turn: a per-turn Keychain read risked re-triggering the
    /// `.dev` SecurityAgent prompt every turn (#578). Under `githubInputsLock`: a turn reads them from
    /// any thread. A value the headless CLI setter writes is another process's: the repos and the login reach this one
    /// at its next launch (this process caches the item, `secretsSnapshot`), but the token is read from the Keychain on
    /// each call. A re-read here compares presence, and one token swapped for another is present either way, so it's each
    /// use that compares the token with the one the identity check ran with (`gitHubTokenRefusal`, #1914).
    @ObservationIgnored private let githubInputsLock = NSLock()
    @ObservationIgnored private var githubInputs: (token: Bool, repos: Bool, login: Bool)
    /// Whether the GitHub account's PAT is present.
    var hasGitHubToken: Bool { githubInputsLock.withLock { githubInputs.token } }
    /// Whether the allowed-repos list holds at least one repo.
    var hasGitHubAllowedRepos: Bool { githubInputsLock.withLock { githubInputs.repos } }
    /// Whether a valid account login is set: who the tools act as and sign commits as.
    var hasGitHubLogin: Bool { githubInputsLock.withLock { githubInputs.login } }
    /// A token to act with, a repo to act on and the account's login, as last read.
    var githubConfigured: Bool { githubInputsLock.withLock { githubInputs.token && githubInputs.repos && githubInputs.login } }

    /// Settings saved or re-read the GitHub inputs (#1861): the token's presence as it just read it, and the guarded
    /// list and login read here. A token or login appearing or going drops the identity check, so nothing is declared
    /// for them until `GET /user` matches, and lets the next turn ask at once rather than after `retryInterval`. The
    /// repos don't: `GET /user` asks only whose token it is, so a match stands across a repo change, and the first repo
    /// added after a verified token offers the tools at once (the minder's review). A swap of one token or login for
    /// another goes through `changingGitHubIdentityInputs`, which drops it whatever this sees.
    func noteGitHubInputs(tokenPresent: Bool) {
        let now = (token: tokenPresent, repos: !allowedGitHubRepos().isEmpty, login: githubLogin() != nil)
        // The match goes first: a turn between the two steps sees the old inputs or the new ones, never either with a
        // match that was for something else.
        if githubInputsLock.withLock({ githubInputs.token != now.token || githubInputs.login != now.login }) {
            invalidateGitHubIdentity(rearm: true)
        }
        githubInputsLock.withLock { githubInputs = now }
    }
    /// What declares the `github_*` tools (Invariant 6): the three above AND a `GET /user` that named
    /// the configured login (#1184). With any missing the tools can only refuse, or would act as the
    /// wrong account, so they are not offered. The identity part is not fixed at launch: it starts
    /// unchecked (tools off), is set by `GitHubIdentityMonitor` off the launch path, and is cleared at
    /// once by any change to the token or login.
    var githubToolsConfigured: Bool { githubConfigured && githubIdentity == .match }

    /// Why the GitHub tools aren't offered on an install that has some of GitHub set up (#1861), in fixed words, or nil
    /// when they are offered or nothing is set up (Invariant 6: an unconnected install pays nothing). Never the token,
    /// and never a login the check didn't verify.
    var githubToolsOffReason: String? {
        let (token, repos, login) = githubInputsLock.withLock { githubInputs }
        guard token || repos || login else { return nil }
        let missing = [(token, "token"), (repos, "allowed repos"), (login, "account login")].filter { !$0.0 }.map(\.1)
        if !missing.isEmpty { return "GitHub tools are off: \(missing.joined(separator: ", ")) not set." }
        switch githubIdentity {
        case .match?: return nil
        case nil: return "GitHub tools are off: the identity check is pending."
        case .mismatch?: return "GitHub tools are off: the identity check failed (the token isn't the configured account's)."
        // One sentence for every `.unverified` (dev-2's review): GitHub refusing the token (a 401), an answer that named no
        // account, the network and a cancelled check all land here, so no cause is named.
        case .unverified?: return "GitHub tools are off: the identity check didn't confirm the token (it may be wrong or revoked, or GitHub may be unreachable); it's retried."
        }
    }

    // MARK: GitHub identity check state (#1184)

    /// Not observed: read per turn from any thread, under `identityLock`.
    @ObservationIgnored private let identityLock = NSLock()
    @ObservationIgnored private var identityState: GitHubProxyClient.IdentityCheck?
    @ObservationIgnored private var identityAccountId: Int?
    @ObservationIgnored private var identityGeneration = 0
    @ObservationIgnored private var identityInFlight = false
    @ObservationIgnored private var identityLastAttempt: TimeInterval?
    @ObservationIgnored private var identityRefusals = 0
    /// #1914: the SHA-256 of the token the last recorded check ran with, never the token. Kept across an invalidate, so
    /// a different token stays refused until a check has run with it.
    @ObservationIgnored private var identityTokenFingerprint: Data?
    /// #1914 (Brian's review): runs once a use finds the stored token swapped and drops the match, so the re-check starts
    /// then rather than at the next turn's `getTools`, which would offer that turn no GitHub tools. The app sets it to
    /// `GitHubIdentityMonitor.kickIfNeeded`; nil, a test's own config, starts nothing.
    @ObservationIgnored var onGitHubTokenSwap: (@Sendable () -> Void)?

    /// What `GET /user` last said for the current token and login, or nil when it has not been
    /// checked (or the token or login changed since). Only `.match` offers the tools.
    var githubIdentity: GitHubProxyClient.IdentityCheck? { identityLock.withLock { identityState } }

    /// The account's numeric id, as `GET /user` returned it alongside the match (#1188), for
    /// `commitIdentity`'s noreply address. nil whenever `githubIdentity` isn't `.match` -- never a
    /// stale id surviving a mismatch or an invalidate.
    var githubAccountId: Int? {
        identityLock.withLock { identityState == .match ? identityAccountId : nil }
    }

    /// Drops what is known and refuses any check already in flight: the token or login it started with
    /// is no longer the stored pair, so its answer would be about something else.
    /// `rearm`: the inputs changed, so the next check isn't held back by the last attempt's `retryInterval`.
    func invalidateGitHubIdentity(rearm: Bool = false) {
        identityLock.withLock { dropIdentityLocked(rearm: rearm) }
    }

    private func dropIdentityLocked(rearm: Bool) {
        identityGeneration += 1
        identityState = nil
        identityAccountId = nil
        identityInFlight = false
        if rearm { identityLastAttempt = nil }
    }

    /// #1914: what `VCSMirror` passes the credential helper: the hex SHA-256 of the token the check matched, `none` once a
    /// check recorded a token it didn't match (so the helper answers for none), nil before any check.
    var gitHubCredentialFingerprint: String? {
        identityLock.withLock {
            identityTokenFingerprint.map { identityState == .match ? GitCredentialHelperCLI.hex($0) : "none" }
        }
    }

    /// #1914: the only form of the token the identity check keeps.
    static func gitHubTokenFingerprint(_ token: String) -> Data { Data(SHA256.hash(data: Data(token.utf8))) }

    /// #1914: why `token`, as a call just read it, mayn't be used, or nil. Once a check has recorded a token, only that
    /// token, with a match, is used (dev-1's and dev-2's reviews): a mismatch, an unverified answer or a re-check still
    /// running refuses too. Another process can replace the stored token (`iris --set-github-token`) without this one
    /// hearing of it, so a different one also drops what the check found, rearmed for the next turn's `kickIfNeeded`;
    /// dropped only while something is known, so a burst of calls doesn't restart the re-check they wait for. Nil before
    /// any check has recorded a token: nothing is offered then (`githubToolsConfigured`). Hashes the token the caller
    /// already read, no Keychain read.
    func gitHubTokenRefusal(_ token: String) -> String? {
        let fingerprint = Self.gitHubTokenFingerprint(token)
        var dropped = false
        let refusal: String? = identityLock.withLock {
            guard let checked = identityTokenFingerprint else { return nil }
            guard checked == fingerprint else {
                if identityState != nil { dropIdentityLocked(rearm: true); dropped = true }
                return GitHubProxyClient.tokenChangedRefusal
            }
            return identityState == .match ? nil : GitHubProxyClient.tokenUnconfirmedRefusal
        }
        // Outside the lock: the re-check reads this state.
        if dropped { onGitHubTokenSwap?() }
        return refusal
    }

    /// How many checks `beginGitHubIdentityCheck` turned away because one was running: an ordering point a test can
    /// wait on (#1915), read nowhere else.
    var githubIdentityChecksRefused: Int { identityLock.withLock { identityRefusals } }

    /// Whether a check is running now (#1191), for a caller that was turned away by the guard and wants
    /// the answer of the one that is.
    var githubIdentityCheckInFlight: Bool { identityLock.withLock { identityInFlight } }

    /// Returns once no check is running, or after `limit` seconds (a request is bounded at 30 s, so the
    /// default outlasts it). Polled: it only serves a Settings pane that opened mid-check.
    func waitForGitHubIdentityCheck(pollNanoseconds: UInt64 = 100_000_000, limit: TimeInterval = 35) async {
        let deadline = ProcessInfo.processInfo.systemUptime + limit
        while githubIdentityCheckInFlight, ProcessInfo.processInfo.systemUptime < deadline, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: pollNanoseconds)
        }
    }

    /// Runs a write to the stored token or login (#1190). The state is dropped before it, so a match for
    /// the old pair cannot stand while the new one is being stored, and again after it: a check that
    /// began in between read the old pair (or the new one half-stored) yet carries the then-current
    /// generation, so without the second drop its answer would be recorded as the new pair's.
    func changingGitHubIdentityInputs<T>(_ write: () throws -> T) rethrows -> T {
        invalidateGitHubIdentity(rearm: true)
        defer { invalidateGitHubIdentity(rearm: true) }
        return try write()
    }

    /// Starts a check unless one is running or the last attempt (when `minInterval` is set) was too
    /// recent. The generation comes back so `finishGitHubIdentityCheck` can drop a stale answer.
    func beginGitHubIdentityCheck(minInterval: TimeInterval? = nil, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Int? {
        identityLock.withLock {
            guard !identityInFlight else { identityRefusals += 1; return nil }
            if let minInterval, let last = identityLastAttempt, now - last < minInterval { return nil }
            identityInFlight = true
            identityLastAttempt = now
            return identityGeneration
        }
    }

    /// Ends a check that found nothing to ask about, recording nothing.
    func abandonGitHubIdentityCheck(_ generation: Int) {
        identityLock.withLock { if generation == identityGeneration { identityInFlight = false } }
    }

    /// `githubAccountId` itself refuses to answer unless `identityState == .match`, so a stale or
    /// mismatched id stored here can never surface through it; this second gate is pure defence in
    /// depth against a future caller that reads `identityAccountId` directly.
    /// `tokenFingerprint`: the token the check sent (#1914), which every later use is compared with.
    func finishGitHubIdentityCheck(_ generation: Int, _ result: GitHubProxyClient.IdentityCheck, accountId: Int? = nil,
                                   tokenFingerprint: Data? = nil) {
        identityLock.withLock {
            guard generation == identityGeneration else { return }
            identityState = result
            identityAccountId = result == .match ? accountId : nil
            identityTokenFingerprint = tokenFingerprint
            identityInFlight = false
        }
    }
    /// What this launch found in the secrets item for the guarded settings.
    @ObservationIgnored var guardedState: GuardedSettings.State = .normal
    /// Launch notices about the guarded settings, taken once by `AppState`.
    @ObservationIgnored var guardedNotices: [String] = []
    /// The secrets item as read once for the subagent providers (#239): every registry, route and
    /// blob read uses it instead of a Keychain read each time. Filled only from the item, never
    /// from defaults; dropped after every write through this manager.
    @ObservationIgnored var secretsCache: [String: String]?

    /// The backing store for every setting — see `IrisDefaults` for why it is volatile under test
    /// and under `--bench`/`--perf`. Per instance, so a test can construct a `ConfigManager` over
    /// its own suite and have the persisting `didSet`s land there instead of the process-global
    /// store, which every parallel suite would otherwise race through (#193). With no override it
    /// is computed, not captured: a headless run's volatile override must apply to every later
    /// write even if `shared` was initialised before the override was set.
    var store: UserDefaults { storeOverride ?? IrisDefaults.store }
    
    var appearanceTheme: String {
        didSet { store.set(appearanceTheme, forKey: "APPEARANCE_THEME") }
    }
    
    var copyChatsAsMarkdown: Bool {
        didSet { store.set(copyChatsAsMarkdown, forKey: "COPY_CHATS_AS_MARKDOWN") }
    }

    /// Show the reply while the model is still writing it (spec §7). Off means whole replies,
    /// the pre-streaming behaviour.
    var streamResponses: Bool {
        didSet { store.set(streamResponses, forKey: "STREAM_RESPONSES") }
    }

    /// #261 — show the model-activity LED bar above the composer. Off hides it and gives the space
    /// back; it does not reserve a gap.
    ///
    /// Hides the LEDs only. The spectrum line above them is the thinking indicator rather than
    /// model status, and it is the only sign a turn is running. A guard tier that is installed but
    /// broken (#218) still announces itself in the conversation with this off — the toggle is
    /// about a status light, not about suppressing a fault.
    var showModelLEDs: Bool {
        didSet { store.set(showModelLEDs, forKey: "SHOW_MODEL_LEDS") }
    }

    /// #1013 K3: the A2A principal (and keyId) this build signs as; `A2AIdentity.defaultPrincipal()` until set. Saved
    /// only when it's a valid name (`SessionRoles.normalizedName`); an invalid one is put back, so a typo can't become
    /// what peers must pin.
    var a2aPrincipal: String {
        didSet {
            guard a2aPrincipal != oldValue else { return }
            guard A2AIdentity.isValidPrincipal(a2aPrincipal) else { a2aPrincipal = oldValue; return }
            store.set(a2aPrincipal, forKey: "A2A_PRINCIPAL")
        }
    }

    /// #1100 — when true, the floating thought-bubble overlay opens automatically while Iris emits
    /// thinking text (fading out as soon as reply tokens stream or the user types in the composer).
    /// Off by default: hovering or clicking the thinking status line opens the bubble, and its pin
    /// button toggles this preference.
    var autoShowThinkingBubble: Bool {
        didSet { store.set(autoShowThinkingBubble, forKey: "AUTO_SHOW_THINKING_BUBBLE") }
    }

    /// Slice D3 — when true (the default), a checkpoint the grader passes cleanly advances without
    /// stopping the human. False forces every checkpoint to pause, which is pre-D3 behaviour.
    var checkpointAutoAdvance: Bool {
        didSet { store.set(checkpointAutoAdvance, forKey: "CHECKPOINT_AUTO_ADVANCE") }
    }

    /// D6 decision 7: "Notifications: Off / Needs attention". Needs attention by default.
    var notificationMode: NotificationMode {
        didSet { store.set(notificationMode.rawValue, forKey: "NOTIFICATION_MODE") }
    }

    /// #920 slice 5: a banner for a new or reopened Inbox item. On by default (Brian, F6); `notificationMode`
    /// Off silences it too.
    var inboxNotifications: Bool {
        didSet { store.set(inboxNotifications, forKey: "INBOX_NOTIFICATIONS") }
    }

    /// #231: how long a session goes untouched before it's archived automatically.
    var autoArchiveDays: AutoArchiveDays {
        didSet { store.set(autoArchiveDays.rawValue, forKey: "AUTO_ARCHIVE_DAYS") }
    }

    /// #469 §6 — the maximum hop depth of a chain of session messages: a send carries the
    /// sender's depth + 1 and is refused once that exceeds this limit. The right number is
    /// empirical; 8 is a starting point.
    var maxSessionCascade: Int {
        didSet { persistGuarded(.maxSessionCascade) { $0.set(maxSessionCascade, forKey: "MAX_SESSION_CASCADE") } }
    }

    var defaultEmojiSkinTone: Int {
        didSet { store.set(defaultEmojiSkinTone, forKey: "DEFAULT_EMOJI_SKIN_TONE") }
    }

    var primaryProvider: String {
        didSet { store.set(primaryProvider, forKey: "PRIMARY_PROVIDER") }
    }
    
    var geminiAuthMode: String {
        didSet { store.set(geminiAuthMode, forKey: "GEMINI_AUTH_MODE") }
    }
    
    var geminiAPIKey: String {
        didSet { updateSecret(key: "GEMINI_API_KEY", value: geminiAPIKey) }
    }
    
    var geminiBaseURL: String {
        didSet { persistGuarded(.geminiBaseURL) { $0.set(geminiBaseURL, forKey: "GEMINI_BASE_URL") } }
    }
    
    var anthropicAPIKey: String {
        didSet { updateSecret(key: "ANTHROPIC_API_KEY", value: anthropicAPIKey) }
    }
    
    var anthropicBaseURL: String {
        didSet { persistGuarded(.anthropicBaseURL) { $0.set(anthropicBaseURL, forKey: "ANTHROPIC_BASE_URL") } }
    }

    var anthropicAuthMode: String {
        didSet { store.set(anthropicAuthMode, forKey: "ANTHROPIC_AUTH_MODE") }
    }
    /// The Google Cloud project whose Vertex AI serves Claude. Required in Vertex mode: it is
    /// prefilled from the ADC quota project in Settings but never substituted silently, because
    /// the two are routinely different projects (#181).
    var anthropicVertexProject: String {
        didSet { store.set(anthropicVertexProject, forKey: "ANTHROPIC_VERTEX_PROJECT") }
    }
    /// `global`, `us`, `eu`, or a region. A blank value reads back as `global`, so an emptied
    /// field never produces an empty path segment.
    var anthropicVertexLocation: String {
        didSet { store.set(anthropicVertexLocation, forKey: "ANTHROPIC_VERTEX_LOCATION") }
    }
    static let defaultVertexLocation = "global"
    /// `anthropicVertexLocation` as the request path needs it: trimmed, `global` when blank.
    var effectiveVertexLocation: String {
        let trimmed = anthropicVertexLocation.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? Self.defaultVertexLocation : trimmed
    }
    
    var openAIAPIKey: String {
        didSet { updateSecret(key: "OPENAI_API_KEY", value: openAIAPIKey) }
    }
    
    var openAIBaseURL: String {
        didSet { persistGuarded(.openAIBaseURL) { $0.set(openAIBaseURL, forKey: "OPENAI_BASE_URL") } }
    }

    /// #931: where the A2A client sends its calls (`A2AConfig.baseURL`, which takes https only).
    var a2aGatewayBaseURL: String {
        didSet { persistGuarded(.a2aGatewayBaseURL) { $0.set(a2aGatewayBaseURL, forKey: "A2A_GATEWAY_BASE_URL") } }
    }
    
    var geminiModelEasy: String {
        didSet { store.set(geminiModelEasy, forKey: "GEMINI_MODEL_EASY") }
    }
    var geminiModelMedium: String {
        didSet { store.set(geminiModelMedium, forKey: "GEMINI_MODEL_MEDIUM") }
    }
    var geminiModelHard: String {
        didSet { store.set(geminiModelHard, forKey: "GEMINI_MODEL_HARD") }
    }
    
    var anthropicModelEasy: String {
        didSet { store.set(anthropicModelEasy, forKey: "ANTHROPIC_MODEL_EASY") }
    }
    var anthropicModelMedium: String {
        didSet { store.set(anthropicModelMedium, forKey: "ANTHROPIC_MODEL_MEDIUM") }
    }
    var anthropicModelHard: String {
        didSet { store.set(anthropicModelHard, forKey: "ANTHROPIC_MODEL_HARD") }
    }

    /// #314 PR 7: the reasoning effort each Anthropic tier asks for (`output_config.effort`). Empty,
    /// the default, sends none, so the model keeps its own effort (the thinking summary is asked
    /// for either way, #1018). A stored word the tier's model does not list reads as none (`reasoningEffort`),
    /// so a hand-edited value or a changed model can never send a level the model rejects.
    var anthropicEffortEasy: String {
        didSet { store.set(anthropicEffortEasy, forKey: "ANTHROPIC_EFFORT_EASY") }
    }
    var anthropicEffortMedium: String {
        didSet { store.set(anthropicEffortMedium, forKey: "ANTHROPIC_EFFORT_MEDIUM") }
    }
    var anthropicEffortHard: String {
        didSet { store.set(anthropicEffortHard, forKey: "ANTHROPIC_EFFORT_HARD") }
    }

    /// #1019: the thinking level each Gemini tier asks for (`thinkingConfig.thinkingLevel`). Empty,
    /// the default, sends none, so the model keeps its own default. The word is checked against
    /// `geminiThinkingLevels` only; whether the tier's model takes it is the API's answer, and a 400
    /// drops the level for that model (`GeminiThinkingFallback`).
    static let geminiThinkingLevels = ["minimal", "low", "medium", "high"]
    var geminiThinkingLevelEasy: String {
        didSet { store.set(geminiThinkingLevelEasy, forKey: "GEMINI_THINKING_LEVEL_EASY") }
    }
    var geminiThinkingLevelMedium: String {
        didSet { store.set(geminiThinkingLevelMedium, forKey: "GEMINI_THINKING_LEVEL_MEDIUM") }
    }
    var geminiThinkingLevelHard: String {
        didSet { store.set(geminiThinkingLevelHard, forKey: "GEMINI_THINKING_LEVEL_HARD") }
    }

    /// The level to send for a Gemini call on `tier`, or nil: a word outside `geminiThinkingLevels`
    /// (hand-edited, or empty) reads as none.
    func geminiThinkingLevel(for tier: ModelTier) -> String? {
        let level: String
        switch tier {
        case .easy: level = geminiThinkingLevelEasy
        case .medium: level = geminiThinkingLevelMedium
        case .hard: level = geminiThinkingLevelHard
        }
        return Self.geminiThinkingLevels.contains(level) ? level : nil
    }

    func anthropicEffort(for tier: ModelTier) -> String {
        switch tier {
        case .easy: return anthropicEffortEasy
        case .medium: return anthropicEffortMedium
        case .hard: return anthropicEffortHard
        }
    }

    /// The effort to send for a call on `tier` to `model`: the tier's setting if that model lists
    /// it, else nil.
    func reasoningEffort(for tier: ModelTier, model: String) -> String? {
        let level = anthropicEffort(for: tier)
        return AnthropicCapabilities.effortLevels(model: model).contains(level) ? level : nil
    }

    /// #314 Phase 1 — whether a later request in the same turn resends this turn's own earlier
    /// signed thinking blocks (Anthropic only; gates `IrisEngine.replaysThinking`). Default off:
    /// a paid measurement (PR #405) found replay costs about 18% more per task on Opus 5.5 with
    /// no fewer rounds, and both arms succeeded every time, so whether it improves reasoning
    /// quality is still unmeasured. `store.bool(forKey:)` reads back false when nothing was ever
    /// written, which is exactly the off default this needs.
    var replayThinkingWithinTurn: Bool {
        didSet { store.set(replayThinkingWithinTurn, forKey: "REPLAY_THINKING_WITHIN_TURN") }
    }

    var openaiModelEasy: String {
        didSet { store.set(openaiModelEasy, forKey: "OPENAI_MODEL_EASY") }
    }
    var openaiModelMedium: String {
        didSet { store.set(openaiModelMedium, forKey: "OPENAI_MODEL_MEDIUM") }
    }
    var openaiModelHard: String {
        didSet { store.set(openaiModelHard, forKey: "OPENAI_MODEL_HARD") }
    }
    
    /// #1020: the reasoning effort each OpenAI tier asks for (Chat Completions `reasoning_effort`, or, #1043,
    /// the Responses API's `reasoning.effort` on a main conversation's streamed turn to api.openai.com).
    /// Empty, the default, sends none, so the model keeps its own. The word is checked against
    /// `openaiReasoningEfforts` only; which model takes which is the API's answer (`minimal` is
    /// gpt-5's, `none` and `xhigh` are newer, the o-series stops at high), and a 400 drops the
    /// effort for that model (`OpenAIEffortFallback`).
    static let openaiReasoningEfforts = ["none", "minimal", "low", "medium", "high", "xhigh"]
    var openaiEffortEasy: String {
        didSet { store.set(openaiEffortEasy, forKey: "OPENAI_EFFORT_EASY") }
    }
    var openaiEffortMedium: String {
        didSet { store.set(openaiEffortMedium, forKey: "OPENAI_EFFORT_MEDIUM") }
    }
    var openaiEffortHard: String {
        didSet { store.set(openaiEffortHard, forKey: "OPENAI_EFFORT_HARD") }
    }

    /// The effort to send for an OpenAI call on `tier`, or nil: a word outside `openaiReasoningEfforts`
    /// (hand-edited, or empty) reads as none.
    func openaiReasoningEffort(for tier: ModelTier) -> String? {
        let effort: String
        switch tier {
        case .easy: effort = openaiEffortEasy
        case .medium: effort = openaiEffortMedium
        case .hard: effort = openaiEffortHard
        }
        return Self.openaiReasoningEfforts.contains(effort) ? effort : nil
    }

    func getModel(for tier: ModelTier) -> String {
        switch primaryProvider {
        case LLMProvider.anthropic.rawValue:
            switch tier {
            case .easy: return anthropicModelEasy
            case .medium: return anthropicModelMedium
            case .hard: return anthropicModelHard
            }
        case LLMProvider.openai.rawValue:
            switch tier {
            case .easy: return openaiModelEasy
            case .medium: return openaiModelMedium
            case .hard: return openaiModelHard
            }
        default:
            switch tier {
            case .easy: return geminiModelEasy
            case .medium: return geminiModelMedium
            case .hard: return geminiModelHard
            }
        }
    }
    
    var googleClientID: String {
        didSet { updateSecret(key: "GOOGLE_CLIENT_ID", value: googleClientID) }
    }
    
    var googleClientSecret: String {
        didSet { updateSecret(key: "GOOGLE_CLIENT_SECRET", value: googleClientSecret) }
    }
    
    var googleAccessToken: String {
        didSet { updateSecret(key: "GOOGLE_ACCESS_TOKEN", value: googleAccessToken) }
    }
    
    var googleRefreshToken: String {
        didSet { updateSecret(key: "GOOGLE_REFRESH_TOKEN", value: googleRefreshToken) }
    }
    
    var googleTokenExpiry: Double {
        didSet { store.set(googleTokenExpiry, forKey: "GOOGLE_TOKEN_EXPIRY") }
    }
    
    var enableSandboxing: Bool {
        didSet { persistGuarded(.enableSandboxing) { $0.set(enableSandboxing, forKey: "ENABLE_SANDBOXING") } }
    }

    /// Opens the loopback MCP provider's socket when on (#1067). Off is the protective default —
    /// see `GuardedKey.mcpProviderEnabled`'s `.flag(protectiveOn: false)`.
    var mcpProviderEnabled: Bool {
        didSet { persistGuarded(.mcpProviderEnabled) { $0.set(mcpProviderEnabled, forKey: "MCP_PROVIDER_ENABLED") } }
    }

    /// Lets an MCP client's `iris_send` start a guest session and a model turn (#1066). Off is
    /// the protective default, like `mcpProviderEnabled`; read per request, not once at launch.
    var mcpGuestSessionsEnabled: Bool {
        didSet { persistGuarded(.mcpGuestSessionsEnabled) { $0.set(mcpGuestSessionsEnabled, forKey: "MCP_GUEST_SESSIONS_ENABLED") } }
    }

    /// #931 B1: hold Iris's inbox open at the A2A gateway while the app runs, so a verified peer's task runs on the access
    /// the owner gave that peer (B2b-2, `A2ATaskRunner`). Off is the protective default, like `mcpProviderEnabled`.
    var a2aAcceptInbound: Bool {
        didSet { persistGuarded(.a2aAcceptInbound) { $0.set(a2aAcceptInbound, forKey: "A2A_ACCEPT_INBOUND") } }
    }

    /// #1534: Settings' "Judge fleet loops' calls". Off is the protective default, like `a2aAcceptInbound`.
    var judgeFleetLoops: Bool {
        didSet { persistGuarded(.judgeFleetLoops) { $0.set(judgeFleetLoops, forKey: "JUDGE_FLEET_LOOPS") } }
    }

    /// #1851: Settings' switches for the local agent CLIs `delegate_external` may run. Off is the protective default.
    var externalClaudeEnabled: Bool {
        didSet { persistGuarded(.externalClaudeEnabled) { $0.set(externalClaudeEnabled, forKey: "EXTERNAL_CLAUDE_ENABLED") } }
    }
    var externalAgyEnabled: Bool {
        didSet { persistGuarded(.externalAgyEnabled) { $0.set(externalAgyEnabled, forKey: "EXTERNAL_AGY_ENABLED") } }
    }
    /// #1851: the highest mode each CLI runs in; a call asking for more is clamped to it (Brian, I-369: Accept edits).
    var externalClaudeCeiling: ExternalHarness.Mode {
        didSet { persistGuarded(.externalClaudeCeiling) { $0.set(externalClaudeCeiling.rawValue, forKey: "EXTERNAL_CLAUDE_CEILING") } }
    }
    var externalAgyCeiling: ExternalHarness.Mode {
        didSet { persistGuarded(.externalAgyCeiling) { $0.set(externalAgyCeiling.rawValue, forKey: "EXTERNAL_AGY_CEILING") } }
    }

    func externalHarnessEnabled(_ harness: ExternalHarness) -> Bool {
        switch harness {
        case .claude: externalClaudeEnabled
        case .agy: externalAgyEnabled
        }
    }

    func externalHarnessCeiling(_ harness: ExternalHarness) -> ExternalHarness.Mode {
        switch harness {
        case .claude: externalClaudeCeiling
        case .agy: externalAgyCeiling
        }
    }

    /// The MCP provider's loopback bind port (#1067). A bind port, not a spend or safety
    /// control, so it is plain `ConfigManager` state, not a `GuardedKey`. Dev and release builds
    /// can both have the provider enabled on the same machine at once, so they default to
    /// different ports rather than colliding on one shared literal.
    static func defaultMCPProviderPort(for identity: BuildIdentity) -> Int { identity == .dev ? 8788 : 8787 }
    static let defaultMCPProviderPort: Int = defaultMCPProviderPort(for: BuildIdentity.current)
    /// A `UInt16` port's valid range; outside it a stored or typed value falls back to the
    /// build's default rather than reaching `LoopbackHTTPListener(port:)` as something that
    /// can't construct a `UInt16`, or binds an unintended port.
    static let validMCPProviderPortRange: ClosedRange<Int> = 1...65535
    var mcpProviderPort: Int {
        didSet {
            guard Self.validMCPProviderPortRange.contains(mcpProviderPort) else {
                mcpProviderPort = Self.defaultMCPProviderPort
                return
            }
            store.set(mcpProviderPort, forKey: "MCP_PROVIDER_PORT")
        }
    }

    var sandboxImage: String {
        didSet { store.set(sandboxImage, forKey: "SANDBOX_IMAGE") }
    }

    /// #1435 slice 4 (planner, G2): once per store, a saved `ubuntu:latest`, the old default saved as it was, becomes
    /// Iris's own image, so an existing install gets the sandbox's git wrapper too. Any other value is the person's
    /// choice and is left alone. The app's launch only (`IrisApp.openStore`), never a test's or `ConfigManager.init`'s.
    /// Returns whether it changed the setting.
    @discardableResult
    func migrateStockSandboxImageIfNeeded() -> Bool {
        let marker = "IRIS_SANDBOX_IMAGE_MIGRATED_1435"
        guard !store.bool(forKey: marker) else { return false }
        store.set(true, forKey: marker)
        guard sandboxImage == SandboxImage.stockReference else { return false }
        sandboxImage = SandboxImage.irisReference
        return true
    }

    /// The session-attachment exchange's ceiling in megabytes (#469 §7.6 J). Disk, not spend,
    /// egress or safety, so it lives in defaults (§7.6 H).
    var artifactExchangeCapMB: Int {
        didSet { store.set(artifactExchangeCapMB, forKey: "ARTIFACT_EXCHANGE_CAP_MB") }
    }

    var sandboxIdleTimeoutMinutes: Int {
        didSet { store.set(sandboxIdleTimeoutMinutes, forKey: "SANDBOX_IDLE_TIMEOUT_MINUTES") }
    }

    var mainAgentSandboxDefault: SandboxPref {
        didSet { persistGuarded(.mainAgentSandboxDefault) { $0.set(mainAgentSandboxDefault.rawValue, forKey: "MAIN_AGENT_SANDBOX_DEFAULT") } }
    }

    var enableVibecop: Bool {
        didSet { persistGuarded(.enableVibecop) { $0.set(enableVibecop, forKey: "ENABLE_VIBECOP") } }
    }
    
    var vibecopEngine: String {
        didSet {
            store.set(vibecopEngine, forKey: "VIBECOP_ENGINE")
            // #1697: the engine `vibecopModel` last ran on, kept when Vibecop moves to Cloud, so its stand-in knows how to load it.
            let local = vibecopEngine == AuxiliaryEngineType.cloud.rawValue ? oldValue : vibecopEngine
            if local != AuxiliaryEngineType.cloud.rawValue { vibecopLastLocalEngine = local }
        }
    }

    /// #1697: the local engine Vibecop last ran on (`llama_cpp`, `ollama`, `mlx`). Empty means unknown, as on an install
    /// that moved to Cloud before this was kept: its stand-in then takes only a `.gguf` pick, as #1694 did.
    var vibecopLastLocalEngine: String {
        didSet { store.set(vibecopLastLocalEngine, forKey: "VIBECOP_LAST_LOCAL_ENGINE") }
    }

    var vibecopModel: String {
        didSet { store.set(vibecopModel, forKey: "VIBECOP_MODEL") }
    }

    /// The model Vibecop's cloud engine asks (#620), on the primary provider. Empty, the default,
    /// is the easy tier's model, which is all the cloud engine ever used before. Its own key:
    /// `vibecopModel` is shared with the local engines and holds a GGUF file or an Ollama tag.
    var vibecopCloudModel: String {
        didSet { store.set(vibecopCloudModel, forKey: "VIBECOP_CLOUD_MODEL") }
    }

    static let defaultMaxSubagentIterations = 10
    /// Longer than `run_command`'s 10-minute default, so one long command fits in a turn (#402).
    static let defaultSubagentTurnTimeoutSeconds = 900

    var maxGoalIterations: Int {
        didSet { persistGuarded(.maxGoalIterations) { $0.set(maxGoalIterations, forKey: "MAX_GOAL_ITERATIONS") } }
    }
    /// The most turns a subagent's goal loop runs before it ends `failed` without `goal_complete`
    /// (#399). Separate from `maxGoalIterations`: a delegated unit is meant to be small, and each
    /// reprompt is a full model round charged to whoever delegated it.
    var maxSubagentIterations: Int {
        didSet { persistGuarded(.maxSubagentIterations) { $0.set(maxSubagentIterations, forKey: "MAX_SUBAGENT_ITERATIONS") } }
    }
    /// How many ticks a `/loop` runs before it stops (#190): its spend bound, since every tick
    /// resends the whole conversation. Re-running `/loop` renews it.
    /// #1421: estimated history tokens past which a loop, goal or unattended-input conversation compacts at its next turn. Capped at
    /// half the model's context by `HistoryCompaction.budget`.
    var historyCompactionBudget: Int {
        didSet { store.set(historyCompactionBudget, forKey: "HISTORY_COMPACTION_BUDGET") }
    }

    var loopTickCap: Int {
        didSet { persistGuarded(.loopTickCap) { $0.set(loopTickCap, forKey: "LOOP_TICK_CAP") } }
    }
    static let defaultLoopTickCap = 50
    /// The most seconds one subagent turn may run before the subagent ends `timedOut` (#402). Per
    /// turn, reset on each reprompt: the whole subagent is bounded by this times its iteration cap,
    /// and in a job run by the run's own deadline.
    var subagentTurnTimeoutSeconds: Int {
        didSet { persistGuarded(.subagentTurnTimeoutSeconds) { $0.set(subagentTurnTimeoutSeconds, forKey: "SUBAGENT_TURN_TIMEOUT_SECONDS") } }
    }
    var maxDoneGateRetries: Int {
        didSet { persistGuarded(.maxDoneGateRetries) { $0.set(maxDoneGateRetries, forKey: "MAX_DONE_GATE_RETRIES") } }
    }
    var loopDetectionThreshold: Int {
        didSet { store.set(loopDetectionThreshold, forKey: "LOOP_DETECTION_THRESHOLD") }
    }
    var vibecopTimeoutSeconds: Int {
        didSet { persistGuarded(.vibecopTimeoutSeconds) { $0.set(vibecopTimeoutSeconds, forKey: "VIBECOP_TIMEOUT_SECONDS") } }
    }

    // MARK: Unattended jobs (#187 §0.1)
    //
    // The five global numbers a job's `JobPolicy` overrides per job. They are what an unattended
    // run is allowed to cost when nobody set anything: sane, not final. A *stored* value of 0 —
    // or, since nobody means "unlimited" by -1, anything below it — is "unset", and reads back as
    // the default below rather than as an instantly-exhausted budget or an unbounded one.

    /// The spec's figures (#187 §0.1), named because `JobLimits.resolve` falls back to them too:
    /// a number nobody set, a stored 0 and a stored negative must all land on the same limit.
    enum JobDefaults {
        static let perRunTokenBudget = 200_000
        static let dailyTokenBudget = 1_000_000
        static let globalDailyTokenBudget = 3_000_000
        static let maxRunsPerHour = 6

        /// The breaker floor for a watch (#283). Six an hour was sized for a schedule, where six
        /// fires is a lot; a watch fires once per save-burst, so ordinary editing paused it inside
        /// twenty minutes. Thirty is one run every two minutes sustained, which covers an editing
        /// session with headroom while still bounding a self-write loop the filter cannot see —
        /// finite is the property #282 leans on, not any particular figure. Deliberately below the
        /// 120 a watch firing at its 30-second ceiling for a whole hour could reach: the breaker is
        /// a backstop, not a rate limit that never fires.
        static let maxRunsPerHourForWatch = 30
        static let runTimeoutSeconds = 600
    }

    /// Tokens one run may spend before its turn is stopped.
    var jobPerRunTokenBudget: Int {
        didSet { persistGuarded(.jobPerRunTokenBudget) { $0.set(jobPerRunTokenBudget, forKey: "JOB_PER_RUN_TOKEN_BUDGET") } }
    }
    /// Tokens one job may spend across the local calendar day before it pauses.
    var jobDailyTokenBudget: Int {
        didSet { persistGuarded(.jobDailyTokenBudget) { $0.set(jobDailyTokenBudget, forKey: "JOB_DAILY_TOKEN_BUDGET") } }
    }
    /// Tokens every background run together may spend in a day. A job cannot raise this for
    /// itself — it is the ceiling on the whole unattended system.
    var jobGlobalDailyTokenBudget: Int {
        didSet { persistGuarded(.jobGlobalDailyTokenBudget) { $0.set(jobGlobalDailyTokenBudget, forKey: "JOB_GLOBAL_DAILY_TOKEN_BUDGET") } }
    }
    /// The breaker: this many runs of one job inside an hour pauses it.
    /// A watch's breaker, separately settable (#283). Per kind rather than per job, so that the
    /// figure a person chooses binds every watch — the ones created before the default changed
    /// included — and so the scheduled stepper stays honest about what it governs.
    var jobMaxRunsPerHourForWatch: Int {
        didSet { persistGuarded(.jobMaxRunsPerHourWatch) { $0.set(jobMaxRunsPerHourForWatch, forKey: "JOB_MAX_RUNS_PER_HOUR_WATCH") } }
    }

    var jobMaxRunsPerHour: Int {
        didSet { persistGuarded(.jobMaxRunsPerHour) { $0.set(jobMaxRunsPerHour, forKey: "JOB_MAX_RUNS_PER_HOUR") } }
    }
    /// Wall-clock seconds one run may take.
    var jobRunTimeoutSeconds: Int {
        didSet { persistGuarded(.jobRunTimeoutSeconds) { $0.set(jobRunTimeoutSeconds, forKey: "JOB_RUN_TIMEOUT_SECONDS") } }
    }

    var enableAdvancedPromptInjectionProtection: Bool {
        didSet { persistGuarded(.enablePromptInjectionProtection) { $0.set(enableAdvancedPromptInjectionProtection, forKey: "ENABLE_PROMPT_INJECTION_PROTECTION") } }
    }
    
    var promptGuardEngine: String {
        didSet { store.set(promptGuardEngine, forKey: "PROMPT_GUARD_ENGINE") }
    }
    
    var promptGuardModel: String {
        didSet { store.set(promptGuardModel, forKey: "PROMPT_GUARD_MODEL") }
    }
    
    /// The model a Cloud tier 3 asks (#800), on the primary provider. Empty, the default, is what
    /// tier 3 did before this existed: Vibecop's cloud model, else the easy tier's. Its own key, so
    /// choosing a tier-3 model no longer means borrowing Vibecop's.
    var tier3CloudModel: String {
        didSet { store.set(tier3CloudModel, forKey: "PROMPT_GUARD_CLOUD_MODEL") }
    }

    /// #1662: the cloud tier-3 guard's own provider and model, `provider/model` (`ModelRef`), independent of the primary
    /// provider. Empty: the primary provider with `tier3CloudModel`, as before.
    var tier3CloudModelRef: String {
        didSet { store.set(tier3CloudModelRef, forKey: "PROMPT_GUARD_CLOUD_MODEL_REF") }
    }

    /// #1661 (the minder's pass): the Haiku guard offer was put aside with Not Now; it shows as one line from then on.
    var cloudGuardOfferDismissed: Bool {
        didSet { store.set(cloudGuardOfferDismissed, forKey: "CLOUD_GUARD_OFFER_DISMISSED") }
    }

    /// #1666: Vibecop's cloud model on a provider of its own, `provider/model`, routed through `guardRoute` with that
    /// provider's credentials (choosing it is the consent). Empty keeps Vibecop's cloud engine on the primary
    /// (`vibecopCloudModel`).
    var vibecopCloudModelRef: String {
        didSet { store.set(vibecopCloudModelRef, forKey: "VIBECOP_CLOUD_MODEL_REF") }
    }

    /// The thinking levels a Cloud tier 3 can ask for. The bake-off measured these two (#783).
    /// The local guard model a fresh install uses for tier 3 and Vibecop: what the Setup Wizard offers first.
    static let defaultLocalModel = "gemma-4-E2B-it-Q4_K_M.gguf"

    /// Models Iris no longer offers (#932). Qwen3.5-2B blocked or fail-closed every text through the
    /// `llama_cpp` canary, and the older Qwen-1.5B shipped before it; a saved choice of either becomes
    /// `defaultLocalModel`, so an existing install's guard is not left on a model that cannot work.
    static let retiredLocalModels: Set<String> = ["Qwen3.5-2B-Q4_K_M.gguf", "Qwen-1.5B-Q4_K_M.gguf"]

    /// `saved` unless it names a retired model (raw name or source URL), which is replaced by the
    /// default and written back to the store so it is migrated once.
    static func migratedLocalModel(_ saved: String, key: String, in store: UserDefaults) -> String {
        guard retiredLocalModels.contains(ModelDownloader.resolvedFilename(for: saved)) else { return saved }
        store.set(defaultLocalModel, forKey: key)
        return defaultLocalModel
    }

    static let tier3ThinkingLevels = ["low", "medium"]
    /// A Cloud tier 3's thinking level (#800). Empty, the default, sends none, which is what it
    /// always did. Only Gemini reads it; another primary provider ignores it. Anything outside
    /// `tier3ThinkingLevels` reads as none, so a hand-edited value cannot send the provider a word
    /// it rejects.
    var tier3ThinkingLevel: String {
        didSet { store.set(tier3ThinkingLevel, forKey: "PROMPT_GUARD_THINKING_LEVEL") }
    }

    /// Whether a Cloud tier 3 sends a second request when the first has no answer after 20 s (#871).
    /// On by default, as it has been since #871; off sends one request and waits for it.
    var tier3Hedge: Bool {
        didSet { store.set(tier3Hedge, forKey: "PROMPT_GUARD_HEDGE") }
    }

    var promptGuardCoreMLModel: String {
        didSet { store.set(promptGuardCoreMLModel, forKey: "PROMPT_GUARD_COREML_MODEL") }
    }
    
    var auxiliaryVisionEngine: String {
        didSet { store.set(auxiliaryVisionEngine, forKey: "AUXILIARY_VISION_ENGINE") }
    }
    
    var auxiliaryVisionModel: String {
        didSet { store.set(auxiliaryVisionModel, forKey: "AUXILIARY_VISION_MODEL") }
    }
    
    /// - Parameter store: a suite to read and persist through instead of `IrisDefaults.store`.
    ///   A test passes one to get a manager no other suite can see the writes of; production
    ///   passes nothing and follows `IrisDefaults`.
    /// - Parameter guardedSecrets: where the guarded settings live (#678). Production passes
    ///   nothing and gets `KeychainManager.shared`; a test passes its own in-memory manager.
    /// - Parameter guardedMayChange: whether this process may complete the guarded upgrade and
    ///   tidy defaults. Nil decides by role: only the app (and a test) does, since only the app
    ///   announces what it did.
    /// The tier-2 model fresh installs used to default to (#781). No longer the default: it failed
    /// #770's bar. Kept only so an install that downloaded it, without ever saving a choice, keeps it.
    static let legacyTier2Model = "https://luthen.scromp.net/iris/deberta-v3-base-prompt-injection-v2.onnx.zip"

    /// The tier-2 model when none was ever saved (#781): none, unless the old default's bundle is in
    /// `modelsDir`. Downloading it never saved the field, so most installs that have it never chose
    /// it explicitly; a plain default change would have turned their tier 2 off. Decided through
    /// `InjectionGuard.tier2Provisioning`, the predicate the guard, the LED and the loader share, so
    /// a folder present but broken still counts and fails closed as before. Nothing is persisted:
    /// once the folder is gone, the install has no tier-2 model.
    static func inheritedTier2Model(modelsDir: URL) -> String {
        InjectionGuard.tier2Provisioning(modelName: legacyTier2Model, modelsDir: modelsDir) == .provisioned
            ? legacyTier2Model : ""
    }

    init(store storeOverride: UserDefaults? = nil, guardedSecrets: KeychainManager? = nil, guardedMayChange: Bool? = nil,
         modelsDir: URL? = nil) {
        self.storeOverride = storeOverride
        // Bound locally because `self.store` is unreadable until every stored property is
        // initialised; it is the same store the instance property returns from here on.
        let store = storeOverride ?? IrisDefaults.store
        // Every read below comes from one snapshot: each `store` read can be a synchronous
        // round trip to cfprefsd, and ~60 of them per manager, on the main actor in hundreds of
        // tests, held every main-actor test in the parallel suite for seconds (#401).
        let saved = DefaultsSnapshot(store)

        // #678: the guarded settings come from the secrets item, read once here, and that read
        // also supplies the API keys below so a denied prompt is asked only once.
        let keychain = guardedSecrets ?? (storeOverride == nil ? KeychainManager.shared : nil)
        self.guardedKeychain = keychain
        let hasGitHubToken = keychain.map { GitHubProxyClient.hasToken(keychain: $0) } ?? false
        // #1847 (the planner's review): read once at launch, as the GitHub token first is, so `knownSecretValues` holds the role
        // secrets for the guest-bound scrub before any role command has run in this process.
        _ = keychain?.secrets(service: RoleEnv.keychainService)
        var secretsRead: [String: String]?
        var guarded: [GuardedKey: String]?
        var guardedWrite: [String: String]?
        if let keychain {
            let read: GuardedSettings.ItemRead
            do { read = .read(try keychain.secretsOrThrow(service: KeychainManager.legacyService)) }
            catch KeychainManager.SecretsError.status(let status) { read = .unreadable(status) }
            catch { read = .unreadable(errSecInternalError) }
            if case .unreadable = read { keychain.blockWrites() }
            let mayChange = guardedMayChange
                ?? (ProcessRole.current == .app || NSClassFromString("XCTestCase") != nil)
            let decision = GuardedSettings.load(item: read, defaults: GuardedSettings.defaultsValues(store),
                                                defaultsMarker: store.bool(forKey: GuardedSettings.markerKey),
                                                mayChange: mayChange)
            for key in decision.removeFromDefaults { store.removeObject(forKey: key) }
            if decision.setDefaultsMarker { store.set(true, forKey: GuardedSettings.markerKey) }
            guarded = decision.values
            guardedWrite = decision.write
            self.guardedState = decision.state
            self.guardedNotices = decision.notices
            if case .read(let dict) = read { secretsRead = dict } else { secretsRead = [:] }
        }
        func guardedInt(_ key: GuardedKey, _ legacy: String) -> Int {
            guarded.map { Int($0[key] ?? "") ?? 0 } ?? saved.integer(forKey: legacy)
        }
        func guardedBool(_ key: GuardedKey, _ legacy: String) -> Bool {
            guarded.map { $0[key] == "true" } ?? saved.bool(forKey: legacy)
        }
        func guardedString(_ key: GuardedKey, _ legacy: String) -> String? {
            guarded.map { $0[key] ?? "" } ?? saved.string(forKey: legacy)
        }

        self.githubInputs = (token: hasGitHubToken,
                             repos: !Self.parseGitHubAllowlist(
                                guardedString(.githubAllowedRepos, GuardedKey.githubAllowedRepos.rawValue) ?? "").isEmpty,
                             login: GitHubProxyClient.parseLogin(guardedString(.githubLogin, GuardedKey.githubLogin.rawValue) ?? "") != nil)

        let savedProvider = saved.string(forKey: "PRIMARY_PROVIDER") ?? "Gemini"
        self.primaryProvider = savedProvider
        self.geminiAuthMode = saved.string(forKey: "GEMINI_AUTH_MODE") ?? GeminiAuthMode.apiKey.rawValue
        self.anthropicAuthMode = saved.string(forKey: "ANTHROPIC_AUTH_MODE") ?? AnthropicAuthMode.apiKey.rawValue
        self.anthropicVertexProject = saved.string(forKey: "ANTHROPIC_VERTEX_PROJECT") ?? ""
        let savedLocation = (saved.string(forKey: "ANTHROPIC_VERTEX_LOCATION") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        self.anthropicVertexLocation = savedLocation.isEmpty ? Self.defaultVertexLocation : savedLocation
        
        self.appearanceTheme = saved.string(forKey: "APPEARANCE_THEME") ?? "system"
        
        if saved.object(forKey: "COPY_CHATS_AS_MARKDOWN") != nil {
            self.copyChatsAsMarkdown = saved.bool(forKey: "COPY_CHATS_AS_MARKDOWN")
        } else {
            self.copyChatsAsMarkdown = true
        }

        // Defaults on: the LEDs are what the window has always had, so an existing install keeps
        // them without touching Settings.
        if saved.object(forKey: "SHOW_MODEL_LEDS") != nil {
            self.showModelLEDs = saved.bool(forKey: "SHOW_MODEL_LEDS")
        } else {
            self.showModelLEDs = true
        }
        self.autoShowThinkingBubble = saved.bool(forKey: "AUTO_SHOW_THINKING_BUBBLE")
        self.a2aPrincipal = saved.string(forKey: "A2A_PRINCIPAL").flatMap { A2AIdentity.isValidPrincipal($0) ? $0 : nil }
            ?? A2AIdentity.defaultPrincipal()
        if saved.object(forKey: "STREAM_RESPONSES") != nil {
            self.streamResponses = saved.bool(forKey: "STREAM_RESPONSES")
        } else {
            self.streamResponses = true
        }

        if saved.object(forKey: "CHECKPOINT_AUTO_ADVANCE") != nil {
            self.checkpointAutoAdvance = saved.bool(forKey: "CHECKPOINT_AUTO_ADVANCE")
        } else {
            self.checkpointAutoAdvance = true
        }
        self.inboxNotifications = saved.object(forKey: "INBOX_NOTIFICATIONS") == nil ? true : saved.bool(forKey: "INBOX_NOTIFICATIONS")
        self.notificationMode = NotificationMode(rawValue: saved.string(forKey: "NOTIFICATION_MODE") ?? "")
            ?? .needsAttention
        self.autoArchiveDays = (saved.object(forKey: "AUTO_ARCHIVE_DAYS") as? Int).flatMap(AutoArchiveDays.init(rawValue:))
            ?? .twoWeeks

        let savedCascade = guardedInt(.maxSessionCascade, "MAX_SESSION_CASCADE")
        self.maxSessionCascade = savedCascade == 0 ? 8 : savedCascade

        self.defaultEmojiSkinTone = saved.object(forKey: "DEFAULT_EMOJI_SKIN_TONE") as? Int ?? SkinTone.none.rawValue
        
        var keychainSecrets = guardedWrite ?? secretsRead ?? KeychainManager.shared.loadSecrets()
        // What the item held, so the save below writes only what this launch changed (#750).
        let secretsBefore = secretsRead ?? keychainSecrets
        var secretsMigrated = guardedWrite != nil
        
        func migrate(key: String, dest: inout String) {
            if let keychainValue = keychainSecrets[key] {
                dest = keychainValue
            } else if let udValue = saved.string(forKey: key), !udValue.isEmpty {
                dest = udValue
                keychainSecrets[key] = udValue
                store.removeObject(forKey: key)
                secretsMigrated = true
            } else {
                dest = ""
            }
        }
        
        var geminiKey = ""
        migrate(key: "GEMINI_API_KEY", dest: &geminiKey)
        self.geminiAPIKey = geminiKey
        
        var anthropicKey = ""
        migrate(key: "ANTHROPIC_API_KEY", dest: &anthropicKey)
        self.anthropicAPIKey = anthropicKey
        
        var openaiKey = ""
        migrate(key: "OPENAI_API_KEY", dest: &openaiKey)
        self.openAIAPIKey = openaiKey
        
        geminiBaseURL = guardedString(.geminiBaseURL, "GEMINI_BASE_URL") ?? ""
        anthropicBaseURL = guardedString(.anthropicBaseURL, "ANTHROPIC_BASE_URL") ?? ""
        openAIBaseURL = guardedString(.openAIBaseURL, "OPENAI_BASE_URL") ?? ""
        a2aGatewayBaseURL = guardedString(.a2aGatewayBaseURL, "A2A_GATEWAY_BASE_URL") ?? ""

        // Try reading old global models first for migration, else fallback to defaults.
        // The old global keys only migrate onto whichever provider was active at the time.
        let oldEasy = saved.string(forKey: "MODEL_EASY")
        let oldMedium = saved.string(forKey: "MODEL_MEDIUM")
        let oldHard = saved.string(forKey: "MODEL_HARD")

        func resolveModel(key: String, provider: String, migrated: String?, fallback: String) -> String {
            if let value = saved.string(forKey: key) {
                return value
            }
            if savedProvider == provider, let migrated {
                return migrated
            }
            return fallback
        }

        self.geminiModelEasy = resolveModel(key: "GEMINI_MODEL_EASY", provider: "Gemini", migrated: oldEasy, fallback: "gemini-3.1-flash-lite")
        self.geminiModelMedium = resolveModel(key: "GEMINI_MODEL_MEDIUM", provider: "Gemini", migrated: oldMedium, fallback: "gemini-helium")
        self.geminiModelHard = resolveModel(key: "GEMINI_MODEL_HARD", provider: "Gemini", migrated: oldHard, fallback: "gemini-4-neon")

        self.anthropicModelEasy = resolveModel(key: "ANTHROPIC_MODEL_EASY", provider: "Anthropic", migrated: oldEasy, fallback: "claude-haiku-5-5")
        self.anthropicModelMedium = resolveModel(key: "ANTHROPIC_MODEL_MEDIUM", provider: "Anthropic", migrated: oldMedium, fallback: "claude-sonnet-5-6")
        self.anthropicModelHard = resolveModel(key: "ANTHROPIC_MODEL_HARD", provider: "Anthropic", migrated: oldHard, fallback: "claude-opus-5-6")

        self.replayThinkingWithinTurn = saved.bool(forKey: "REPLAY_THINKING_WITHIN_TURN")
        self.anthropicEffortEasy = saved.string(forKey: "ANTHROPIC_EFFORT_EASY") ?? ""
        self.anthropicEffortMedium = saved.string(forKey: "ANTHROPIC_EFFORT_MEDIUM") ?? ""
        self.anthropicEffortHard = saved.string(forKey: "ANTHROPIC_EFFORT_HARD") ?? ""
        self.geminiThinkingLevelEasy = saved.string(forKey: "GEMINI_THINKING_LEVEL_EASY") ?? ""
        self.geminiThinkingLevelMedium = saved.string(forKey: "GEMINI_THINKING_LEVEL_MEDIUM") ?? ""
        self.geminiThinkingLevelHard = saved.string(forKey: "GEMINI_THINKING_LEVEL_HARD") ?? ""

        self.openaiModelEasy = resolveModel(key: "OPENAI_MODEL_EASY", provider: "OpenAI", migrated: oldEasy, fallback: "gpt-5.6-luna")
        self.openaiModelMedium = resolveModel(key: "OPENAI_MODEL_MEDIUM", provider: "OpenAI", migrated: oldMedium, fallback: "gpt-5.6-terra")
        self.openaiModelHard = resolveModel(key: "OPENAI_MODEL_HARD", provider: "OpenAI", migrated: oldHard, fallback: "gpt-5.6-sol")
        self.openaiEffortEasy = saved.string(forKey: "OPENAI_EFFORT_EASY") ?? ""
        self.openaiEffortMedium = saved.string(forKey: "OPENAI_EFFORT_MEDIUM") ?? ""
        self.openaiEffortHard = saved.string(forKey: "OPENAI_EFFORT_HARD") ?? ""
        
        var gClientId = ""
        migrate(key: "GOOGLE_CLIENT_ID", dest: &gClientId)
        self.googleClientID = gClientId
        
        var gClientSecret = ""
        migrate(key: "GOOGLE_CLIENT_SECRET", dest: &gClientSecret)
        self.googleClientSecret = gClientSecret
        
        var gAccessToken = ""
        migrate(key: "GOOGLE_ACCESS_TOKEN", dest: &gAccessToken)
        self.googleAccessToken = gAccessToken
        
        var gRefreshToken = ""
        migrate(key: "GOOGLE_REFRESH_TOKEN", dest: &gRefreshToken)
        self.googleRefreshToken = gRefreshToken
        
        if secretsMigrated {
            // Only the keys this launch moved or decided, onto the item as it is now (#750).
            let moved = keychainSecrets
            (keychain ?? KeychainManager.shared).updateSecrets { current in
                for (key, value) in moved where secretsBefore[key] != value { current[key] = value }
            }
        }
        self.googleTokenExpiry = saved.double(forKey: "GOOGLE_TOKEN_EXPIRY")
        self.enableSandboxing = guardedBool(.enableSandboxing, "ENABLE_SANDBOXING")
        self.mcpProviderEnabled = guardedBool(.mcpProviderEnabled, "MCP_PROVIDER_ENABLED")
        self.mcpGuestSessionsEnabled = guardedBool(.mcpGuestSessionsEnabled, "MCP_GUEST_SESSIONS_ENABLED")
        self.a2aAcceptInbound = guardedBool(.a2aAcceptInbound, "A2A_ACCEPT_INBOUND")
        self.judgeFleetLoops = guardedBool(.judgeFleetLoops, "JUDGE_FLEET_LOOPS")
        self.externalClaudeEnabled = guardedBool(.externalClaudeEnabled, "EXTERNAL_CLAUDE_ENABLED")
        self.externalAgyEnabled = guardedBool(.externalAgyEnabled, "EXTERNAL_AGY_ENABLED")
        // A missing or unknown value is the built-in ceiling; an unreadable item already reads as Plan (`protective`).
        self.externalClaudeCeiling = ExternalHarness.Mode(rawValue: guardedString(.externalClaudeCeiling, "EXTERNAL_CLAUDE_CEILING") ?? "")
            ?? .defaultCeiling
        self.externalAgyCeiling = ExternalHarness.Mode(rawValue: guardedString(.externalAgyCeiling, "EXTERNAL_AGY_CEILING") ?? "")
            ?? .defaultCeiling
        let savedMCPProviderPort = saved.integer(forKey: "MCP_PROVIDER_PORT")
        self.mcpProviderPort = Self.validMCPProviderPortRange.contains(savedMCPProviderPort)
            ? savedMCPProviderPort : Self.defaultMCPProviderPort
        self.sandboxImage = saved.string(forKey: "SANDBOX_IMAGE") ?? SandboxImage.irisReference
        let savedExchangeCap = saved.integer(forKey: "ARTIFACT_EXCHANGE_CAP_MB")
        self.artifactExchangeCapMB = savedExchangeCap <= 0 ? ArtifactLimits.defaultExchangeCapMB : savedExchangeCap
        let savedIdle = saved.integer(forKey: "SANDBOX_IDLE_TIMEOUT_MINUTES")
        self.sandboxIdleTimeoutMinutes = savedIdle == 0 ? 30 : savedIdle

        if let guarded {
            self.mainAgentSandboxDefault = SandboxPref(rawValue: guarded[.mainAgentSandboxDefault] ?? "") ?? .sandboxed
        } else if saved.object(forKey: "MAIN_AGENT_SANDBOX_DEFAULT") == nil {
            // First run with this key. Preserve the experience of users who already run
            // sandboxed (enableSandboxing on today == sandboxed main agent); fresh installs
            // default to host (the dual-layer model).
            let seeded: SandboxPref = saved.bool(forKey: "ENABLE_SANDBOXING") ? .sandboxed : .host
            self.mainAgentSandboxDefault = seeded
            store.set(seeded.rawValue, forKey: "MAIN_AGENT_SANDBOX_DEFAULT")
        } else {
            let raw = saved.string(forKey: "MAIN_AGENT_SANDBOX_DEFAULT") ?? "host"
            self.mainAgentSandboxDefault = SandboxPref(rawValue: raw) ?? .host
        }

        self.enableVibecop = guardedBool(.enableVibecop, "ENABLE_VIBECOP")
        let savedEngine = saved.string(forKey: "VIBECOP_ENGINE") ?? ""
        self.vibecopEngine = savedEngine.isEmpty ? "llama_cpp" : savedEngine
        self.vibecopLastLocalEngine = saved.string(forKey: "VIBECOP_LAST_LOCAL_ENGINE") ?? ""

        let savedVibecop = Self.migratedLocalModel(saved.string(forKey: "VIBECOP_MODEL") ?? "", key: "VIBECOP_MODEL", in: store)
        self.vibecopModel = savedVibecop.isEmpty ? Self.defaultLocalModel : savedVibecop
        self.vibecopCloudModel = saved.string(forKey: "VIBECOP_CLOUD_MODEL") ?? ""

        let savedMaxIters = guardedInt(.maxGoalIterations, "MAX_GOAL_ITERATIONS")
        self.maxGoalIterations = savedMaxIters == 0 ? 50 : savedMaxIters
        // Unset (0) or a hand-edited negative is the default, as for the job limits.
        let savedSubagentIters = guardedInt(.maxSubagentIterations, "MAX_SUBAGENT_ITERATIONS")
        self.maxSubagentIterations = savedSubagentIters <= 0 ? Self.defaultMaxSubagentIterations : savedSubagentIters
        let savedLoopCap = guardedInt(.loopTickCap, "LOOP_TICK_CAP")
        self.loopTickCap = savedLoopCap <= 0 ? Self.defaultLoopTickCap : savedLoopCap
        let savedCompaction = saved.integer(forKey: "HISTORY_COMPACTION_BUDGET")
        self.historyCompactionBudget = savedCompaction <= 0 ? HistoryCompaction.defaultBudget : savedCompaction
        let savedTurnTimeout = guardedInt(.subagentTurnTimeoutSeconds, "SUBAGENT_TURN_TIMEOUT_SECONDS")
        self.subagentTurnTimeoutSeconds = savedTurnTimeout <= 0 ? Self.defaultSubagentTurnTimeoutSeconds : savedTurnTimeout
        let savedLoop = saved.integer(forKey: "LOOP_DETECTION_THRESHOLD")
        let savedGateRetries = guardedInt(.maxDoneGateRetries, "MAX_DONE_GATE_RETRIES")
        self.maxDoneGateRetries = savedGateRetries == 0 ? 3 : savedGateRetries
        self.loopDetectionThreshold = savedLoop == 0 ? 5 : savedLoop
        let savedVibecopTO = guardedInt(.vibecopTimeoutSeconds, "VIBECOP_TIMEOUT_SECONDS")
        self.vibecopTimeoutSeconds = savedVibecopTO == 0 ? 5 : savedVibecopTO

        // #187 §0.1. Unset (0) is the default, following the #208 pattern — and so is a negative,
        // which is a typo rather than a way to ask for no limit at all (a hand-edited plist, a
        // stepper driven past zero). Reading -1 as "unbounded" would take the ceiling off the
        // whole unattended system.
        let savedPerRun = guardedInt(.jobPerRunTokenBudget, "JOB_PER_RUN_TOKEN_BUDGET")
        self.jobPerRunTokenBudget = savedPerRun <= 0 ? JobDefaults.perRunTokenBudget : savedPerRun
        let savedDaily = guardedInt(.jobDailyTokenBudget, "JOB_DAILY_TOKEN_BUDGET")
        self.jobDailyTokenBudget = savedDaily <= 0 ? JobDefaults.dailyTokenBudget : savedDaily
        let savedGlobalDaily = guardedInt(.jobGlobalDailyTokenBudget, "JOB_GLOBAL_DAILY_TOKEN_BUDGET")
        self.jobGlobalDailyTokenBudget = savedGlobalDaily <= 0 ? JobDefaults.globalDailyTokenBudget : savedGlobalDaily
        let savedRunsPerHour = guardedInt(.jobMaxRunsPerHour, "JOB_MAX_RUNS_PER_HOUR")
        self.jobMaxRunsPerHour = savedRunsPerHour <= 0 ? JobDefaults.maxRunsPerHour : savedRunsPerHour
        let savedWatchRuns = guardedInt(.jobMaxRunsPerHourWatch, "JOB_MAX_RUNS_PER_HOUR_WATCH")
        self.jobMaxRunsPerHourForWatch = savedWatchRuns <= 0
            ? JobDefaults.maxRunsPerHourForWatch : savedWatchRuns
        let savedRunTimeout = guardedInt(.jobRunTimeoutSeconds, "JOB_RUN_TIMEOUT_SECONDS")
        self.jobRunTimeoutSeconds = savedRunTimeout <= 0 ? JobDefaults.runTimeoutSeconds : savedRunTimeout

        if let guarded {
            self.enableAdvancedPromptInjectionProtection = guarded[.enablePromptInjectionProtection] == "true"
        } else if saved.object(forKey: "ENABLE_PROMPT_INJECTION_PROTECTION") != nil {
            self.enableAdvancedPromptInjectionProtection = saved.bool(forKey: "ENABLE_PROMPT_INJECTION_PROTECTION")
        } else {
            self.enableAdvancedPromptInjectionProtection = true // Default to true
        }
        
        let savedPromptEngine = saved.string(forKey: "PROMPT_GUARD_ENGINE") ?? ""
        self.promptGuardEngine = savedPromptEngine.isEmpty ? "llama_cpp" : savedPromptEngine
        
        let savedPromptModel = Self.migratedLocalModel(saved.string(forKey: "PROMPT_GUARD_MODEL") ?? "", key: "PROMPT_GUARD_MODEL", in: store)
        self.promptGuardModel = savedPromptModel.isEmpty ? Self.defaultLocalModel : savedPromptModel
        self.tier3CloudModel = saved.string(forKey: "PROMPT_GUARD_CLOUD_MODEL") ?? ""
        self.tier3CloudModelRef = saved.string(forKey: "PROMPT_GUARD_CLOUD_MODEL_REF") ?? ""
        self.cloudGuardOfferDismissed = saved.bool(forKey: "CLOUD_GUARD_OFFER_DISMISSED")
        self.vibecopCloudModelRef = saved.string(forKey: "VIBECOP_CLOUD_MODEL_REF") ?? ""
        let savedThinking = saved.string(forKey: "PROMPT_GUARD_THINKING_LEVEL") ?? ""
        self.tier3ThinkingLevel = Self.tier3ThinkingLevels.contains(savedThinking) ? savedThinking : ""
        self.tier3Hedge = saved.object(forKey: "PROMPT_GUARD_HEDGE") as? Bool ?? true
        
        // No tier-2 model by default (#781): a saved value, empty included, is the person's choice;
        // with none saved, only an already-downloaded old default is inherited.
        self.promptGuardCoreMLModel = saved.string(forKey: "PROMPT_GUARD_COREML_MODEL")
            ?? Self.inheritedTier2Model(modelsDir: modelsDir ?? IrisPaths.default.modelsDir)

        self.auxiliaryVisionEngine = saved.string(forKey: "AUXILIARY_VISION_ENGINE") ?? ""
        self.auxiliaryVisionModel = saved.string(forKey: "AUXILIARY_VISION_MODEL") ?? ""
    }
    
    var isConfigured: Bool {
        Self.isConfigured(provider: primaryProvider, geminiAuthMode: geminiAuthMode, geminiAPIKey: geminiAPIKey,
                          anthropicAuthMode: anthropicAuthMode, anthropicAPIKey: anthropicAPIKey,
                          anthropicVertexProject: anthropicVertexProject, openAIAPIKey: openAIAPIKey)
    }

    /// The pure rule behind `isConfigured`, so a test can state every branch with literals and
    /// never write a key into the process-global Keychain store (invariant 7).
    static func isConfigured(provider: String, geminiAuthMode: String, geminiAPIKey: String,
                             anthropicAuthMode: String, anthropicAPIKey: String, anthropicVertexProject: String,
                             openAIAPIKey: String) -> Bool {
        func present(_ s: String) -> Bool { !s.trimmingCharacters(in: .whitespaces).isEmpty }
        switch provider {
        case LLMProvider.anthropic.rawValue:
            if anthropicAuthMode == AnthropicAuthMode.vertex.rawValue { return present(anthropicVertexProject) }
            return present(anthropicAPIKey)
        case LLMProvider.openai.rawValue:
            return present(openAIAPIKey)
        default:
            if geminiAuthMode == GeminiAuthMode.adc.rawValue { return true }
            return present(geminiAPIKey)
        }
    }
    
    private func updateSecret(key: String, value: String) {
        KeychainManager.shared.updateSecrets { $0[key] = value }
        secretsCache = nil
    }
}

/// One `dictionaryRepresentation()` of a store, read with `UserDefaults`' own coercions, so that
/// `ConfigManager.init` asks cfprefsd once rather than once per key (#401). The representation
/// covers the same search list `object(forKey:)` does: arguments, the suite, the global domain and
/// registered defaults.
struct DefaultsSnapshot {
    private let values: [String: Any]

    init(_ store: UserDefaults) { values = store.dictionaryRepresentation() }

    func object(forKey key: String) -> Any? { values[key] }

    func string(forKey key: String) -> String? {
        switch values[key] {
        case let s as String: return s
        case let n as NSNumber: return n.stringValue
        default: return nil
        }
    }

    func integer(forKey key: String) -> Int {
        switch values[key] {
        case let n as NSNumber: return n.intValue
        // Strict, as UserDefaults is: leading space and a sign, then digits to the end ("7 " is 0).
        case let s as String: return Int(s.drop { $0 == " " || $0 == "\t" }) ?? 0
        default: return 0
        }
    }

    func double(forKey key: String) -> Double {
        switch values[key] {
        case let n as NSNumber: return n.doubleValue
        case let s as String: return (s as NSString).doubleValue
        default: return 0
        }
    }

    func bool(forKey key: String) -> Bool {
        switch values[key] {
        case let n as NSNumber: return n.boolValue
        // Only "yes", "true" (any case) and "1": UserDefaults reads "2" or "-1" as false.
        case let s as String:
            let lowered = s.lowercased()
            return lowered == "yes" || lowered == "true" || s == "1"
        default: return false
        }
    }
}
