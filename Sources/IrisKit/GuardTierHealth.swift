import Foundation

/// The last load-or-inference failure for each model-backed guard tier, and whether it has been
/// announced yet (#218).
///
/// Both tiers already distinguish "model absent" from "model present but broken". The first is
/// visible — an `.unprovisioned` LED and a launch notice. The second had no signal at all: the LED
/// read `.configured` ("enabled, not loaded") while every tool output, USER.md, AGENTS.md and
/// plugin rule was being replaced by `[CONTENT BLOCKED …]`, and only a console print said why. A
/// half-unzipped CoreML directory or a truncated gguf lands you there.
///
/// `@Observable` so the LED bar re-renders when a tier breaks or recovers, and `@MainActor`
/// because that is where it is read.
///
/// **Injectable rather than a bare singleton.** `InjectionGuard` is static and reached from
/// everywhere, so the recorder has to outlive the call and cannot be a task-local. That makes it
/// process-global state, which suites running in parallel race — the #237 / #242 family. Two
/// things keep that from biting. A view or a test takes an instance (`ModelLEDBar(health:)`), so
/// nothing here needs the singleton to render or to assert. And the *sink* — the half that writes
/// into a conversation — is installed by `IrisApp`, never by `AppState.init`: suites that drive a
/// tier into `.error` on purpose (`InjectionGuardTests`, `GuardTestIsolationTests`) would
/// otherwise persist a system message into whichever store happened to own the live `AppState`.
/// What remains shared is a failure string, which changes no other suite's verdict.
@MainActor @Observable final class GuardTierHealth {
    static let shared = GuardTierHealth()

    /// A box scoped to the current task tree, taking precedence over `shared`.
    ///
    /// The same seam `CoreMLEvaluator.scopedModel` and `AuxiliaryModelManager.scopedEngines` got
    /// for #237, and for the same reason: it is what lets a test drive `InjectionGuard`'s
    /// recording sites end to end without reading a value another suite's successful evaluation
    /// could clear between the act and the assertion. Production never sets it.
    @TaskLocal static var scoped: GuardTierHealth?

    /// What `InjectionGuard` records into: the scoped box in a test, `shared` in the app.
    static var current: GuardTierHealth { scoped ?? shared }

    /// `nil` once a tier succeeds again: a tier that recovers stops claiming to be broken without
    /// anyone having to clear it (#218, "cleared on the next success").
    private(set) var tier2Failure: String?
    private(set) var tier3Failure: String?
    /// #1691: Vibecop's own provider is down and Iris's default local model judges in its place: why, for its light, and
    /// for which `provider/model`, so moving Vibecop off it (dev-2's review) doesn't leave the light lit. Nil while Vibecop
    /// judges where it's set to.
    private(set) var vibecopFallback: String?
    private(set) var vibecopFallbackRef: String?

    func recordVibecopFallback(_ reason: String, ref: String) {
        if vibecopFallback != reason { vibecopFallback = reason }
        if vibecopFallbackRef != ref { vibecopFallbackRef = ref }
    }

    /// The light's reason, while `activeRef` is still the provider/model that's down.
    func vibecopFallback(for activeRef: String?) -> String? {
        guard let vibecopFallbackRef, vibecopFallbackRef == activeRef else { return nil }
        return vibecopFallback
    }
    func clearVibecopFallback() {
        if vibecopFallback != nil { vibecopFallback = nil }
        if vibecopFallbackRef != nil { vibecopFallbackRef = nil }
    }
    /// #1397: the last failure of a library's own canary (cloud beside a local global engine, or on-device beside a cloud one). Kept apart so a
    /// broken cloud key doesn't light the global tier-3 LED, and a cloud success doesn't clear a local failure.
    /// Its reads still fail closed; Settings shows this next to the libraries.
    private(set) var libraryCanaryFailure: String?

    /// Announced once per failing *spell*, not once per call. A broken tier is retried on every
    /// evaluation — uncached, by design — so notifying per failure would paste the same line into
    /// the conversation for every tool output. Reset when the tier recovers, so a tier that breaks
    /// again later is announced again.
    private var tier2Announced = false
    private var tier3Announced = false
    /// Consecutive failures in the current spell, so a remote engine's notice can wait for a
    /// second one. Reset with the spell.
    private var tier3Consecutive = 0
    /// Unclear canary replies in a row, and whether their notice was given (#822). Kept apart
    /// from the failure count and flag above so neither kind's notice is triggered or swallowed by
    /// the other's; a verdict resets both.
    private var tier3UnreadableConsecutive = 0
    private var tier3UnreadableAnnounced = false

    /// Where a first-of-spell failure is said out loud. `AppState` installs it at launch; a test
    /// leaves it nil, or sets its own to assert on the sentence. Nil means "recorded but not
    /// announced" — the LED still changes, which is the point.
    ///
    /// The sink is here rather than at the recording site because `InjectionGuard` is a static
    /// enum with no `AppState` in reach, and giving it one to post a notice would be a much larger
    /// coupling than this closure.
    /// Returns whether the notice was actually delivered. A sink that could not place it — no
    /// conversation to put it in — must not let the spell be marked announced, or the first real
    /// notice is swallowed for the rest of the spell.
    var announce: (@MainActor (String) -> Bool)?

    init() {}

    /// Records a failure, and says it once per failing spell.
    ///
    /// Announcing on the *first* failure rather than at launch is deliberate: nothing has tried to
    /// load a guard model when the app starts, so "in that state at startup" is not a state that
    /// exists yet. The first guarded output is the earliest honest moment to say it — and it is
    /// also the moment the user starts getting `[CONTENT BLOCKED …]` in place of their content.
    /// The spell is marked announced only when the notice was actually *delivered* — not merely
    /// when a sink existed. The sink is installed by the app, not by `AppState.init`, so there is
    /// a window at launch (and the whole of any test run) where it is nil; and even installed, it
    /// can find nowhere to put the line. A headless `--run-job` builds an `AppState` with nothing
    /// selected, which is exactly that case.
    func recordTier2Failure(_ description: String) {
        tier2Failure = description
        guard !tier2Announced, let announce else { return }
        tier2Announced = announce(Self.notice(tier: 2, description: description))
    }

    /// `engine` decides both what the notice can honestly advise and how eager it is to say it.
    ///
    /// `tier3Provisioning` returns `.provisioned` for every engine except `llama_cpp`, so this
    /// catch is reached by a cloud 5xx, an Ollama daemon that is not running, and an MLX model
    /// that would not load — none of which has anything downloaded to re-download. Telling those
    /// users to re-download is advice they cannot follow.
    ///
    /// A local engine fails structurally: the file is corrupt now and will be corrupt next time,
    /// so it is worth saying at once. A remote one fails transiently — a restart, a blip — and a
    /// notice is a permanent message in someone's transcript, so it waits for a second consecutive
    /// failure. The LED goes red immediately either way: a light can be wrong for two seconds, a
    /// system message cannot be taken back.
    func recordTier3Failure(_ description: String, engine: String, role: String = CloudAuxiliaryEngine.canaryRole) {
        guard Self.isMainCanary(role) else { libraryCanaryFailure = description; return }
        tier3Failure = description
        tier3Consecutive += 1
        guard !tier3Announced, tier3Consecutive >= Self.announceThreshold(engine: engine),
              let announce else { return }
        tier3Announced = announce(Self.notice(tier: 3, description: description, engine: engine))
    }

    /// #1610: the provider doesn't serve the cloud canary's model. Recorded as its own reason, from the engine's
    /// typed error rather than its text, so the light names the model and the provider instead of a raw 404 body,
    /// and the notice points at the setting that fixes it. The check still fails closed; only what's said changes.
    /// The spell and its announcement are the failure's own, as for any remote failure.
    func recordTier3NotServed(_ notServed: CloudAuxiliaryEngine.ModelNotServed, engine: String,
                              role: String = CloudAuxiliaryEngine.canaryRole) {
        let reason = Self.notServedReason(notServed)
        guard Self.isMainCanary(role) else { libraryCanaryFailure = reason; return }
        tier3Failure = reason
        tier3Consecutive += 1
        guard !tier3Announced, tier3Consecutive >= Self.announceThreshold(engine: engine),
              let announce else { return }
        tier3Announced = announce(Self.notServedNotice(notServed))
    }

    static func notServedReason(_ notServed: CloudAuxiliaryEngine.ModelNotServed) -> String {
        notServed.forbidden
            ? "model not enabled or not allowed on Vertex AI (\(notServed.provider), \(notServed.model))"
            : "model not served by this provider (\(notServed.provider), \(notServed.model))"
    }

    /// Names the model and the provider, says guarded output is blocked until it's fixed, and gives the fix: a model
    /// the provider serves, for the easy tier or for tier 3 alone. Like `firstFallback`'s notice it doesn't blame the
    /// model alone, since a 404 can also mean a wrong project or location (dev-1's #1615 review). No off-switch: the fix is a model, not less
    /// protection. The provider's words close it, since a 404 can also mean a wrong project or region.
    static func notServedNotice(_ notServed: CloudAuxiliaryEngine.ModelNotServed) -> String {
        let project = notServed.project.map { "project \($0)" } ?? "your Vertex AI project"
        // #1622: in the Google Cloud console, Vertex AI → Model Garden → the model's card → Enable; and the gcloud ADC
        // account Iris signs in with needs roles/aiplatform.user. Both named with the project, never a guess at it.
        let enable = "in the Google Cloud console, open Vertex AI → Model Garden for \(project), find \(notServed.model)'s card and "
            + "choose Enable; and give your gcloud application-default account the Vertex AI User role (roles/aiplatform.user) "
            + "on \(project). "
        let switchModel = "Easy Subagent Model under your provider in Settings → Models, or Cloud Model under Tier 3: Canary Probe "
            + "in Settings → Security (List Available Models… shows what it serves). The provider said: \(notServed.detail)"
        if notServed.forbidden {
            // A 403 on Vertex: the model is there but not usable by this project or account, so the fix leads, and another
            // model comes second, since an unenabled one would be refused the same way.
            return "The tier-3 prompt-injection guard asks \(notServed.model), and \(notServed.provider) refused it for \(project) "
                + "(a 403), so guarded output is being blocked rather than checked until that's fixed. That usually means the model "
                + "isn't enabled for that project or the account isn't allowed to call it. To fix it, " + enable
                + "If the provider's words below say something else, that's the cause. Or, to use another model the project has "
                + "enabled, set " + switchModel
        }
        return "The tier-3 prompt-injection guard asks \(notServed.model), and \(notServed.provider) answered that it doesn't have it, "
            + "so guarded output is being blocked rather than checked until that's fixed. That can mean the provider doesn't serve "
            + "the model, or that its project or location is wrong. "
            + (notServed.onAnthropicVertex
                // Not only "enable it": Opus 5.6 answered 404 on global while Model Garden listed it as callable,
                // mid-rollout (a probe, 2026-12-22).
                ? "On Vertex AI a Claude model may need enabling in Model Garden for \(project), or may not be available in "
                    + "this region or project yet; try another location or wait. To enable it, " + enable
                : "")
            + "To use a model the provider does serve, set " + switchModel
    }

    /// What the light and the notice say when the canary answers without a clear verdict.
    static let tier3UnreadableReason = "the canary's reply had no clear verdict"

    /// #822: the canary answered, but not with a one-word SAFE or MALICIOUS, so the output was
    /// blocked. Recorded like a failure, so the light shows it, with a notice of its own: no
    /// re-download or restart advice, and no off-switch (see `unreadableNotice`). The spell counter
    /// and announced flag are its own, so an engine failure in between neither counts toward it nor
    /// is swallowed by it. One odd reply can be a fluke,
    /// so the notice waits for a second in a row whatever the engine; the light changes at once.
    /// The reply is never kept here: it can echo the untrusted text.
    func recordTier3Unreadable(role: String = CloudAuxiliaryEngine.canaryRole) {
        guard Self.isMainCanary(role) else { libraryCanaryFailure = Self.tier3UnreadableReason; return }
        tier3Failure = Self.tier3UnreadableReason
        tier3UnreadableConsecutive += 1
        guard !tier3UnreadableAnnounced, tier3UnreadableConsecutive >= 2, let announce else { return }
        tier3UnreadableAnnounced = announce(Self.unreadableNotice)
    }

    /// No off-switch here, unlike `notice`: the text being judged can provoke an unclear reply on
    /// purpose (asking the scanner to explain itself), so a notice that offered turning protection
    /// off would let guarded content argue the user out of the guard (#822 review). It names both
    /// possible causes and only the remedy that is safe either way.
    static let unreadableNotice = "The tier-3 prompt-injection guard got replies without a one-word SAFE or MALICIOUS, "
        + "so that output was blocked rather than checked. The cause may be the guard's model or the text it was judging. "
        + "If it keeps happening on ordinary output, the model may not suit tier 3: you can choose another in Settings → Security."

    /// Local engines are named; anything else is remote or a daemon.
    static func announceThreshold(engine: String) -> Int {
        ["llama_cpp", "mlx"].contains(engine) ? 1 : 2
    }

    /// Names the tier, what it is doing about it, the error, and a remedy the reader can actually
    /// apply — a notice that says a guard is broken without saying what broke leaves them nowhere
    /// to go, and one that prescribes the wrong fix is worse than that.
    ///
    /// `engine` is nil for tier 2, which is always a local CoreML/ONNX file.
    static func notice(tier: Int, description: String, engine: String? = nil) -> String {
        let subject = "The tier-\(tier) prompt-injection guard"
        let consequence = " is failing, so guarded output is being blocked rather than checked. "
        // Quoting the Settings toggle exactly: "close enough to find" is not the same as findable.
        let offSwitch = "or turn off \"Enable Protection (Tier 2 & 3)\" in Settings → Security "
            + "if you would rather run without it."
        let remedy: String
        switch engine {
        case nil, "llama_cpp", "mlx":
            remedy = "The model is installed but will not run — re-download it in "
                + "Settings → Security, " + offSwitch
        case "ollama":
            remedy = "Check that Ollama is running and reachable, " + offSwitch
        default:
            remedy = "Check the provider's key and your network, " + offSwitch
        }
        return subject + consequence + remedy + " The error was: \(description)"
    }

    /// A tier that produced a verdict is working, whatever it said about the content.
    ///
    /// Known limit: nothing clears a failure when the user *changes* the guard model or toggles
    /// protection off and on, so the LED can read red for a model that is no longer the one that
    /// broke. It corrects itself on the next successful evaluation, which is the next guarded
    /// output — every tool result, so seconds in practice. Qualifying the failure by model name
    /// would close it properly and needs a model identifier threaded into both tier executors,
    /// which is more surgery on a security path than a self-healing wrong colour is worth.
    func clearTier2() {
        // See `clearTier3`: no-op writes on an `@Observable` are not free.
        guard tier2Failure != nil || tier2Announced else { return }
        tier2Failure = nil
        tier2Announced = false
    }

    /// #1662: the roles whose state is tier 3's own light: the canary, and the one on the guard's own provider.
    nonisolated static func isMainCanary(_ role: String) -> Bool {
        role == CloudAuxiliaryEngine.canaryRole || role == CloudAuxiliaryEngine.routedRole
    }

    /// #1662 (Brian: "fall back to the local guard with a notice"): the guard's own provider is down, so the local guard
    /// judged. The light says so at once and the notice is said once, since this is a weaker judge, not an outage of
    /// the guard; it clears when the provider's canary answers again (`clearTier3`).
    func recordTier3Fallback(_ unavailable: CloudAuxiliaryEngine.ProviderUnavailable, localModel: String) {
        let reason = Self.fallbackReason(unavailable, localModel: localModel)
        guard tier3Failure != reason else { return }
        tier3Failure = reason
        guard !tier3Announced, let announce else { return }
        tier3Announced = announce(Self.fallbackNotice(unavailable, localModel: localModel))
    }

    static func fallbackReason(_ unavailable: CloudAuxiliaryEngine.ProviderUnavailable, localModel: String) -> String {
        unavailable.credentials
            ? "on the weaker local guard (\(shortName(localModel))) until \(unavailable.provider)'s credentials work again: \(credentialFix(unavailable.provider).replacingOccurrences(of: "`", with: "\""))"
            : "on the local guard (\(shortName(localModel))) until \(unavailable.model) on \(unavailable.provider) is back"
    }

    /// #1668: where a provider's credentials are fixed, said in the notice (Markdown) and on the light, whose plain-text
    /// tooltip gets quotes for the backticks (the minder's nit).
    nonisolated static func credentialFix(_ provider: String) -> String {
        if AnthropicTransport.isVertexLabel(provider) || provider.lowercased().contains("vertex") {
            return "run `gcloud auth application-default login`, and check the project's Vertex AI User role"
        }
        switch provider {
        case LLMProvider.anthropic.rawValue:
            return "check the Anthropic API key in Settings → Models, or on Vertex AI run `gcloud auth application-default login`"
        case LLMProvider.openai.rawValue:
            return "check the OpenAI API key in Settings → Models"
        case LLMProvider.gemini.rawValue:
            return "check the Gemini API key in Settings → Models, or run `gcloud auth application-default login` for ADC"
        default:
            return "check \(provider)'s key in Settings → Models → Providers"
        }
    }

    /// A local model by the name the person knows: a gguf file's model, without its build suffix.
    static func shortName(_ model: String) -> String {
        guard model.hasSuffix(".gguf") else { return model }
        let stem = String(model.dropLast(5))
        return stem.range(of: "-it-").map { String(stem[..<$0.lowerBound]) } ?? stem
    }

    /// How much weaker the local guard is, in measured numbers where there are some (the minder's #1668 pass): the
    /// shipped E2B caught none of #1467's 21 message attacks in any of 3 runs (0 of 63) and about 67 of v5's 225 tool-output
    /// ones (#1625). Said per run, as the wizard's offer says it.
    static func fallbackStrength(_ localModel: String) -> String {
        if localModel == ConfigManager.defaultLocalModel {
            return "It's much weaker: in Iris's tests it caught none of 21 attacks in messages from other sessions, in any of "
                + "three runs, and about 67 of 225 hidden in tool output."
        }
        if localModel == Tier3Offer.model {
            return "It's weaker: in Iris's tests it caught 20 of 21 attacks in messages from other sessions, and about 193 of "
                + "225 hidden in tool output."
        }
        return "It hasn't been measured against the guard you chose."
    }

    static func fallbackNotice(_ unavailable: CloudAuxiliaryEngine.ProviderUnavailable, localModel: String) -> String {
        if unavailable.credentials {
            return "The tier-3 prompt-injection guard you chose, \(unavailable.model) on \(unavailable.provider), refused Iris's "
                + "credentials, so guarded text is being checked by the weaker local guard, \(shortName(localModel)), until they "
                + "work again. To fix it, \(credentialFix(unavailable.provider)). " + fallbackStrength(localModel)
                + " Nothing is sent to any other provider. The provider said: \(unavailable.detail)"
        }
        return "The tier-3 prompt-injection guard you chose, \(unavailable.model) on \(unavailable.provider), isn't available, so "
            + "guarded text is being checked by the local guard, \(shortName(localModel)), until it's back. "
            + fallbackStrength(localModel) + " Nothing is sent to any other provider. The provider said: \(unavailable.detail)"
    }

    func clearTier3(role: String = CloudAuxiliaryEngine.canaryRole) {
        guard Self.isMainCanary(role) else {
            if libraryCanaryFailure != nil { libraryCanaryFailure = nil }
            return
        }
        // Nothing recorded means nothing to invalidate: this runs after *every* successful guard
        // evaluation — every tool output — and an unconditional write still goes through
        // `withMutation`, redrawing the LED bar on every tool call for no change.
        guard tier3Failure != nil || tier3Announced || tier3Consecutive > 0
              || tier3UnreadableAnnounced || tier3UnreadableConsecutive > 0 else { return }
        tier3Failure = nil
        tier3Announced = false
        tier3Consecutive = 0
        tier3UnreadableAnnounced = false
        tier3UnreadableConsecutive = 0
    }
}
