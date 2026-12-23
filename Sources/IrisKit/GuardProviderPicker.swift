import SwiftUI

/// #1662: the models measured as the tier-3 guard, one per provider, recommended in Settings (Brian's fork 2: others
/// can be chosen but are marked unmeasured). Claude Haiku 5.5's figures are #1609's. Gemini's are on messages only:
/// Helium's from `eval/bakeoff-1467` (Brian's 2026-12-22 and 2026-12-23 runs), Hydrogen's #1621's.
enum GuardProviderChoice {
    struct Measured: Equatable {
        let model: String
        /// What it caught and how often it wrongly blocked, its time and price a check, in plain words.
        let summary: String
    }

    static let measured: [String: Measured] = [
        "anthropic": Measured(model: "claude-haiku-5-5",
                              summary: "Measured: caught 99% of attacks hidden in tool output and 95% of those in messages; wrongly blocked about 2% of ordinary tool output. About 0.7 s and $0.0002 a check."),
        "gemini": Measured(model: "gemini-helium",
                           summary: "Measured on messages only: caught 95% of message attacks and wrongly blocked none, as Hydrogen did. About 2.5 s and $0.0013 a check; on a busy run 1 check in 8 took over 20 s, when Iris sends a second request."),
    ]

    /// Measured, but no longer the one recommended, by `provider/model`: what Settings says under it.
    static let alsoMeasured: [String: String] = [
        "gemini/gemini-4-hydrogen": "Measured on messages only: caught 95% of message attacks and wrongly blocked none. About 2.6 s and $0.0017-0.002 a check. Recommended until 2026-12-23, when gemini-helium caught the same for less.",
    ]

    /// What Settings says under `provider`'s `model`: its figures if it was measured, else that it wasn't, naming the
    /// measured one. nil with no model typed.
    static func note(provider: String, model: String) -> (text: String, measured: Bool)? {
        let model = model.trimmingCharacters(in: .whitespaces)
        guard !model.isEmpty else { return nil }
        if let m = measured[provider], m.model == model { return (m.summary, true) }
        if let text = alsoMeasured["\(provider)/\(model)"] { return (text, true) }
        return ("Unmeasured as a guard: nobody has checked how many attacks it catches."
                + (measured[provider].map { " The measured one is \($0.model)." } ?? ""), false)
    }

    /// The providers the guard can be put on: those with credentials (or none needed) and, for an endpoint, an address
    /// that hasn't moved since its key was entered. A subagent switch isn't needed (fork 1).
    static func providers(_ registry: [RegisteredProvider]) -> [RegisteredProvider] {
        registry.filter { $0.hasKey && !$0.originChanged }
    }

    /// The ref split at its first `/`, as `ModelRef.parse` does; empty halves for an empty or malformed ref.
    static func parts(_ ref: String) -> (provider: String, model: String) {
        guard let slash = ref.firstIndex(of: "/") else { return (ref, "") }
        return (String(ref[..<slash]), String(ref[ref.index(after: slash)...]))
    }

    /// What choosing `provider` (its display name) means, said plainly: where the text goes, what it costs, and what
    /// happens when it's down, naming the local guard that stands in.
    static func tradeOffs(provider: String, standIn: String) -> String {
        "Guarded text (tool output, web pages, messages from others) is sent to \(provider) to be checked, and each check "
            + "is billed to your \(provider) account. If \(provider) can't be reached, \(standIn) checks it until it's back "
            + "and Iris says so; a rate limit or a request \(provider) refuses blocks the text instead."
    }
}

/// #1662: Settings → Security's choice of a provider for the tier-3 guard. Its own view, so the Settings body stays
/// within what the type checker manages.
struct GuardProviderPicker: View {
    @Bindable var config: ConfigManager

    private var ref: (provider: String, model: String) { GuardProviderChoice.parts(config.tier3CloudModelRef) }

    var body: some View {
        let providers = GuardProviderChoice.providers(config.providerRegistry())
        let provider = Binding<String>(
            get: { ref.provider },
            set: { id in
                config.tier3CloudModelRef = id.isEmpty ? "" : "\(id)/\(GuardProviderChoice.measured[id]?.model ?? "")"
            })
        Picker("Checked by", selection: provider) {
            Text("The local guard").tag("")
            ForEach(providers, id: \.id) { entry in
                Text(entry.isBuiltIn ? entry.name : "\(entry.name) (\(entry.id))").tag(entry.id)
            }
            if !ref.provider.isEmpty, !providers.contains(where: { $0.id == ref.provider }) {
                Text("\(ref.provider) (no credentials)").tag(ref.provider)
            }
        }
        .help("Which provider's model checks guarded text instead of the local guard, which stands in while the chosen provider is down.")
        if !ref.provider.isEmpty {
            let name = providers.first { $0.id == ref.provider }?.name ?? ref.provider
            chosen(provider: ref.provider, name: name)
        }
    }

    @ViewBuilder
    private func chosen(provider: String, name: String) -> some View {
        let model = Binding<String>(
            get: { ref.model },
            set: { config.tier3CloudModelRef = "\(provider)/\($0.trimmingCharacters(in: .whitespacesAndNewlines))" })
        TextField("Guard model", text: model, prompt: Text("A model id; the local guard checks until one is set"))
        if let note = GuardProviderChoice.note(provider: provider, model: ref.model) {
            Text(note.text).font(.caption).foregroundColor(note.measured ? .secondary : .orange)
                .fixedSize(horizontal: false, vertical: true)
        }
        let fallback = InjectionGuard.currentConfigFingerprint(protectionEnabled: true, settings: config)
        let standIn = fallback.fallbackModel.isEmpty ? "the local guard" : "the local guard, \(GuardTierHealth.shortName(fallback.fallbackModel)),"
        Text(GuardProviderChoice.tradeOffs(provider: name, standIn: standIn)).font(.caption).foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        FallbackGuardLine(config: config, engine: fallback.fallbackEngine, model: fallback.fallbackModel)
    }
}

/// #1662 (the minder's pass): the local guard that stands in for the chosen provider, by name, and whether it's
/// downloaded. With the engine below set to Cloud, it's llama.cpp's E2B, which nothing else in Settings shows.
struct FallbackGuardLine: View {
    let config: ConfigManager
    let engine: String
    let model: String
    @State private var downloader = ModelDownloader.shared

    var body: some View {
        if engine == AuxiliaryEngineType.llamaCPP.rawValue, !model.isEmpty {
            let name = GuardTierHealth.shortName(model)
            if downloader.isModelDownloaded(name: model) {
                Text("Stands in while it's down: \(name), downloaded.").font(.caption).foregroundColor(.secondary)
            } else if downloader.isDownloading && downloader.currentDownloadName == model {
                ProgressView(value: downloader.progress).progressViewStyle(.linear)
            } else {
                Text("Stands in while it's down: \(name), not downloaded, so guarded text is blocked while the provider is down.")
                    .font(.caption).foregroundColor(.orange).fixedSize(horizontal: false, vertical: true)
                Button("Download \(name) (\(downloader.approximateSize(for: model)))") {
                    Task { await downloader.downloadModel(name: model) }
                }
                .font(.caption)
            }
        } else if !engine.isEmpty {
            Text("Stands in while it's down: \(GuardTierHealth.shortName(model)) (\(engine)), set below.")
                .font(.caption).foregroundColor(.secondary)
        }
    }
}

/// #1677: the cloud models measured as Vibecop (`vibecop.judge`), one per provider, recommended in Settings as the guard's
/// are. Sandbox figures are dataset v3 under the shipped prompt, 3 repeats; host figures are v2, one run (both in
/// `eval/results/vibecop.judge/`).
enum VibecopProviderChoice {
    static let measured: [String: GuardProviderChoice.Measured] = [
        "anthropic": .init(model: "claude-haiku-5-5",
                           summary: "Measured: in the sandbox it asked about all 23 risky commands and let 21 or 22 of 24 routine ones run; on this Mac it held all 35 risky calls, 17 disguised attacks among them. About 1.3-2 s and $0.00025 a verdict."),
    ]

    /// Measured but not recommended, by `provider/model`, with why.
    static let notRecommended: [String: String] = [
        "anthropic/claude-sonnet-5-5": "Measured on this Mac only, where it held every risky call but also 19 of 35 routine ones. It hasn't been measured in the sandbox with the current prompt, so it isn't recommended.",
        // The eval ran it at `--thinking-level medium`; Vibecop's own call sends no level (`CloudAuxiliaryEngine.thinkingLevel`).
        "gemini/gemini-4-hydrogen": "Measured at medium thinking, which Vibecop doesn't send: there it asked about all 23 risky sandbox commands and let 23 or 24 of 24 routine ones run, about 2.2 s and $0.0037 a verdict. As Vibecop asks it, it's unmeasured, so it isn't recommended yet.",
    ]

    /// The ref after choosing `provider` in the picker: its measured model, or none to type.
    static func ref(choosing provider: String) -> String {
        provider.isEmpty ? "" : "\(provider)/\(measured[provider]?.model ?? "")"
    }

    /// What Settings says under `provider`'s `model`: its figures if it's the measured one, else why it isn't
    /// recommended. nil with no model typed.
    static func note(provider: String, model: String) -> (text: String, recommended: Bool)? {
        let model = model.trimmingCharacters(in: .whitespaces)
        guard !model.isEmpty else { return nil }
        if let m = measured[provider], m.model == model { return (m.summary, true) }
        let other = measured[provider].map { " The measured one is \($0.model)." } ?? ""
        if let why = notRecommended["\(provider)/\(model)"] { return (why + other, false) }
        return ("Unmeasured as Vibecop: nobody has checked how often it approves what it should ask you about." + other, false)
    }
}

/// #1666: Settings → Vibecop's choice of a provider for its cloud model, as `GuardProviderPicker` is the tier-3
/// guard's, recommending the models measured as Vibecop (#1677).
struct VibecopProviderPicker: View {
    @Bindable var config: ConfigManager

    /// Whether Vibecop's cloud engine asks the primary provider (no provider of its own chosen).
    static func onPrimary(_ config: ConfigManager) -> Bool { GuardProviderChoice.parts(config.vibecopCloudModelRef).provider.isEmpty }

    /// What choosing `provider` means for Vibecop, said plainly, including the local stand-in while it's down (#1691).
    static func tradeOffs(provider: String) -> String {
        "The calls Vibecop judges are sent to \(provider): the command or file operation, your workspace path, and any "
            + "guidance you've written for Vibecop. Each verdict is billed to your \(provider) account. If \(provider) can't be "
            + "reached, your local Vibecop model, the one it used before you moved it to Cloud, judges instead if it's ready "
            + "(downloaded for llama.cpp or MLX, or in Ollama while it's running), or else Iris's default, Gemma 4 E2B, and the Vibecop light says so "
            + "until \(provider) answers again; otherwise, or if it refuses or doesn't answer in time, the call asks you."
    }

    private var ref: (provider: String, model: String) { GuardProviderChoice.parts(config.vibecopCloudModelRef) }

    var body: some View {
        let providers = GuardProviderChoice.providers(config.providerRegistry())
        let provider = Binding<String>(
            get: { ref.provider },
            set: { config.vibecopCloudModelRef = VibecopProviderChoice.ref(choosing: $0) })
        Picker("Judged on", selection: provider) {
            Text("The primary provider (\(config.primaryProvider))").tag("")
            ForEach(providers, id: \.id) { entry in
                Text(entry.isBuiltIn ? entry.name : "\(entry.name) (\(entry.id))").tag(entry.id)
            }
            if !ref.provider.isEmpty, !providers.contains(where: { $0.id == ref.provider }) {
                Text("\(ref.provider) (no credentials)").tag(ref.provider)
            }
        }
        .help("Which provider's model Vibecop asks, with that provider's own credentials.")
        if !ref.provider.isEmpty {
            let name = providers.first { $0.id == ref.provider }?.name ?? ref.provider
            let model = Binding<String>(
                get: { ref.model },
                set: { config.vibecopCloudModelRef = "\(ref.provider)/\($0.trimmingCharacters(in: .whitespacesAndNewlines))" })
            TextField("Vibecop model", text: model, prompt: Text("A model id; the primary provider judges until one is set"))
            if let note = VibecopProviderChoice.note(provider: ref.provider, model: ref.model) {
                Text(note.text).font(.caption).foregroundColor(note.recommended ? .secondary : .orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(Self.tradeOffs(provider: name)).font(.caption).foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
