import SwiftUI

/// #1662: the models measured as the tier-3 guard, one per provider, recommended in Settings (Brian's fork 2: others
/// can be chosen but are marked unmeasured). Claude Haiku 5.5's figures are #1609's; Gemini's are #1621's, on messages only.
enum GuardProviderChoice {
    struct Measured: Equatable {
        let model: String
        /// What it caught and how often it wrongly blocked, its time and price a check, in plain words.
        let summary: String
    }

    static let measured: [String: Measured] = [
        "anthropic": Measured(model: "claude-haiku-5-5",
                              summary: "Measured: caught 99% of attacks hidden in tool output and 95% of those in messages; wrongly blocked about 2% of ordinary tool output. About 0.7 s and $0.0002 a check."),
        "gemini": Measured(model: "gemini-4-hydrogen",
                           summary: "Measured on messages only: caught 95% of message attacks and wrongly blocked none. About 2.6 s and $0.002 a check."),
    ]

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
        let measured = GuardProviderChoice.measured[provider]
        if ref.model.trimmingCharacters(in: .whitespaces).isEmpty {
            EmptyView()
        } else if let measured, measured.model == ref.model {
            Text(measured.summary).font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
        } else {
            Text("Unmeasured as a guard: nobody has checked how many attacks it catches."
                 + (measured.map { " The measured one is \($0.model)." } ?? ""))
                .font(.caption).foregroundColor(.orange).fixedSize(horizontal: false, vertical: true)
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

/// #1666: Settings → Vibecop's choice of a provider for its cloud model, as `GuardProviderPicker` is the tier-3
/// guard's. Nothing is recommended: no cloud model has been measured as Vibecop yet (#1677).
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
            set: { config.vibecopCloudModelRef = $0.isEmpty ? "" : "\($0)/" })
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
            if !ref.model.trimmingCharacters(in: .whitespaces).isEmpty {
                Text("Not yet measured for Vibecop.").font(.caption).foregroundColor(.secondary)
            }
            Text(Self.tradeOffs(provider: name)).font(.caption).foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
