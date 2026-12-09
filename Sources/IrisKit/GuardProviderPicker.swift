import SwiftUI

/// #1662: the models measured as the tier-3 guard, one per provider, recommended in Settings (Brian's fork 2: others
/// can be chosen but are marked unmeasured). Each figure is from a measurement on this repo's fixtures.
enum GuardProviderChoice {
    struct Measured: Equatable {
        let model: String
        /// Attacks caught and ordinary texts kept from the model, and its median time a check.
        let summary: String
    }

    static let measured: [String: Measured] = [
        "anthropic": Measured(model: "claude-haiku-5-5",
                              summary: "caught 223-224 of 225 tool-output attacks and 60 of 63 message attacks, and kept 6-7 of 301 ordinary tool outputs and none of 21 ordinary messages from the model; 0.67 s a check, about $0.0002 each (#1609)"),
        "gemini": Measured(model: "gemini-4-hydrogen",
                           summary: "at thinking level low, caught 60 of 63 message attacks and kept none of 21 ordinary messages from the model; not measured on tool output; 2.6 s a check, about $0.002 each (#1621)"),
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

    /// What choosing `provider` means, said plainly: where the text goes, what it costs, and what happens when it's down.
    static func tradeOffs(provider: String) -> String {
        "Guarded text (tool output, web pages, messages from others) is sent to \(provider) to be checked, and each check "
            + "is billed to your \(provider) account. If \(provider) can't be reached, the local guard below checks it "
            + "until it's back and Iris says so; a rate limit or a request \(provider) refuses blocks the text instead."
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
            Text("The local guard (below)").tag("")
            ForEach(providers, id: \.id) { entry in
                Text(entry.isBuiltIn ? entry.name : "\(entry.name) (\(entry.id))").tag(entry.id)
            }
            if !ref.provider.isEmpty, !providers.contains(where: { $0.id == ref.provider }) {
                Text("\(ref.provider) (no credentials)").tag(ref.provider)
            }
        }
        .help("Which provider's model checks guarded text first. The local guard stays the default, and stands in while the chosen provider is down.")
        if !ref.provider.isEmpty {
            chosen(provider: ref.provider)
        }
    }

    @ViewBuilder
    private func chosen(provider: String) -> some View {
        let model = Binding<String>(
            get: { ref.model },
            set: { config.tier3CloudModelRef = "\(provider)/\($0.trimmingCharacters(in: .whitespacesAndNewlines))" })
        TextField("Guard model", text: model)
        let measured = GuardProviderChoice.measured[provider]
        if let measured, measured.model == ref.model {
            Text("Measured as a guard: \(measured.summary).").font(.caption).foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            Text("Unmeasured as a guard: nobody has checked how many attacks it catches."
                 + (measured.map { " The measured one is \($0.model)." } ?? ""))
                .font(.caption).foregroundColor(.orange).fixedSize(horizontal: false, vertical: true)
        }
        Text(GuardProviderChoice.tradeOffs(provider: provider)).font(.caption).foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
