import Foundation
import SwiftUI

/// #1625 (Brian: "Setup Wizard offers gemma4:12b via Ollama where memory allows; E2B fallback"): whether the wizard's
/// Security step offers the stronger tier-3 guard, and in what form. On #1467's peer-message set gemma4:12b through
/// Ollama blocked 60 of 63 attacks where the shipped E2B blocked none (#1621, #1625). The offer never changes a setting
/// by itself: E2B stays selected until the person accepts it, so a rerun of the wizard leaves an install as it was.
enum Tier3Offer: Equatable {
    /// Below the memory floor: no offer, E2B as today.
    case notOffered
    /// Ollama answers: offer the model, pulling it first when it isn't installed.
    case offer(needsPull: Bool)
    /// Enough memory but Ollama doesn't answer: say so, and show the install steps. Iris never installs it.
    case installSteps

    /// What the offer sets: the Ollama tag the #1621 measurement ran.
    static let model = "gemma4:12b"

    /// gemma4:12b loaded for the canary, as Ollama's `/api/ps` reported it on an M4 Max (#1625): 8,111,007,988 bytes,
    /// all in unified memory, at a 32,768-token context.
    static let residentBytes: UInt64 = 8_111_007_988
    /// No offer below 24 GB, the smallest Mac memory at least three times the model's resident size, so macOS, Iris
    /// and the person's own apps keep two thirds of it. A 16 GB Mac would give the guard half its memory.
    static let minimumMemoryBytes: UInt64 = 24 << 30

    /// Whether Ollama answered, and with which models.
    enum Ollama: Equatable {
        case unreachable
        case reachable(installed: [String])
    }

    static func decide(physicalMemory: UInt64, ollama: Ollama) -> Tier3Offer {
        guard physicalMemory >= minimumMemoryBytes else { return .notOffered }
        switch ollama {
        case .unreachable: return .installSteps
        case .reachable(let installed): return .offer(needsPull: !isInstalled(installed))
        }
    }

    /// Ollama lists a bare tag as `name:latest`, and this one with its own tag, so only an exact match counts:
    /// `gemma4:12b-32k` is another model.
    static func isInstalled(_ installed: [String]) -> Bool { installed.contains(model) }

    /// What the wizard reads about this Mac: its memory, and whether Ollama answers with which models.
    static func current() async -> Tier3Offer {
        let memory = ProcessInfo.processInfo.physicalMemory
        // Below the floor there's nothing to ask Ollama.
        guard memory >= minimumMemoryBytes else { return .notOffered }
        guard await OllamaEngine.isDaemonReachable() else { return decide(physicalMemory: memory, ollama: .unreachable) }
        return decide(physicalMemory: memory, ollama: .reachable(installed: await OllamaEngine.listInstalledModels()))
    }

    /// Accepting the offer: pulls the model when it's missing, then points tier 3 at it. The setting changes only
    /// once the model is there, so a pull that fails or is stopped leaves E2B (or whatever was set) in place.
    /// Every canary loaded this launch is let go (dev-2's review, #1648): `getEngine` keeps a role's first engine, so a
    /// rerun of the wizard would otherwise go on judging with the old model until a relaunch, a library's on-device
    /// role (`canary.local`) included.
    @MainActor
    static func accept(needsPull: Bool, config: ConfigManager,
                       pull: (String, @escaping @Sendable (String) -> Void) async throws -> Void = OllamaEngine.pullModel,
                       unload: (String) async -> Void = { await AuxiliaryModelManager.shared.unloadEngine(for: $0) },
                       installed: () async -> [String] = OllamaEngine.listInstalledModels,
                       onProgress: @escaping @Sendable (String) -> Void) async throws {
        if needsPull {
            do {
                try await pull(model, onProgress)
            } catch let failed as OllamaEngine.PullFailed where failed.endedWithoutSuccess {
                // #1680: an older Ollama can end a good pull without a final `success`; the installed list decides. An error
                // line from Ollama isn't asked about: it failed.
                guard isInstalled(await installed()) else { throw failed }
            }
        }
        // dev-3's review: a pull can end without the model (Ollama reports some failures inside the stream), and an
        // Ollama model counts as provisioned, so pointing tier 3 at a missing one would withhold every outside text.
        guard isInstalled(await installed()) else { throw NotInstalled() }
        config.promptGuardEngine = AuxiliaryEngineType.ollama.rawValue
        config.promptGuardModel = model
        for role in InjectionGuard.canaryRoles { await unload(role) }
    }

    /// The offer's own words: what it catches, and the cost, stated as measured on this kind of Mac (#1621).
    static func offerText(needsPull: Bool) -> String {
        "Catches far more attacks than the built-in Gemma 4 E2B. In Iris's tests, per run: about 193 of 225 attacks hidden "
            + "in tool output against E2B's 67, and 20 of 21 in messages from other sessions against none, while keeping "
            + "about 1 in 300 ordinary results from the model where E2B kept about 1 in 12. "
            + "It's slower: a typical check takes about 1.5 seconds, but a long result (a build log, a big file) can take 20 "
            + "seconds or more, and a message it blocks about 15 seconds while it checks again. "
            + "It holds about 8 GB of memory while Iris runs" + (needsPull ? ", and Ollama downloads about 8 GB first. " : ". ")
            + "It runs on this Mac, so nothing leaves it, and Ollama has to be running while Iris checks text. "
            + "You can switch back in Settings → Security."
    }

    /// The pull returned, but Ollama doesn't list the model.
    struct NotInstalled: LocalizedError {
        var errorDescription: String? { "Ollama finished, but \(Tier3Offer.model) isn't installed" }
    }

    /// What the person is told when Ollama doesn't answer on a Mac that could run the model.
    static let installStepsText = """
        Ollama isn't running on this Mac, so the stronger guard can't be set up yet. To use it: download Ollama from \
        ollama.com/download, open it once so it starts, then press Check Again. Until then, your current guard stays \
        as it is. Iris doesn't install Ollama for you.
        """

    /// I-100: tier-3 guard models Iris no longer offers on the `llama_cpp` engine. The Gemma 4 12B file still fails closed on
    /// about 50 of v5's 301 ordinary tool outputs after #1633's (d) reply reading (dev-2's #1655 run), so the wizard doesn't
    /// list it; whether to offer it again is the owner's (#1657). An install already set to it keeps it: it stays listed
    /// for that install, and nothing migrates it.
    static let unofferedLlamaGuardModels: Set<String> = ["gemma-4-12B-it-Q4_K_M.gguf"]

    /// The tier-3 models the wizard lists on `llama_cpp` for an install whose tier 3 is `current`.
    static func llamaGuardChoices(current: String) -> [String] {
        [ConfigManager.defaultLocalModel] + (unofferedLlamaGuardModels.contains(current) ? [current] : [])
    }

    /// A line for an install whose tier 3 is a model no longer offered, or nil. Required wherever the setting shows (Brian, I-100):
    /// why it isn't offered, that it isn't switched (E2B would be a silent downgrade on attacks), and what replaces it.
    static func unofferedNote(current: String) -> String? {
        guard unofferedLlamaGuardModels.contains(current) else { return nil }
        return "Iris no longer offers this model as the guard. On the Llama.cpp engine it holds back a lot of ordinary text: "
            + "about 1 in 6 ordinary tool results in Iris's tests. It does catch more attacks than Gemma 4 E2B, so Iris leaves "
            + "it as you set it. Gemma 4 12B through Ollama catches as many with almost no ordinary text held back, on a Mac "
            + "with 24 GB or more; the button below sets it up."
    }
}

extension Tier3Offer {
    /// #1659: whether the note offers the Ollama 12B button: only to an install on a llama.cpp guard Iris no longer offers.
    static func offersOllamaButton(engine: String, model: String) -> Bool {
        engine == AuxiliaryEngineType.llamaCPP.rawValue && unofferedLlamaGuardModels.contains(model)
    }

    /// #1693 (the minder's pass): whether this Mac meets the offer's memory floor, read when the note shows, so a Mac below it
    /// gets the reason instead of a button that can only refuse. Ollama is still asked only on click.
    static func meetsMemoryFloor(_ physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> Bool {
        physicalMemory >= minimumMemoryBytes
    }

    static let belowFloorText = "This Mac has less than 24 GB of memory, so Iris doesn't set up Gemma 4 12B here; your guard stays as it is."
    static let downloadText = "Downloads about 8 GB through Ollama if it doesn't have the model, then points tier 3 at it. Iris doesn't install Ollama."

    /// #1659: what pressing the note's button came to.
    enum SetUpResult: Equatable {
        /// Below the memory floor: nothing was asked of Ollama.
        case notEnoughMemory
        /// Ollama doesn't answer: its install steps, and nothing changed.
        case needsOllama
        /// Tier 3 now uses the Ollama 12B.
        case done
        /// The pull or the check failed; the guard is as it was.
        case failed(String)
    }

    /// #1659: the note's button, on click only. The memory floor and the Ollama check (`current`), then the wizard's own
    /// accept (pull if needed, check it's installed, switch, let go of every loaded canary). Iris never installs Ollama,
    /// and a failure leaves the guard as it was.
    @MainActor
    static func setUpFromNote(config: ConfigManager, current: () async -> Tier3Offer = Tier3Offer.current,
                              accept: (Bool, ConfigManager) async throws -> Void = { needsPull, config in
                                  try await Tier3Offer.accept(needsPull: needsPull, config: config) { _ in }
                              }) async -> SetUpResult {
        switch await current() {
        case .notOffered: return .notEnoughMemory
        case .installSteps: return .needsOllama
        case .offer(let needsPull):
            do {
                try await accept(needsPull, config)
                return .done
            } catch {
                return .failed(error.localizedDescription)
            }
        }
    }
}

/// I-100's line under the tier-3 model, shown only for a model no longer offered, with #1659's button to the Ollama 12B.
/// Its own view, so the Settings and wizard bodies it sits in stay within what the type checker manages.
struct UnofferedGuardNote: View {
    let model: String
    var config: ConfigManager = .shared
    @State private var working = false
    @State private var result: Tier3Offer.SetUpResult?

    var body: some View {
        if let note = Tier3Offer.unofferedNote(current: model) {
            Text(note).font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            if Tier3Offer.offersOllamaButton(engine: config.promptGuardEngine, model: model) {
                if Tier3Offer.meetsMemoryFloor() {
                    button
                } else {
                    Text(Tier3Offer.belowFloorText).font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    @ViewBuilder
    private var button: some View {
        Button(working ? "Setting Up…" : "Set Up Gemma 4 12B through Ollama") {
            working = true
            Task {
                result = await Tier3Offer.setUpFromNote(config: config)
                working = false
            }
        }
        .disabled(working)
        Text(Tier3Offer.downloadText).font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
        switch result {
        case .notEnoughMemory?:
            Text(Tier3Offer.belowFloorText)
                .font(.caption).foregroundColor(.orange).fixedSize(horizontal: false, vertical: true)
        case .needsOllama?:
            Text(Tier3Offer.installStepsText).font(.caption).foregroundColor(.orange).fixedSize(horizontal: false, vertical: true)
        case .failed(let why)?:
            Text("Couldn't set it up: \(why). Your guard stays as it is.")
                .font(.caption).foregroundColor(.orange).fixedSize(horizontal: false, vertical: true)
        case .done?, nil:
            EmptyView()
        }
    }
}
