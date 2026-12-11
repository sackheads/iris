import Testing
import Foundation
@testable import IrisKit

/// #1625: the Setup Wizard offers gemma4:12b through Ollama where memory allows, keeps E2B otherwise, and never
/// changes the tier-3 setting until the offer is accepted and the model is there.
@MainActor
@Suite("the wizard's stronger tier-3 offer (#1625)", .timeLimit(.minutes(1)))
struct Tier3OfferTests {
    private let enough = Tier3Offer.minimumMemoryBytes
    private let short = Tier3Offer.minimumMemoryBytes - 1

    @Test("the floor sits above the model's measured resident size")
    func floorAboveResident() {
        #expect(Tier3Offer.residentBytes > 0)
        #expect(Tier3Offer.minimumMemoryBytes >= 3 * Tier3Offer.residentBytes, "the guard takes at most a third")
        // Mac memory sizes as `physicalMemory` reports them: 16 GB gets no offer, 24 GB and up does.
        #expect(Tier3Offer.decide(physicalMemory: 16 << 30, ollama: .unreachable) == .notOffered)
        #expect(Tier3Offer.decide(physicalMemory: 18 << 30, ollama: .unreachable) == .notOffered)
        #expect(Tier3Offer.decide(physicalMemory: 24 << 30, ollama: .unreachable) == .installSteps)
        #expect(Tier3Offer.decide(physicalMemory: 48 << 30, ollama: .reachable(installed: ["gemma4:12b"])) == .offer(needsPull: false))
    }

    @Test("below the floor there's no offer, whether or not Ollama is there")
    func lowMemoryNoOffer() {
        #expect(Tier3Offer.decide(physicalMemory: short, ollama: .reachable(installed: ["gemma4:12b"])) == .notOffered)
        #expect(Tier3Offer.decide(physicalMemory: short, ollama: .unreachable) == .notOffered)
    }

    @Test("with the memory: Ollama answering is an offer, pulling only when the exact tag is missing; Ollama absent shows the steps")
    func enoughMemory() {
        #expect(Tier3Offer.decide(physicalMemory: enough, ollama: .reachable(installed: ["gemma4:12b"])) == .offer(needsPull: false))
        #expect(Tier3Offer.decide(physicalMemory: enough, ollama: .reachable(installed: [])) == .offer(needsPull: true))
        #expect(Tier3Offer.decide(physicalMemory: enough, ollama: .reachable(installed: ["gemma4:12b-32k", "gemma4:e4b"]))
                == .offer(needsPull: true), "another tag of the family isn't the measured model")
        #expect(Tier3Offer.decide(physicalMemory: enough, ollama: .unreachable) == .installSteps)
    }

    private func withConfig(_ body: (ConfigManager) async throws -> Void) async rethrows {
        let name = "iris-tier3offer-\(UUID().uuidString)"
        let store = UserDefaults(suiteName: name)!
        defer {
            store.removePersistentDomain(forName: name)
            IrisDefaults.removeSuiteFile(named: name, in: IrisDefaults.preferencesDirectory)
        }
        try await body(ConfigManager(store: store))
    }

    private struct PullFailed: Error {}

    @Test("tier 3's roles are one list: each is a tier-3 role, and a role off it isn't (#1648)")
    func canaryRolesAreTier3() {
        #expect(Set(InjectionGuard.canaryRoles).count == InjectionGuard.canaryRoles.count)
        for role in InjectionGuard.canaryRoles { #expect(ModelLoadPurpose(role: role) == .guardTier3, "\(role)") }
        // A tier-3 role exists only by being on the list, so the list a model change unloads can't miss one.
        for role in ["canary.other", "vibecop", "vision", ""] { #expect(ModelLoadPurpose(role: role) != .guardTier3, "\(role)") }
    }

    @Test("accepting points tier 3 at the model, after the pull when one is needed")
    func acceptSets() async throws {
        try await withConfig { config in
            let before = (config.promptGuardEngine, config.promptGuardModel)
            #expect(before.0 == "llama_cpp" && before.1 == ConfigManager.defaultLocalModel, "a fresh install's guard is E2B")
            var pulled: [String] = []
            var unloaded: [String] = []
            try await Tier3Offer.accept(needsPull: true, config: config, pull: { name, _ in pulled.append(name) },
                                        unload: { unloaded.append($0) }, installed: { ["gemma4:12b"] }, onProgress: { _ in })
            #expect(unloaded == InjectionGuard.canaryRoles, "every canary loaded this launch is let go, so the next check uses the new model")
            #expect(unloaded.contains(InjectionGuard.libraryLocalRole), "a library's on-device canary too (#1648)")
            #expect(unloaded.contains(CloudAuxiliaryEngine.fallbackRole), "and the local guard that stands in for a routed one (#1662)")
            #expect(pulled == ["gemma4:12b"])
            #expect(config.promptGuardEngine == "ollama" && config.promptGuardModel == "gemma4:12b")
        }
        try await withConfig { config in
            try await Tier3Offer.accept(needsPull: false, config: config, pull: { _, _ in Issue.record("no pull when installed") },
                                        unload: { _ in }, installed: { ["gemma4:12b"] }, onProgress: { _ in })
            #expect(config.promptGuardEngine == "ollama" && config.promptGuardModel == "gemma4:12b")
        }
    }

    @Test("a pull that returns without the model leaves the guard as it was (dev-3's review)")
    func pullWithoutModelKeepsGuard() async {
        await withConfig { config in
            await #expect(throws: Tier3Offer.NotInstalled.self) {
                try await Tier3Offer.accept(needsPull: true, config: config, pull: { _, _ in },
                                            unload: { _ in Issue.record("nothing is unloaded") },
                                            installed: { ["gemma4:12b-32k"] }, onProgress: { _ in })
            }
            #expect(config.promptGuardEngine == "llama_cpp" && config.promptGuardModel == ConfigManager.defaultLocalModel)
        }
    }

    @Test("a failed pull leaves E2B the guard")
    func failedPullKeepsE2B() async {
        await withConfig { config in
            await #expect(throws: PullFailed.self) {
                try await Tier3Offer.accept(needsPull: true, config: config, pull: { _, _ in throw PullFailed() },
                                            unload: { _ in Issue.record("nothing is unloaded when the pull fails") }, onProgress: { _ in })
            }
            #expect(config.promptGuardEngine == "llama_cpp" && config.promptGuardModel == ConfigManager.defaultLocalModel)
        }
    }

    @Test("a pull that ends without success sets the guard when Ollama lists the model, and fails when it doesn't (#1680)")
    func endedWithoutSuccessChecksTheList() async throws {
        let ended = OllamaEngine.PullFailed(model: "gemma4:12b", message: "the download ended before Ollama said it was done",
                                            endedWithoutSuccess: true)
        try await withConfig { config in
            try await Tier3Offer.accept(needsPull: true, config: config, pull: { _, _ in throw ended },
                                        unload: { _ in }, installed: { ["gemma4:12b"] }, onProgress: { _ in })
            #expect(config.promptGuardEngine == "ollama" && config.promptGuardModel == "gemma4:12b")
        }
        await withConfig { config in
            await #expect(throws: ended) {
                try await Tier3Offer.accept(needsPull: true, config: config, pull: { _, _ in throw ended },
                                            unload: { _ in Issue.record("nothing is unloaded") }, installed: { [] }, onProgress: { _ in })
            }
            #expect(config.promptGuardEngine == "llama_cpp")
        }
    }

    @Test("an error line from Ollama fails the offer even when the model is listed (#1680)")
    func errorLineFailsEvenIfListed() async {
        let error = OllamaEngine.PullFailed(model: "gemma4:12b", message: "no space left on device")
        await withConfig { config in
            await #expect(throws: error) {
                try await Tier3Offer.accept(needsPull: true, config: config, pull: { _, _ in throw error },
                                            unload: { _ in Issue.record("nothing is unloaded") }, installed: { ["gemma4:12b"] },
                                            onProgress: { _ in })
            }
            #expect(config.promptGuardEngine == "llama_cpp")
        }
    }

    @Test("the words say what it costs and that Iris installs nothing")
    func words() {
        #expect(Tier3Offer.offerText(needsPull: true).contains("20 seconds or more") && Tier3Offer.offerText(needsPull: true).contains("about 15 seconds"))
        #expect(Tier3Offer.offerText(needsPull: true).contains("downloads about 8 GB"))
        #expect(!Tier3Offer.offerText(needsPull: false).contains("downloads"))
        #expect(Tier3Offer.offerText(needsPull: false).contains("8 GB of memory") && Tier3Offer.offerText(needsPull: false).contains("Settings → Security"))
        #expect(Tier3Offer.installStepsText.contains("ollama.com/download") && Tier3Offer.installStepsText.contains("doesn't install Ollama"))
        #expect(Tier3Offer.installStepsText.contains("your current guard stays"), "a rerun may have another guard set")
    }
}

/// I-100: the Gemma 4 12B file isn't offered as the tier-3 guard on llama.cpp while #1633 stands; an install already set to
/// it keeps it, and the Ollama offer is unchanged.
@MainActor
@Suite("the 12B gguf isn't offered as the llama.cpp guard (I-100)")
struct UnofferedGuardModelTests {
    private let gguf12B = "gemma-4-12B-it-Q4_K_M.gguf"

    @Test("a fresh or E2B install sees only E2B; an install set to the 12B file still sees it, with the note")
    func choices() {
        #expect(Tier3Offer.llamaGuardChoices(current: ConfigManager.defaultLocalModel) == [ConfigManager.defaultLocalModel])
        #expect(Tier3Offer.llamaGuardChoices(current: "") == [ConfigManager.defaultLocalModel])
        #expect(Tier3Offer.llamaGuardChoices(current: gguf12B) == [ConfigManager.defaultLocalModel, gguf12B],
                "an existing setting stays selectable, never migrated")
        let note = Tier3Offer.unofferedNote(current: gguf12B) ?? ""
        // The review-minder's wording: what it holds back, the trade-off it's kept for, and the replacement. No issue number.
        #expect(note.contains("holds back a lot of ordinary text") && note.contains("about 1 in 6 ordinary tool results"), "why it isn't offered, as measured (#1657)")
        #expect(note.contains("catch more attacks than Gemma 4 E2B") && note.contains("leaves it as you set it"), "kept, and why")
        #expect(note.contains("Gemma 4 12B through Ollama") && note.contains("24 GB or more") && note.contains("button below"), "the replacement")
        #expect(!note.contains("#"), "nothing a user can't act on")
        #expect(Tier3Offer.unofferedNote(current: ConfigManager.defaultLocalModel) == nil)
    }

    @Test("the button's flow: the memory floor, then Ollama, then the wizard's accept; a failure leaves the guard as it was (#1659)")
    func setUpFromNote() async {
        let suite = "iris-1659-\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suite)!
        defer {
            store.removePersistentDomain(forName: suite)
            IrisDefaults.removeSuiteFile(named: suite, in: IrisDefaults.preferencesDirectory)
        }
        let config = ConfigManager(store: store)
        config.promptGuardEngine = AuxiliaryEngineType.llamaCPP.rawValue
        config.promptGuardModel = gguf12B
        let accepted = Locked<[Bool]>([])
        func run(_ offer: Tier3Offer, failing: Bool = false) async -> Tier3Offer.SetUpResult {
            await Tier3Offer.setUpFromNote(config: config, current: { offer }, accept: { needsPull, _ in
                accepted.mutate { $0.append(needsPull) }
                if failing { throw Tier3Offer.NotInstalled() }
            })
        }
        #expect(await run(.notOffered) == .notEnoughMemory)
        #expect(await run(.installSteps) == .needsOllama)
        #expect(accepted.value.isEmpty, "nothing pulled or switched below the floor or without Ollama")
        if case .failed = await run(.offer(needsPull: true), failing: true) {} else { Issue.record("a failed pull is a failure") }
        #expect(config.promptGuardEngine == "llama_cpp" && config.promptGuardModel == gguf12B, "a failure leaves the guard as it was")
        #expect(await run(.offer(needsPull: false)) == .done)
        #expect(accepted.value == [true, false], "the offer's own pull decision reaches accept")
    }

    @Test("the button shows only for an install on a model no longer offered (#1659)")
    func buttonOnlyOnTheGguf() {
        #expect(Tier3Offer.offersOllamaButton(engine: "llama_cpp", model: gguf12B))
        #expect(!Tier3Offer.offersOllamaButton(engine: "llama_cpp", model: ConfigManager.defaultLocalModel))
        #expect(!Tier3Offer.offersOllamaButton(engine: "ollama", model: Tier3Offer.model))
        #expect(!Tier3Offer.offersOllamaButton(engine: "cloud", model: gguf12B), "a cloud guard with a stale model name isn't on the gguf")
        // The minder's #1693 pass: below the floor the note gives the reason, not a button; the download size is said up front.
        #expect(!Tier3Offer.meetsMemoryFloor(16 << 30) && Tier3Offer.meetsMemoryFloor(24 << 30))
        #expect(Tier3Offer.belowFloorText.contains("less than 24 GB"))
        #expect(Tier3Offer.downloadText.contains("about 8 GB") && Tier3Offer.downloadText.contains("doesn't install Ollama"))
    }

    @Test("the download list still knows the file (Vibecop offers it) and the Ollama offer's model is unchanged")
    func elsewhereUnchanged() {
        #expect(ModelDownloader.shared.knownModels[gguf12B] != nil)
        #expect(Tier3Offer.model == "gemma4:12b")
    }
}
