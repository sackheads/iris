import SwiftUI

/// The typed text of a family's extra-models field and the list it saves (#990). The text is the
/// field's own state and is never rebuilt from the saved list: normalising on each keystroke
/// erased the comma the moment it was typed, so a second id could not be started.
struct ExtraModelsEditor: Equatable {
    private(set) var text: String

    init(stored: [String]) { text = stored.joined(separator: ", ") }

    /// Takes what the person typed as it is and returns the list to save.
    mutating func edit(_ typed: String) -> [String] {
        text = typed
        return EndpointDraft.split(typed)
    }
}

/// The extra-models field of one built-in family. Its text is seeded from the saved list when the
/// row appears (the family's switch turning on, or the pane opening) and is not re-read while the
/// person types.
private struct ExtraModelsField: View {
    @State private var editor: ExtraModelsEditor
    let save: ([String]) -> Void

    init(stored: [String], save: @escaping ([String]) -> Void) {
        _editor = State(initialValue: ExtraModelsEditor(stored: stored))
        self.save = save
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            TextField("Extra subagent models (comma-separated, exact ids)", text: Binding(
                get: { editor.text },
                set: { save(editor.edit($0)) }))
            Text("Model ids a subagent may use on this family besides its tier models. Saved as you type.")
                .font(.caption).foregroundColor(.secondary)
        }
    }
}

/// Settings → Models → Providers (#239; renamed for #1429, as profiles use them too): the built-in families' switches and the
/// custom OpenAI-compatible endpoints. Never shows a key's value, only `KeyHint`'s suffix (#702).
struct SubagentProvidersSection: View {
    @Bindable var config: ConfigManager
    var keychain: KeychainManager = .shared

    /// Bumped after each edit, so rows re-read the defaults-backed lists.
    @State private var revision = 0
    @State private var editing: EndpointDraft?
    @State private var checks: [String: CheckState] = [:]

    enum CheckState: Equatable {
        case running
        case done([(id: String, found: Bool)])
        case failed(String)

        static func == (a: CheckState, b: CheckState) -> Bool {
            switch (a, b) {
            case (.running, .running): true
            case (.failed(let x), .failed(let y)): x == y
            case (.done(let x), .done(let y)): x.map(\.id) == y.map(\.id) && x.map(\.found) == y.map(\.found)
            default: false
            }
        }
    }

    var body: some View {
        let _ = revision
        let registry = config.providerRegistry(keychain: keychain)
        Section(header: Text("Providers").font(.headline)) {
            Text("A subagent, or an agent profile's conversations, can run on one of these instead of the primary provider, for example a security review on another model family. Other conversations use the primary.")
                .font(.caption).foregroundColor(.secondary)

            ForEach(LLMProvider.allCases.filter { $0.rawValue != config.primaryProvider }, id: \.self) { family in
                builtInRow(family, registry.first { $0.id == ProviderSlug.id(of: family) })
            }

            ForEach(config.subagentEndpoints) { endpoint in
                endpointRow(endpoint, registry.first { $0.id == endpoint.id })
            }
            if config.undecodableSubagentEndpoints > 0 {
                Text("\(config.undecodableSubagentEndpoints) saved endpoint(s) couldn't be read and are ignored.")
                    .font(.caption).foregroundColor(.orange)
            }

            Menu("Add endpoint…") {
                ForEach(EndpointDraft.Preset.allCases, id: \.self) { preset in
                    Button(preset.title) { editing = EndpointDraft(preset: preset) }
                }
            }
        }
        ModelRatesSection(config: config, registry: registry)
        .sheet(item: $editing) { draft in
            EndpointEditor(draft: draft, taken: Set(config.subagentEndpoints.map(\.id))) { saved, key in
                try config.saveSubagentEndpoint(saved, key: key, replacing: draft.originalId, keychain: keychain)
                revision += 1
            }
        }
    }

    // MARK: Built-in families

    private func builtInRow(_ family: LLMProvider, _ entry: RegisteredProvider?) -> some View {
        let use = config.subagentBuiltIns[family.rawValue] ?? BuiltInSubagentUse()
        return VStack(alignment: .leading, spacing: 4) {
            Toggle(isOn: Binding(get: { use.enabled }, set: { on in
                config.setSubagentUse(BuiltInSubagentUse(enabled: on, extraModels: use.extraModels), for: family)
                revision += 1
            })) {
                Text("\(family.rawValue): usable by subagents and profiles")
            }
            .disabled(entry?.hasKey != true)
            // Its sign-in, editable here whether or not it's the primary (#1824).
            FamilySignInDisclosure(config: config, family: family, configured: entry?.hasKey == true)
            Text(entry?.hasKey == true
                 ? Self.tierCaption(family, config: config)
                 : "\(family.rawValue) isn't signed in yet. Sign it in above to use it for subagents and profiles.")
                .font(.caption).foregroundColor(.secondary)
            if use.enabled {
                ExtraModelsField(stored: use.extraModels) { models in
                    config.setSubagentUse(BuiltInSubagentUse(enabled: true, extraModels: models), for: family)
                    revision += 1
                }
                ForEach(use.extraModels, id: \.self) { model in
                    ModelGradeLine(family: PriceFamily.of(family), model: model, named: true)
                }
            }
        }
    }

    /// A signed-in row's caption: the family's tier models, read-only (#1831). They're edited in the primary block while
    /// the family is the primary, so the row shows them without fields of its own.
    static func tierCaption(_ family: LLMProvider, config: ConfigManager) -> String {
        let tiers = zip(["easy", "medium", "hard"], config.tierModels(of: family)).map { name, model in
            let id = model.trimmingCharacters(in: .whitespacesAndNewlines)
            return "\(name) \(id.isEmpty ? "not set" : id)"
        }
        return "Tier models: \(tiers.joined(separator: " · ")) (set in the primary block while it's the primary), "
            + "plus any extra models below. Subagents sent here send their whole context to \(family.rawValue)."
    }

    // MARK: Custom endpoints

    private func endpointRow(_ endpoint: ProviderEndpoint, _ entry: RegisteredProvider?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(endpoint.name).font(.body.bold())
                Text(endpoint.id).font(.caption.monospaced()).foregroundColor(.secondary)
                Spacer()
                Button("Check") { check(endpoint) }
                    .disabled(checks[endpoint.id] == .running)
                Button("Edit") { editing = EndpointDraft(endpoint) }
                Button("Remove", role: .destructive) {
                    config.removeSubagentEndpoint(id: endpoint.id, keychain: keychain)
                    checks[endpoint.id] = nil
                    revision += 1
                }
            }
            Text(endpoint.baseURL).font(.caption.monospaced()).foregroundColor(.secondary)
            Text(keyLine(endpoint, entry)).font(.caption)
                .foregroundColor(entry?.usable == true ? .secondary : .orange)
            Text("Models: \(endpoint.models.isEmpty ? "none yet" : endpoint.models.joined(separator: ", "))")
                .font(.caption)
            Text("A subagent sent here sends its whole context, workspace content included, to this endpoint.")
                .font(.caption).foregroundColor(.secondary)
            checkLine(endpoint.id)
        }
    }

    private func keyLine(_ endpoint: ProviderEndpoint, _ entry: RegisteredProvider?) -> String {
        if !endpoint.needsKey { return "No key (a server on this Mac)." }
        if entry?.originChanged == true { return "Key set for a different address: re-enter it with Edit." }
        return "Key: " + KeyHint.text(config.subagentEndpointKey(endpoint.id, keychain: keychain))
    }

    /// A built-in family's key as this launch loaded it; nil when it signs in with no key (ADC, Vertex).
    static func builtInKey(_ family: LLMProvider, config: ConfigManager) -> String? {
        switch family {
        case .gemini: config.geminiAuthMode == GeminiAuthMode.adc.rawValue ? nil : config.geminiAPIKey
        case .anthropic: config.anthropicAuthMode == AnthropicAuthMode.vertex.rawValue ? nil : config.anthropicAPIKey
        case .openai: config.openAIAPIKey
        }
    }

    @ViewBuilder private func checkLine(_ id: String) -> some View {
        switch checks[id] {
        case .running?:
            Text("Checking…").font(.caption)
        case .failed(let why)?:
            Text(why).font(.caption).foregroundColor(.orange)
        case .done(let rows)?:
            Text(rows.isEmpty ? "Listed no models." : rows.map { "\($0.id): \($0.found ? "found" : "not found")" }.joined(separator: " · "))
                .font(.caption).foregroundColor(rows.allSatisfy(\.found) ? .green : .orange)
        case nil:
            EmptyView()
        }
    }

    /// Lists the clicked endpoint's models, on demand only, and marks each configured id.
    private func check(_ endpoint: ProviderEndpoint) {
        switch config.checkTarget(for: endpoint.id, keychain: keychain) {
        case .failure(let refusal):
            checks[endpoint.id] = .failed(refusal.message)
        case .success(let target):
            checks[endpoint.id] = .running
            Task {
                let catalog = ModelCatalog(provider: .openai, apiKey: target.apiKey, baseURL: target.baseURL,
                                           session: NoRedirectSessionDelegate.session)
                do {
                    let listed = try await catalog.listModels().map(\.id)
                    checks[endpoint.id] = .done(SubagentModelCheck.compare(configured: endpoint.models, listed: listed))
                } catch {
                    checks[endpoint.id] = .failed(SecretScrub.scrub(error.localizedDescription, [target.apiKey]))
                }
            }
        }
    }
}

/// Which configured ids a provider's model list contains.
enum SubagentModelCheck {
    static func compare(configured: [String], listed: [String]) -> [(id: String, found: Bool)] {
        let set = Set(listed)
        return configured.map { ($0, set.contains($0)) }
    }
}

/// An endpoint being added or edited. The key field starts empty: an edit that leaves it empty
/// keeps the stored key (unless the address changed, which needs it re-entered).
struct EndpointDraft: Identifiable {
    enum Preset: CaseIterable {
        case deepseek, openRouter, ollama, custom
        var title: String {
            switch self {
            case .deepseek: "DeepSeek"
            case .openRouter: "OpenRouter"
            case .ollama: "Ollama on this Mac"
            case .custom: "Custom OpenAI-compatible"
            }
        }
    }

    let id = UUID()
    var originalId: String?
    var slug = ""
    var name = ""
    var baseURL = ""
    var models = ""
    var needsKey = true
    var key = ""
    /// Where its prices come from (#239 3c), set by the preset and kept on an edit.
    var priceFamily: String?

    init(preset: Preset) {
        switch preset {
        case .deepseek: (slug, name, baseURL, priceFamily) = ("deepseek", "DeepSeek", "https://api.deepseek.com/v1", "deepseek")
        case .openRouter: (slug, name, baseURL, priceFamily) = ("openrouter", "OpenRouter", "https://openrouter.ai/api/v1", "openrouter")
        case .ollama: (slug, name, baseURL, needsKey) = ("local-ollama", "Ollama", "http://localhost:11434/v1", false)
        case .custom: break
        }
    }

    init(_ endpoint: ProviderEndpoint) {
        originalId = endpoint.id
        slug = endpoint.id
        name = endpoint.name
        baseURL = endpoint.baseURL
        models = endpoint.models.joined(separator: ", ")
        needsKey = endpoint.needsKey
        priceFamily = endpoint.priceFamily
    }

    static func split(_ text: String) -> [String] {
        text.split(whereSeparator: { $0 == "," || $0.isNewline }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    var endpoint: ProviderEndpoint {
        ProviderEndpoint(id: slug.trimmingCharacters(in: .whitespaces), name: name, baseURL: baseURL,
                         models: Self.split(models), needsKey: needsKey, priceFamily: priceFamily)
    }
}

private struct EndpointEditor: View {
    @State var draft: EndpointDraft
    let taken: Set<String>
    let save: (ProviderEndpoint, String?) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?

    var body: some View {
        Form {
            TextField("Name", text: $draft.name)
            TextField("Id (lowercase, for example deepseek)", text: $draft.slug)
            TextField("Base URL", text: $draft.baseURL)
            Toggle("Needs a key", isOn: $draft.needsKey)
            if draft.needsKey {
                SecureField(draft.originalId == nil ? "API key" : "API key (leave empty to keep the stored one)", text: $draft.key)
            }
            TextField("Model ids (comma-separated, exact)", text: $draft.models)
            Text("A subagent sent here sends its whole context, workspace content included, to this endpoint.")
                .font(.caption).foregroundColor(.secondary)
            if let error { Text(error).font(.caption).foregroundColor(.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") {
                    do {
                        let key: String? = draft.needsKey ? (draft.key.isEmpty ? nil : draft.key) : ""
                        try save(draft.endpoint, key)
                        dismiss()
                    } catch {
                        self.error = error.localizedDescription
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 480)
    }
}

/// The line under a key field (#702): which key is in use, by `KeyHint` only.
struct KeyHintLine: View {
    let key: String
    var body: some View {
        Text("Key: " + KeyHint.text(key)).font(.caption).foregroundColor(.secondary)
    }
}

/// How Settings shows a saved key (#702): never the key, only its last four characters, and not
/// even those for a key too short to spare them. Read from what this launch already loaded.
enum KeyHint {
    static func text(_ key: String?) -> String {
        guard let key, !key.isEmpty else { return "not set" }
        return key.count < 8 ? "set" : "\u{2022}\u{2022}\u{2022}\u{2022}" + String(key.suffix(4))
    }
}
