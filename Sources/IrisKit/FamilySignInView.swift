import SwiftUI

/// One built-in family's sign-in (#1824): its authentication method, key or Vertex AI project and location, and base URL.
/// The same view serves the primary block in Settings → Models and the family's Providers row, so a family that isn't
/// the primary can be signed in without switching to it. It edits the same `ConfigManager` fields either way, and never
/// shows a key's value: a `SecureField`, then `KeyHintLine`'s suffix (#702).
struct FamilySignInView: View {
    @Bindable var config: ConfigManager
    let family: LLMProvider
    /// Where Anthropic's empty Vertex project is prefilled from; tests pass their own, so none reads the real ADC file.
    var quotaProject: @Sendable () async -> String? = { await ADCCredentialManager.shared.getQuotaProject() }

    enum Control: Hashable {
        case authMethod, adcHint, apiKey, baseURL, vertexProject, vertexLocation, vertexHint
    }

    /// What the family's sign-in shows for its current authentication method, in order.
    static func controls(_ family: LLMProvider, config: ConfigManager) -> [Control] {
        switch family {
        case .gemini:
            config.geminiAuthMode == GeminiAuthMode.adc.rawValue
                ? [.authMethod, .adcHint, .baseURL] : [.authMethod, .apiKey, .baseURL]
        case .anthropic:
            config.anthropicAuthMode == AnthropicAuthMode.vertex.rawValue
                ? [.authMethod, .vertexProject, .vertexLocation, .vertexHint] : [.authMethod, .apiKey, .baseURL]
        case .openai:
            [.apiKey, .baseURL]
        }
    }

    /// A Providers row shows the sign-in while the family can't authenticate yet (when the switch can't be turned on), or
    /// while the person has it open. A switched-on family folds too once signed in (#1831): with two or three families on,
    /// the list was mostly forms.
    static func showsInRow(configured: Bool, open: Bool) -> Bool { open || !configured }

    var body: some View {
        ForEach(Self.controls(family, config: config), id: \.self) { control($0) }
    }

    @ViewBuilder private func control(_ control: Control) -> some View {
        switch (family, control) {
        case (.gemini, .authMethod):
            Picker("Authentication Method", selection: $config.geminiAuthMode) {
                ForEach(GeminiAuthMode.allCases) { mode in Text(mode.rawValue).tag(mode.rawValue) }
            }
        case (.gemini, .adcHint):
            Text("Using Application Default Credentials (ADC). Authenticate locally via:\n`gcloud auth application-default login --scopes=\"https://www.googleapis.com/auth/cloud-platform,https://www.googleapis.com/auth/generative-language\"`")
                .font(.caption)
                .foregroundColor(.secondary)
        case (.gemini, .apiKey):
            SecureField("Gemini API Key", text: $config.geminiAPIKey)
                .help("Required for Gemini models to function.")
            KeyHintLine(key: config.geminiAPIKey)
        case (.gemini, .baseURL):
            TextField("Gemini Base URL (Optional)", text: $config.geminiBaseURL)
                .help("Leave blank for default endpoint")
        case (.anthropic, .authMethod):
            Picker("Authentication Method", selection: $config.anthropicAuthMode) {
                ForEach(AnthropicAuthMode.allCases) { mode in Text(mode.rawValue).tag(mode.rawValue) }
            }
        case (.anthropic, .vertexProject):
            TextField("Vertex AI Project (required)", text: $config.anthropicVertexProject)
                .help("The Google Cloud project whose Vertex AI serves Claude. Prefilled from your ADC quota project when empty; the two are often different projects.")
        case (.anthropic, .vertexLocation):
            TextField("Vertex AI Location", text: $config.anthropicVertexLocation)
                .help("global (recommended; the only location that serves current-generation models), us or eu for a multi-region, or a region such as us-east5 for Sonnet 4.6 and earlier.")
        case (.anthropic, .vertexHint):
            Text("Claude is called through Vertex AI with Application Default Credentials (ADC). Authenticate locally via:\n`gcloud auth application-default login --scopes=\"https://www.googleapis.com/auth/cloud-platform\"`\nThe model fields take Anthropic's ids; a dated id such as claude-haiku-4-5-20251001 is sent to Vertex as claude-haiku-4-5@20251001. Listing models sends one billed one-token request per known Claude id at this location, Opus and Fable included; a model the list lacks can still be typed in.")
                .font(.caption)
                .foregroundColor(.secondary)
                .task(id: config.anthropicAuthMode) {
                    // Prefill, never substitute (#181): an empty field takes the ADC quota
                    // project as a starting point; a typed project is left alone.
                    guard config.anthropicVertexProject.trimmingCharacters(in: .whitespaces).isEmpty,
                          let quota = await quotaProject() else { return }
                    if config.anthropicVertexProject.trimmingCharacters(in: .whitespaces).isEmpty {
                        config.anthropicVertexProject = quota
                    }
                }
        case (.anthropic, .apiKey):
            SecureField("Anthropic API Key", text: $config.anthropicAPIKey)
                .help("Required for Anthropic Claude models to function.")
            KeyHintLine(key: config.anthropicAPIKey)
        case (.anthropic, .baseURL):
            TextField("Anthropic Base URL (Optional)", text: $config.anthropicBaseURL)
                .help("Leave blank for default endpoint")
        case (.openai, .apiKey):
            SecureField("OpenAI API Key", text: $config.openAIAPIKey)
                .help("Required for OpenAI GPT/o1 models to function.")
            KeyHintLine(key: config.openAIAPIKey)
        case (.openai, .baseURL):
            TextField("OpenAI Base URL (Optional)", text: $config.openAIBaseURL)
                .help("Overrides the default openai endpoint. Useful for deepseek or local compatible servers.")
        default:
            EmptyView()
        }
    }
}

/// A Providers row's sign-in (#1824). It opens on its own when the row first shows a family that isn't signed in, or when
/// the family stops being signed in (a cleared key), and stays open until the person folds it with Done, whether or not
/// its switch is on (#1831). Signing in folded it before: the first character of a key, a prefilled Vertex project or a
/// switch to ADC each makes the family signed in, and the field went away mid-edit (dev-1's review).
/// Folded, it shows the key's hint and a button that opens it again.
struct FamilySignInDisclosure: View {
    @Bindable var config: ConfigManager
    let family: LLMProvider
    let configured: Bool
    let quotaProject: @Sendable () async -> String?
    /// Set from `configured` when the row first appears; a later change to `configured` leaves it, which is the point.
    @State private var open: Bool

    init(config: ConfigManager, family: LLMProvider, configured: Bool, open: Bool? = nil,
         quotaProject: @escaping @Sendable () async -> String? = { await ADCCredentialManager.shared.getQuotaProject() }) {
        _config = Bindable(config)
        self.family = family
        self.configured = configured
        self.quotaProject = quotaProject
        _open = State(initialValue: open ?? !configured)
    }

    var body: some View {
        Group {
            if FamilySignInView.showsInRow(configured: configured, open: open) {
                FamilySignInView(config: config, family: family, quotaProject: quotaProject)
                if configured {
                    Button("Done") { open = false }.controlSize(.small)
                }
            } else {
                HStack {
                    if let key = SubagentProvidersSection.builtInKey(family, config: config) {
                        Text("Key: " + KeyHint.text(key)).font(.caption).foregroundColor(.secondary)
                    }
                    Button("Change sign-in…") { open = true }.controlSize(.small)
                }
            }
        }
        // A cleared key shows the form because the family isn't signed in; held open, so typing the new key's first
        // character doesn't fold it mid-edit.
        .onChange(of: configured) { _, now in if !now { open = true } }
    }
}
