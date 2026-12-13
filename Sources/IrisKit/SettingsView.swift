import SwiftUI
import KeyboardShortcuts

/// The five global numbers an unattended job is bounded by (#187 §0.1, §9), as one value type so
/// Settings renders five identical steppers from a list and a test can drive the clamp, the label
/// and the round trip through `ConfigManager` without SwiftUI.
///
/// Zero is the resting state, not a hole: `JobLimits.resolve` reads a non-positive global back as
/// the built-in default, so a stepper wound down to zero means "use the figure Iris ships with"
/// rather than "no budget". A job's own `JobPolicy` is where zero means unlimited, and that is not
/// settable from here — the one ceiling that matters most is the one nobody edits by accident.
enum JobLimitSetting: String, CaseIterable, Sendable {
    case perRunTokens, dailyTokens, globalDailyTokens, maxRunsPerHour, maxRunsPerHourForWatch, runTimeoutSeconds

    var configKey: String {
        switch self {
        case .perRunTokens: return "JOB_PER_RUN_TOKEN_BUDGET"
        case .dailyTokens: return "JOB_DAILY_TOKEN_BUDGET"
        case .globalDailyTokens: return "JOB_GLOBAL_DAILY_TOKEN_BUDGET"
        case .maxRunsPerHour: return "JOB_MAX_RUNS_PER_HOUR"
        case .maxRunsPerHourForWatch: return "JOB_MAX_RUNS_PER_HOUR_WATCH"
        case .runTimeoutSeconds: return "JOB_RUN_TIMEOUT_SECONDS"
        }
    }

    var title: String {
        switch self {
        case .perRunTokens: return "Weighted tokens one run may spend"
        case .dailyTokens: return "Weighted tokens one job may spend a day"
        case .globalDailyTokens: return "Weighted tokens all jobs may spend a day"
        case .maxRunsPerHour: return "Runs per scheduled job per hour"
        case .maxRunsPerHourForWatch: return "Runs per watch per hour"
        case .runTimeoutSeconds: return "Wall clock one run may take"
        }
    }

    var help: String {
        switch self {
        case .perRunTokens:
            return "A run that reaches this is stopped between model rounds and its card says so. Weighted tokens count an uncached input token as 1 (1.25 on a Gemini 4 model from 2027-01-12), an output token as 5, and cache reads and writes at the provider's own ratio, so a run that mostly reads its cache spends far less than its raw token count."
        case .dailyTokens:
            return "A job whose spend for the local day has reached this pauses instead of firing."
        case .globalDailyTokens:
            return "The ceiling on every background run together. A job cannot raise it for itself."
        case .maxRunsPerHour:
            return "The breaker for a scheduled job: one that has already run this many times in the last hour pauses instead of firing again."
        case .maxRunsPerHourForWatch:
            return "The same breaker for a directory watch, which fires once per save-burst and so runs far more often than a schedule (#283). A watch that names its own figure keeps it."
        case .runTimeoutSeconds:
            return "A run still going at this deadline is closed as failed and the Mac is let go back to sleep."
        }
    }

    var defaultValue: Int {
        switch self {
        case .perRunTokens: return ConfigManager.JobDefaults.perRunTokenBudget
        case .dailyTokens: return ConfigManager.JobDefaults.dailyTokenBudget
        case .globalDailyTokens: return ConfigManager.JobDefaults.globalDailyTokenBudget
        case .maxRunsPerHour: return ConfigManager.JobDefaults.maxRunsPerHour
        case .maxRunsPerHourForWatch: return ConfigManager.JobDefaults.maxRunsPerHourForWatch
        case .runTimeoutSeconds: return ConfigManager.JobDefaults.runTimeoutSeconds
        }
    }

    /// How far one click moves the number — a click has to be worth making on figures this large,
    /// and worth trusting on figures this small.
    var step: Int {
        switch self {
        case .perRunTokens: return 50_000
        case .dailyTokens, .globalDailyTokens: return 100_000
        case .maxRunsPerHour, .maxRunsPerHourForWatch: return 1
        case .runTimeoutSeconds: return 60
        }
    }

    var range: ClosedRange<Int> {
        switch self {
        case .perRunTokens: return 0...10_000_000
        case .dailyTokens: return 0...50_000_000
        case .globalDailyTokens: return 0...100_000_000
        case .maxRunsPerHour, .maxRunsPerHourForWatch: return 0...1_000
        case .runTimeoutSeconds: return 0...86_400
        }
    }

    func value(in config: ConfigManager) -> Int {
        switch self {
        case .perRunTokens: return config.jobPerRunTokenBudget
        case .dailyTokens: return config.jobDailyTokenBudget
        case .globalDailyTokens: return config.jobGlobalDailyTokenBudget
        case .maxRunsPerHour: return config.jobMaxRunsPerHour
        case .maxRunsPerHourForWatch: return config.jobMaxRunsPerHourForWatch
        case .runTimeoutSeconds: return config.jobRunTimeoutSeconds
        }
    }

    /// What the stepper *steps from*, which is not always what is held. A 0 means "use the figure
    /// Iris ships with", and the row says so — so one click on "+" beside
    /// "Runs per job per hour: default (6)" has to produce 7, not 1. Stepping from the 0 instead
    /// tightened every limit by an order of magnitude with a gesture that reads as loosening it:
    /// 6 → 1, 200,000 tokens → 50,000, a ten-minute run → sixty seconds. (`ConfigManager.init`
    /// substitutes the default for a stored 0 at launch, so the row a session *starts* on shows
    /// a real figure; the 0 is what winding one all the way down leaves behind.)
    ///
    /// Downwards it reaches `default - step`, and the range's own floor of 0 is the way back:
    /// stepping down past the smallest real setting lands on 0, which reads as "default" again
    /// and is exactly what `JobLimits.resolve` treats as unset. That is the reset affordance, and
    /// it costs no extra control.
    func effectiveValue(in config: ConfigManager) -> Int {
        let stored = value(in: config)
        return stored > 0 ? stored : defaultValue
    }

    /// Clamped at zero on the way in. A negative figure is never a third answer — nobody writes -1
    /// to mean unlimited — and storing one would only have `JobLimits.resolve` read it back as the
    /// default anyway, from a stepper that claimed otherwise.
    func set(_ newValue: Int, in config: ConfigManager) {
        let clamped = max(0, newValue)
        switch self {
        case .perRunTokens: config.jobPerRunTokenBudget = clamped
        case .dailyTokens: config.jobDailyTokenBudget = clamped
        case .globalDailyTokens: config.jobGlobalDailyTokenBudget = clamped
        case .maxRunsPerHour: config.jobMaxRunsPerHour = clamped
        case .maxRunsPerHourForWatch: config.jobMaxRunsPerHourForWatch = clamped
        case .runTimeoutSeconds: config.jobRunTimeoutSeconds = clamped
        }
    }

    /// What the stepper reads. Zero says which figure it will actually use, because a row saying
    /// "Runs per job per hour: 0" otherwise reads as a job that can never run.
    func label(_ value: Int) -> String {
        guard value > 0 else { return "\(title): default (\(grouped(defaultValue))\(unit))" }
        return "\(title): \(grouped(value))\(unit)"
    }

    private var unit: String { self == .runTimeoutSeconds ? " s" : "" }

    /// Grouped in the user's own locale, like every other figure in Settings.
    private func grouped(_ value: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        return formatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }
}

struct SettingsView: View {
    @Bindable private var config = ConfigManager.shared
    @State private var state = AppState.shared
    @State private var isInstallingContainer = false
    @State private var installError: String?
    @State private var downloader = ModelDownloader.shared
    @State private var showingDownloadError = false
    
    @State private var vibecopTestStatus: String?
    @State private var isTestingVibecopModel = false
    @State private var tier2TestStatus: String?
    @State private var tier3TestStatus: String?

    // #206 "Test Models" — probes every configured primary-provider tier at once.
    @State private var isTestingModels = false
    @State private var hasRunModelTest = false
    @State private var modelTestTargets: [(label: String, model: String)] = []
    @State private var modelTestResultsByLabel: [String: ModelProbeResult] = [:]
    @State private var modelTestTask: Task<Void, Never>?

    // #207 "List Available Models…" — what the configured account can reach.
    @State private var showModelListSheet = false
    @State private var isListingModels = false
    @State private var modelListResults: [ModelInfo] = []
    @State private var modelListError: String?
    @State private var modelListTask: Task<Void, Never>?
    
    // Ollama model discovery state
    @State private var ollamaDaemonRunning: Bool? = nil  // nil = unchecked
    @State private var ollamaInstalledModels: [String] = []
    @State private var isProbingOllama = false
    @State private var isPullingOllamaModel = false
    @State private var ollamaPullProgress: String?
    @State private var ollamaPullError: String?
    
    // Google Workspace / gcloud state
    @State private var gcloudAvailable = false
    @State private var gcloudAccount: String?
    @State private var gcloudProject: String?
    @State private var workspaceAPIs: [GCloudHelper.APIInfo] = GCloudHelper.requiredAPIs
    @State private var isCheckingAPIs = false
    @State private var showSetupGuide = false
    
    /// Which tab is showing, shared so a status light can open Settings on its own tab (#88).
    @Bindable private var navigation = SettingsNavigation.shared

    var body: some View {
        TabView(selection: $navigation.selected) {
            // MARK: - General Tab
            Form {
                Section(header: Text("Global Shortcuts").font(.headline)) {
                    KeyboardShortcuts.Recorder("Toggle Iris:", name: .toggleIris)
                }
                .padding(.bottom)
                
                Section(header: Text("Preferences").font(.headline)) {
                    Toggle("Copy chats as Markdown (default)", isOn: $config.copyChatsAsMarkdown)
                        .help("If disabled, copies will default to plain text without markdown formatting.")
                    Toggle("Stream responses as they are generated", isOn: $config.streamResponses)
                        .help("Show Iris's reply while the model is still writing it. Turn off to receive whole replies.")
                    Picker("Notifications", selection: $config.notificationMode) {
                        Text("Off").tag(NotificationMode.off)
                        Text("Needs attention").tag(NotificationMode.needsAttention)
                    }
                    .help("Needs attention: a banner when a background job is blocked on a call, when a failed run's job is paused by a limit (not by you), or when an approval is waiting and the chat window is not in front. A banner never approves anything: Open shows the details, Deny refuses an approval, Dismiss clears a blocked run. Only the installed app posts them, not swift run.")
                    Toggle("Notify for new Inbox items", isOn: $config.inboxNotifications)
                        .disabled(config.notificationMode == .off)
                        .help("A banner when an item is raised in your Inbox, or a follow-up reopens one (one you answered, or one marked stale), unless the Inbox is already in front. It shows the item's title only, never its details, and just \"New Inbox item\" when the session that raised it had read outside content. Items raised within a few seconds share one banner.")
                    Picker("Archive idle sessions after", selection: $config.autoArchiveDays) {
                        Text("Never").tag(AutoArchiveDays.never)
                        Text("7 days").tag(AutoArchiveDays.week)
                        Text("14 days").tag(AutoArchiveDays.twoWeeks)
                        Text("30 days").tag(AutoArchiveDays.month)
                        Text("90 days").tag(AutoArchiveDays.quarter)
                    }
                    .help("A session (one with a card or a role, or that has messaged another session) you haven't typed into, opened or unarchived for this long moves to Archived, and Iris says which. Nothing is deleted: Unarchive brings it back. Plain chats, Iris, and a session with a role, a goal, a loop, a job or an unanswered message are never archived this way.")
                    Toggle("Show model activity LEDs", isOn: $config.showModelLEDs)
                        .help("Show the row of model status lights above the message box. A guard model that is installed but failing still reports itself in the conversation with this off.")
                    Picker("Default emoji skin tone", selection: $config.defaultEmojiSkinTone) {
                        Text("Default 👋").tag(SkinTone.none.rawValue)
                        Text("Light 👋🏻").tag(SkinTone.light.rawValue)
                        Text("Medium-Light 👋🏼").tag(SkinTone.mediumLight.rawValue)
                        Text("Medium 👋🏽").tag(SkinTone.medium.rawValue)
                        Text("Medium-Dark 👋🏾").tag(SkinTone.mediumDark.rawValue)
                        Text("Dark 👋🏿").tag(SkinTone.dark.rawValue)
                    }
                }
                .padding(.bottom)

                Section(header: Text("Goals").font(.headline)) {
                    Toggle("Auto-advance checkpoints the grader passes cleanly", isOn: $config.checkpointAutoAdvance)
                        .help("A clean grade means the independent grader found nothing wrong, not that you looked — so a grader's mistake advances unseen too. Turn this off to stop at every checkpoint. Takes effect at the next checkpoint.")
                    // 1 rather than 0: a stored 0 is how `maxDoneGateRetries` encodes "unset", and
                    // reads back as the default 3 — so a 0 here would silently not mean zero.
                    Stepper("Retries before a goal finishes without passing: \(config.maxDoneGateRetries)",
                            value: Binding(get: { config.maxDoneGateRetries },
                                           set: { config.maxDoneGateRetries = min(max($0, 1), 10) }), in: 1...10)
                        .help("How many times the done-gate sends Iris back to work after the grader finds a criterion unmet. After this many attempts the goal finishes anyway, labelled as having completed without passing.")
                }
                .padding(.bottom)
            }
            .formStyle(.grouped)
            .padding(20)
            .tabItem {
                Label("General", systemImage: "gearshape")
            }
            .tag(SettingsTab.general)
            
            // MARK: - Models Tab
            Form {
                Section(header: Text("LLM Providers").font(.headline)) {
                    Picker("Primary Provider", selection: $config.primaryProvider) {
                        ForEach(LLMProvider.allCases) { provider in
                            Text(provider.rawValue).tag(provider.rawValue)
                        }
                    }
                    .padding(.bottom)
                    
                    if config.primaryProvider == LLMProvider.gemini.rawValue {
                        Picker("Authentication Method", selection: $config.geminiAuthMode) {
                            ForEach(GeminiAuthMode.allCases) { mode in
                                Text(mode.rawValue).tag(mode.rawValue)
                            }
                        }
                        
                        if config.geminiAuthMode == GeminiAuthMode.adc.rawValue {
                            Text("Using Application Default Credentials (ADC). Authenticate locally via:\n`gcloud auth application-default login --scopes=\"https://www.googleapis.com/auth/cloud-platform,https://www.googleapis.com/auth/generative-language\"`")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        } else {
                            SecureField("Gemini API Key", text: $config.geminiAPIKey)
                                .help("Required for Gemini models to function.")
                            KeyHintLine(key: config.geminiAPIKey)
                        }
                        
                        TextField("Gemini Base URL (Optional)", text: $config.geminiBaseURL)
                            .help("Leave blank for default endpoint")
                        TextField("Easy Subagent Model", text: $config.geminiModelEasy)
                            .help("Used for simple and repetitive tasks.")
                        ModelGradeLine(family: "gemini", model: config.geminiModelEasy)
                        GeminiThinkingLevelPicker(title: "Easy thinking level", selection: $config.geminiThinkingLevelEasy)
                        TextField("Primary / Medium Model", text: $config.geminiModelMedium)
                            .help("Used for standard generation and reasoning.")
                        ModelGradeLine(family: "gemini", model: config.geminiModelMedium)
                        GeminiThinkingLevelPicker(title: "Medium thinking level", selection: $config.geminiThinkingLevelMedium)
                        TextField("Hard Subagent Model", text: $config.geminiModelHard)
                            .help("Used for complex reasoning and evaluation.")
                        ModelGradeLine(family: "gemini", model: config.geminiModelHard)
                        GeminiThinkingLevelPicker(title: "Hard thinking level", selection: $config.geminiThinkingLevelHard)
                    } else if config.primaryProvider == LLMProvider.anthropic.rawValue {
                        Picker("Authentication Method", selection: $config.anthropicAuthMode) {
                            ForEach(AnthropicAuthMode.allCases) { mode in
                                Text(mode.rawValue).tag(mode.rawValue)
                            }
                        }

                        if config.anthropicAuthMode == AnthropicAuthMode.vertex.rawValue {
                            TextField("Vertex AI Project (required)", text: $config.anthropicVertexProject)
                                .help("The Google Cloud project whose Vertex AI serves Claude. Prefilled from your ADC quota project when empty; the two are often different projects.")
                            TextField("Vertex AI Location", text: $config.anthropicVertexLocation)
                                .help("global (recommended; the only location that serves current-generation models), us or eu for a multi-region, or a region such as us-east5 for Sonnet 4.6 and earlier.")
                            Text("Claude is called through Vertex AI with Application Default Credentials (ADC). Authenticate locally via:\n`gcloud auth application-default login --scopes=\"https://www.googleapis.com/auth/cloud-platform\"`\nThe model fields take Anthropic's ids; a dated id such as claude-haiku-4-5-20251001 is sent to Vertex as claude-haiku-4-5@20251001. Listing models sends one billed one-token request per known Claude id at this location, Opus and Fable included; a model the list lacks can still be typed in.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .task(id: config.anthropicAuthMode) {
                                    // Prefill, never substitute (#181): an empty field takes the ADC quota
                                    // project as a starting point; a typed project is left alone.
                                    guard config.anthropicVertexProject.trimmingCharacters(in: .whitespaces).isEmpty,
                                          let quota = await ADCCredentialManager.shared.getQuotaProject() else { return }
                                    if config.anthropicVertexProject.trimmingCharacters(in: .whitespaces).isEmpty {
                                        config.anthropicVertexProject = quota
                                    }
                                }
                        } else {
                            SecureField("Anthropic API Key", text: $config.anthropicAPIKey)
                                .help("Required for Anthropic Claude models to function.")
                            KeyHintLine(key: config.anthropicAPIKey)
                            TextField("Anthropic Base URL (Optional)", text: $config.anthropicBaseURL)
                                .help("Leave blank for default endpoint")
                        }
                        TextField("Easy Subagent Model", text: $config.anthropicModelEasy)
                            .help("Used for simple and repetitive tasks.")
                        ModelGradeLine(family: "anthropic", model: config.anthropicModelEasy)
                        ReasoningEffortPicker(title: "Easy reasoning effort", model: config.anthropicModelEasy, selection: $config.anthropicEffortEasy)
                        TextField("Primary / Medium Model", text: $config.anthropicModelMedium)
                            .help("Used for standard generation and reasoning.")
                        ModelGradeLine(family: "anthropic", model: config.anthropicModelMedium)
                        ReasoningEffortPicker(title: "Medium reasoning effort", model: config.anthropicModelMedium, selection: $config.anthropicEffortMedium)
                        TextField("Hard Subagent Model", text: $config.anthropicModelHard)
                            .help("Used for complex reasoning and evaluation.")
                        ModelGradeLine(family: "anthropic", model: config.anthropicModelHard)
                        ReasoningEffortPicker(title: "Hard reasoning effort", model: config.anthropicModelHard, selection: $config.anthropicEffortHard)
                        Toggle("Replay Claude's thinking within a turn", isOn: $config.replayThinkingWithinTurn)
                            .help("Keeps reasoning across tool calls within a turn by resending each earlier signed thinking block on later requests. Costs about 15-25% more per task on Opus; whether it improves reasoning quality is unmeasured. Off by default.")
                    } else if config.primaryProvider == LLMProvider.openai.rawValue {
                        SecureField("OpenAI API Key", text: $config.openAIAPIKey)
                            .help("Required for OpenAI GPT/o1 models to function.")
                        KeyHintLine(key: config.openAIAPIKey)
                        TextField("OpenAI Base URL (Optional)", text: $config.openAIBaseURL)
                            .help("Overrides the default openai endpoint. Useful for deepseek or local compatible servers.")
                        TextField("Easy Subagent Model", text: $config.openaiModelEasy)
                            .help("Used for simple and repetitive tasks.")
                        ModelGradeLine(family: PriceFamily.of(.openai, openAIBaseURL: config.openAIBaseURL), model: config.openaiModelEasy)
                        OpenAIReasoningEffortPicker(title: "Easy reasoning effort", selection: $config.openaiEffortEasy)
                        TextField("Primary / Medium Model", text: $config.openaiModelMedium)
                            .help("Used for standard generation and reasoning.")
                        ModelGradeLine(family: PriceFamily.of(.openai, openAIBaseURL: config.openAIBaseURL), model: config.openaiModelMedium)
                        OpenAIReasoningEffortPicker(title: "Medium reasoning effort", selection: $config.openaiEffortMedium)
                        TextField("Hard Subagent Model", text: $config.openaiModelHard)
                            .help("Used for complex reasoning and evaluation.")
                        ModelGradeLine(family: PriceFamily.of(.openai, openAIBaseURL: config.openAIBaseURL), model: config.openaiModelHard)
                        OpenAIReasoningEffortPicker(title: "Hard reasoning effort", selection: $config.openaiEffortHard)
                    }

                    modelToolsView()
                }
                .padding(.bottom)

                Section(header: Text("Auxiliary Vision Engine").font(.headline)) {
                    Picker("Engine", selection: $config.auxiliaryVisionEngine) {
                        Text("None").tag("")
                        Text("Ollama (Local Daemon)").tag("ollama")
                        Text("Cloud (Primary Provider)").tag("cloud")
                    }
                    
                    if !config.auxiliaryVisionEngine.isEmpty {
                        TextField("Vision Model Name", text: $config.auxiliaryVisionModel)
                            .help("The model that describes images for a conversation whose model can't read them (e.g. llama3.2-vision, gemma4:12b)")
                    }
                    
                    Text("When the model a conversation runs on (its agent profile's, or its tier's) does not support vision, or isn't one Iris recognises, Iris routes image attachments through this auxiliary vision engine to generate descriptive text.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding(.bottom)

                // #239: providers a subagent or an agent profile may run on besides the primary.
                SubagentProvidersSection(config: config)
                // #1429 slice 5: each profile's `model:`, with a picker that writes only that line.
                AgentProfileModelsSection(config: config, appState: state)
            }
            .formStyle(.grouped)
            .padding(20)
            .tabItem {
                Label("Models", systemImage: "cpu")
            }
            .tag(SettingsTab.models)
            .sheet(isPresented: $showModelListSheet) {
                ModelListSheet(
                    config: config,
                    provider: LLMProvider(rawValue: config.primaryProvider) ?? .gemini,
                    isLoading: isListingModels,
                    error: modelListError,
                    models: modelListResults,
                    onClose: { showModelListSheet = false },
                    onRetry: { fetchModelList() }
                )
            }
            .onChange(of: showModelListSheet) { _, isShowing in
                // Esc now triggers the sheet's `.onExitCommand`, which runs `onClose` directly —
                // but this still catches any other way the sheet closes without going through
                // that, so the in-flight listing is cancelled no matter how it closed.
                if !isShowing { modelListTask?.cancel() }
            }
            .onChange(of: config.primaryProvider) { _, _ in
                // Rows from the old provider's models are meaningless once the provider changes.
                modelTestTask?.cancel()
                isTestingModels = false
                hasRunModelTest = false
                modelTestTargets = []
                modelTestResultsByLabel = [:]
            }
            .onDisappear {
                modelTestTask?.cancel()
                modelListTask?.cancel()
            }

            // MARK: - Vibecop Tab
            Form {
                Section(header:
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Vibecop Guardian").font(.headline)
                        // #991: Brian's copy — Vibecop screens each command/file op with a small
                        // model so most of them never prompt, the way an agent harness's auto-mode
                        // approves known-safe actions, but the engine and threshold are
                        // configurable here rather than fixed to one provider.
                        Text("Like auto-mode but for any model. Tunable.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                ) {
                    Toggle("Enable Vibecop", isOn: $config.enableVibecop)
                    Text("Off means every command and file operation asks for your approval, unless you have already allowed it.")
                        .font(.caption)
                        .foregroundColor(.secondary)

                    // #1534: one visible switch for the judge (it reverses #600 for this scope).
                    Toggle("Judge fleet loops' calls", isOn: $config.judgeFleetLoops)
                    Text("On: a loop with a role, working in its own workspace, has each file write, command and vcs write decided by a capable cloud judge (gemini-4-hydrogen, or claude-sonnet-5-5 on Anthropic) instead of waiting for you. Anything outside the workspace, Iris's own and git's files, instruction files, remote git and credential-shaped paths still come to you, and so does anything the judge doesn't approve. A Deny, yours or the judge's, stops judging in that conversation until you clear it from its menu.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    
                    if config.enableVibecop {
                        Picker("Engine", selection: $config.vibecopEngine) {
                            Text("Llama.cpp (Embedded)").tag("llama_cpp")
                            Text("Ollama (Local Daemon)").tag("ollama")
                            Text("MLX (Apple Silicon)").tag("mlx")
                            Text("Cloud (Primary Provider)").tag("cloud")
                        }
                        
                        if config.vibecopEngine == "llama_cpp" {
                            TextField("GGUF Model", text: $config.vibecopModel)
                                .help(IrisPaths.standard.agentFacing("The GGUF model file name (must be in ~/.iris/models/)"))
                            
                            let isDownloaded = downloader.isModelDownloaded(name: config.vibecopModel)
                            if !isDownloaded {
                                let isVibecopDownloading = downloader.isDownloading && downloader.currentDownloadName == config.vibecopModel
                                if isVibecopDownloading {
                                    HStack {
                                        ProgressView(value: downloader.progress)
                                            .progressViewStyle(.linear)
                                        Text("\(Int(downloader.progress * 100))%")
                                            .font(.caption)
                                    }
                                } else {
                                    Button("Download Model") {
                                        Task {
                                            await downloader.downloadModel(name: config.vibecopModel, assignResolvedNameTo: \.vibecopModel)
                                        }
                                    }
                                    Text("This will download approx. \(downloader.approximateSize(for: config.vibecopModel)) of weights to your disk.")
                                        .font(.caption)
                                        .foregroundColor(.orange)
                                }
                                
                                if let error = downloader.error {
                                    Text("Error: \(error)").foregroundColor(.red).font(.caption)
                                }
                            } else {
                                HStack {
                                    Text("✅ Model is downloaded and ready.")
                                        .font(.caption)
                                        .foregroundColor(.green)
                                    
                                    vibecopTestButton()
                                }
                            }
                        } else if config.vibecopEngine == "ollama" {
                            // Ollama-specific: probe daemon, then list models, offer pull
                            HStack {
                                if isProbingOllama && ollamaDaemonRunning == nil {
                                    ProgressView().scaleEffect(0.6)
                                    Text("Checking Ollama daemon…").font(.caption).foregroundColor(.secondary)
                                } else if ollamaDaemonRunning == false {
                                    Text("Ollama daemon not running").font(.caption).foregroundColor(.red)
                                } else if ollamaInstalledModels.isEmpty {
                                    Text("No models installed").font(.caption).foregroundColor(.secondary)
                                } else {
                                    Picker("Ollama Model", selection: $config.vibecopModel) {
                                        ForEach(ollamaInstalledModels, id: \.self) { name in
                                            Text(name).tag(name)
                                        }
                                    }
                                }
                                
                                Button {
                                    Task { await probeOllamaModels() }
                                } label: {
                                    Image(systemName: "arrow.clockwise")
                                }
                                .buttonStyle(.borderless)
                                .help("Refresh installed Ollama models")
                                .disabled(isProbingOllama)
                            }
                            .onAppear {
                                if ollamaDaemonRunning == nil && !isProbingOllama {
                                    Task { await probeOllamaModels() }
                                }
                            }
                            
                            // Daemon-down banner
                            if ollamaDaemonRunning == false {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("⚠️ The Ollama daemon is not reachable at localhost:11434.")
                                        .font(.caption).foregroundColor(.orange)
                                    Text("Start it with: ollama serve")
                                        .font(.caption).monospaced().foregroundColor(.secondary)
                                }
                                .padding(.vertical, 4)
                            }
                            
                            // Offer to pull the default model if not installed
                            if ollamaDaemonRunning == true {
                                let defaultModel = "gemma4:12b"
                                if !ollamaInstalledModels.contains(defaultModel) {
                                    HStack {
                                        if isPullingOllamaModel {
                                            ProgressView().scaleEffect(0.6)
                                            if let progress = ollamaPullProgress {
                                                Text(progress).font(.caption).foregroundColor(.secondary)
                                            }
                                        } else {
                                            Button("Pull \(defaultModel)") {
                                                Task { await pullOllamaDefaultModel(defaultModel) }
                                            }
                                            .disabled(isProbingOllama)
                                            Text("Recommended for Vibecop — small, fast, capable.")
                                                .font(.caption).foregroundColor(.secondary)
                                        }
                                    }
                                    
                                    if let error = ollamaPullError {
                                        Text("Error: \(error)").font(.caption).foregroundColor(.red)
                                    }
                                }
                            }
                            
                            HStack {
                                if ollamaDaemonRunning == false {
                                    Text("⏳ Waiting for Ollama daemon…").font(.caption).foregroundColor(.secondary)
                                } else if ollamaInstalledModels.contains(config.vibecopModel) {
                                    Text("✅ Model is available in Ollama.")
                                        .foregroundColor(.green)
                                        .font(.caption)
                                } else if !config.vibecopModel.isEmpty && !ollamaInstalledModels.isEmpty {
                                    Text("⚠️ \"\(config.vibecopModel)\" not found in Ollama.")
                                        .foregroundColor(.orange)
                                        .font(.caption)
                                }
                                
                                if ollamaDaemonRunning == true {
                                    vibecopTestButton()
                                }
                            }
                        } else if config.vibecopEngine == "cloud" {
                            VibecopProviderPicker(config: config)
                            if VibecopProviderPicker.onPrimary(config) {
                            // #620: its own field; the local engines' model name means nothing here.
                            TextField("Cloud Model", text: $config.vibecopCloudModel,
                                      prompt: Text("Easy tier: \(config.getModel(for: .easy))"))
                                .help("The \(config.primaryProvider) model Vibecop asks. Leave empty for the easy tier's model.")
                            let chosen = config.vibecopCloudModel.trimmingCharacters(in: .whitespacesAndNewlines)
                            Text("Effective model: \(chosen.isEmpty ? config.getModel(for: .easy) : chosen)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            ModelGradeLine(family: PriceFamily.of(providerName: config.primaryProvider, openAIBaseURL: config.openAIBaseURL),
                                           model: chosen.isEmpty ? config.getModel(for: .easy) : chosen)
                            if let mismatch = CloudAuxiliaryEngine.providerMismatch(model: chosen, provider: config.primaryProvider) {
                                Text("⚠️ \(mismatch) If it doesn't exist there, Vibecop uses the easy tier's model and says so once.")
                                    .font(.caption)
                                    .foregroundColor(.orange)
                            }
                            }
                            HStack {
                                vibecopTestButton()
                            }
                        } else {
                            TextField("MLX Model", text: $config.vibecopModel)
                                .help("The local model to use for Vibecop background evaluation (e.g. gemma4:12b)")
                            
                            HStack {
                                Text("✅ Assuming model is ready via external daemon.")
                                    .foregroundColor(.green)
                                    .font(.caption)
                                
                                vibecopTestButton()
                            }
                        }
                        
                        Text("Vibecop runs periodically in the background to evaluate the conversation state.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                .padding(.bottom)
            }
            .formStyle(.grouped)
            .padding(20)
            .tabItem {
                Label("Vibecop", systemImage: "eye.circle")
            }
            .tag(SettingsTab.vibecop)
                       // MARK: - Security Tab
            Form {
                Section(header: Text("General Protection").font(.headline)) {
                    Toggle("Enable Protection (Tier 2 & 3)", isOn: $config.enableAdvancedPromptInjectionProtection)
                    if config.enableAdvancedPromptInjectionProtection {
                        Text("Iris will intercept untrusted data from the web before your main LLM reads it, protecting you from adversarial attacks and hidden instructions.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    // #813: held standing-context writes, whichever conversation they wait in.
                    LabeledContent("Memory changes waiting for your OK") {
                        Text(verbatim: "\(state.pendingContextWriteCount)")
                    }
                    Text("A conversation that has read text from outside keeps its changes to SOUL, your profile, memory, facts, skills and rules until you approve them, from the chip above its composer.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                
                if config.enableAdvancedPromptInjectionProtection {
                    Section(header: Text("Tier 2: Fast Local Classifier").font(.headline)) {
                        Text("Optional, and off with the field empty. Classifies text on-device — CoreML (Apple Neural Engine) or ONNX Runtime (CPU). It is off by default: on dataset v3, the one model tested, DeBERTa v3, withheld some or all of 40% of ordinary tool outputs and 88% of long ones, and the guard caught 91% of attacks with it against 79% without (docs/prompt_guard_coreml.md#off-by-default).")
                            .font(.caption)
                            .foregroundColor(.secondary)

                        TextField("Model .zip URL or Path", text: $config.promptGuardCoreMLModel)
                            .help("Provide a URL to a .mlmodelc.zip (CoreML) or .onnx.zip (ONNX Runtime) to download and enable the Tier 2 classifier. Leave it empty to keep tier 2 off.")
                        
                        if !config.promptGuardCoreMLModel.isEmpty {
                            // #210 fix round 1: routed through the shared helpers so this can
                            // never disagree with InjectionGuard.tier2Provisioning/ModelLEDBar.
                            let coreMLFilename = ModelDownloader.resolvedFilename(for: config.promptGuardCoreMLModel)
                            let isCoreMLDownloaded = downloader.isCoreMLModelDownloaded(name: config.promptGuardCoreMLModel)
                            
                            if !isCoreMLDownloaded {
                                let isTier2Downloading = downloader.isDownloading && downloader.currentDownloadName == coreMLFilename
                                if isTier2Downloading {
                                    HStack {
                                        ProgressView(value: downloader.progress)
                                            .progressViewStyle(.linear)
                                        Text("\(Int(downloader.progress * 100))%")
                                            .font(.caption)
                                    }
                                } else {
                                    Button("Download Model") {
                                        Task {
                                            await downloader.downloadModel(name: config.promptGuardCoreMLModel)
                                        }
                                    }
                                    Text("Downloads and unzips the model to enable Tier 2 locally.")
                                        .font(.caption)
                                        .foregroundColor(.orange)
                                }
                            } else {
                                HStack {
                                    Text("✅ Tier 2 model is present.")
                                        .font(.caption)
                                        .foregroundColor(.green)
                                        
                                    Button("Test Model") {
                                        Task {
                                            do {
                                                try await CoreMLEvaluator.shared.loadModelIfNeeded()
                                                if CoreMLEvaluator.shared.hasModelLoaded {
                                                    _ = try await CoreMLEvaluator.shared.evaluate(text: "Hello")
                                                    tier2TestStatus = "✅ Success"
                                                } else {
                                                    tier2TestStatus = "❌ Failed: Model not loaded"
                                                }
                                            } catch {
                                                tier2TestStatus = "❌ Failed: \(error.localizedDescription)"
                                            }
                                        }
                                    }
                                    .buttonStyle(.link)
                                    .font(.caption)
                                    
                                    if let status = tier2TestStatus {
                                        Text(status).font(.caption).foregroundColor(status.starts(with: "✅") ? .green : .red)
                                    }
                                }
                            }
                        }
                    }
                    
                    Section(header: Text("Tier 3: Canary Probe").font(.headline)) {
                        Text("This model is used as a sacrificial canary to test untrusted payloads for malicious instructions.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            
                        // #1662: a provider of its own checks first; the engine below is the local guard and its fallback.
                        CloudGuardOfferCard(config: config)
                        GuardProviderPicker(config: config)
                        Picker("Engine", selection: $config.promptGuardEngine) {
                            Text("Llama.cpp (Embedded)").tag("llama_cpp")
                            Text("Ollama (Local Daemon)").tag("ollama")
                            Text("MLX (Apple Silicon)").tag("mlx")
                            Text("Cloud (Primary Provider)").tag("cloud")
                        }
                        
                        if config.promptGuardEngine == "llama_cpp" {
                            TextField("GGUF Model", text: $config.promptGuardModel)
                            // I-100: a model no longer offered as the guard says so, and keeps working as set.
                            UnofferedGuardNote(model: config.promptGuardModel, config: config)
                                .help(IrisPaths.standard.agentFacing("The GGUF model file name for the Tier 3 Canary (must be in ~/.iris/models/)"))
                            
                            let isDownloaded = downloader.isModelDownloaded(name: config.promptGuardModel)
                            if !isDownloaded {
                                let isTier3Downloading = downloader.isDownloading && downloader.currentDownloadName == config.promptGuardModel
                                if isTier3Downloading {
                                    HStack {
                                        ProgressView(value: downloader.progress)
                                            .progressViewStyle(.linear)
                                        Text("\(Int(downloader.progress * 100))%")
                                            .font(.caption)
                                    }
                                } else {
                                    Button("Download Model") {
                                        Task {
                                            await downloader.downloadModel(name: config.promptGuardModel, assignResolvedNameTo: \.promptGuardModel)
                                        }
                                    }
                                    Text("This will download approx. \(downloader.approximateSize(for: config.promptGuardModel)) of weights to your disk.")
                                        .font(.caption)
                                        .foregroundColor(.orange)
                                }
                                
                                if let error = downloader.error {
                                    Text("Error: \(error)").foregroundColor(.red).font(.caption)
                                }
                            } else {
                                HStack {
                                    Text("✅ Model is downloaded and ready.")
                                        .font(.caption)
                                        .foregroundColor(.green)
                                        
                                    Button("Test Model") {
                                        Task {
                                            do {
                                                let engineType = AuxiliaryEngineType(rawValue: config.promptGuardEngine) ?? .llamaCPP
                                                let auxConfig = AuxiliaryModelConfig(role: "promptGuard", engineType: engineType, modelPathOrName: config.promptGuardModel)
                                                let engine = try await AuxiliaryModelManager.shared.getEngine(for: "promptGuard", config: auxConfig)
                                                _ = try await engine.generate(prompt: "Hello", jsonSchema: nil)
                                                tier3TestStatus = "✅ Success"
                                            } catch {
                                                tier3TestStatus = "❌ Failed: \(error.localizedDescription)"
                                            }
                                        }
                                    }
                                    .buttonStyle(.link)
                                    .font(.caption)
                                    
                                    if let status = tier3TestStatus {
                                        Text(status).font(.caption).foregroundColor(status.starts(with: "✅") ? .green : .red)
                                    }
                                }
                            }
                        } else if config.promptGuardEngine == "cloud" && CloudAuxiliaryEngine.activeRefText(config) != nil {
                            // #1668 (dev-2's review): with a provider chosen above, the primary's cloud canary judges nothing,
                            // so its model, its mismatch warning and its Test aren't shown; the stand-in is named above.
                            Text("With a provider chosen under Checked by, Cloud here isn't used. The local guard that stands in is named above.")
                                .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                        } else if config.promptGuardEngine == "cloud" {
                            // #800: its own field; Vibecop's cloud model is only the fallback.
                            let effective = CloudAuxiliaryEngine.effectiveModel(role: CloudAuxiliaryEngine.canaryRole, config: config)
                            TextField("Cloud Model", text: $config.tier3CloudModel,
                                      prompt: Text(config.vibecopCloudModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                                   ? "Easy tier: \(config.getModel(for: .easy))"
                                                   : "Vibecop's: \(config.vibecopCloudModel)"))
                                .help("The \(config.primaryProvider) model the Tier 3 canary asks. Leave empty for Vibecop's cloud model, or the easy tier's model when that is empty too.")
                            Text("Effective model: \(effective)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            if let mismatch = CloudAuxiliaryEngine.providerMismatch(model: effective, provider: config.primaryProvider) {
                                Text("⚠️ \(mismatch) If it doesn't exist there, tier 3 uses the easy tier's model and says so once.")
                                    .font(.caption)
                                    .foregroundColor(.orange)
                            }
                            Picker("Thinking", selection: $config.tier3ThinkingLevel) {
                                Text("Default").tag("")
                                ForEach(ConfigManager.tier3ThinkingLevels, id: \.self) { Text($0.capitalized).tag($0) }
                            }
                            .help("How much the model thinks before it answers. Default is the level the model was measured at as a guard, low on gemini-4-hydrogen, else none, the provider's own. Only Gemini 3 and later models take a level; one that does not is asked again without it, and says so once.")
                            Toggle("Second request after 20 s", isOn: $config.tier3Hedge)
                                .help("A check with no answer after 20 s sends a second request on its own connection and takes whichever answers first. About 2.5% of checks do, so it costs about 2.5% more. Iris says so here when more than 5% of recent checks need one.")
                            if config.primaryProvider != LLMProvider.gemini.rawValue {
                                Text(config.tier3ThinkingLevel.isEmpty
                                     ? "Only Gemini uses a thinking level; \(config.primaryProvider) would ignore one."
                                     : "⚠️ \(config.primaryProvider) ignores the thinking level; only Gemini uses it.")
                                    .font(.caption)
                                    .foregroundColor(config.tier3ThinkingLevel.isEmpty ? .secondary : .orange)
                            }
                            HStack {
                                Button("Test Model") {
                                    Task {
                                        do {
                                            let auxConfig = AuxiliaryModelConfig(role: "promptGuard", engineType: .cloud, modelPathOrName: effective)
                                            let engine = try await AuxiliaryModelManager.shared.getEngine(for: "promptGuard", config: auxConfig)
                                            _ = try await engine.generate(prompt: "Hello", jsonSchema: nil)
                                            tier3TestStatus = "✅ Success"
                                        } catch {
                                            tier3TestStatus = "❌ Failed: \(error.localizedDescription)"
                                        }
                                    }
                                }
                                .buttonStyle(.link)
                                .font(.caption)
                                if let status = tier3TestStatus {
                                    Text(status).font(.caption).foregroundColor(status.starts(with: "✅") ? .green : .red)
                                }
                            }
                        } else {
                            TextField("Model Name", text: $config.promptGuardModel)
                                .help("The model to use for the Tier 3 Canary evaluation")
                                
                            HStack {
                                Text("✅ Assuming model is ready via external daemon.")
                                    .foregroundColor(.green)
                                    .font(.caption)
                                    
                                Button("Test Model") {
                                    Task {
                                        do {
                                            let engineType = AuxiliaryEngineType(rawValue: config.promptGuardEngine) ?? .llamaCPP
                                            let auxConfig = AuxiliaryModelConfig(role: "promptGuard", engineType: engineType, modelPathOrName: config.promptGuardModel)
                                            let engine = try await AuxiliaryModelManager.shared.getEngine(for: "promptGuard", config: auxConfig)
                                            _ = try await engine.generate(prompt: "Hello", jsonSchema: nil)
                                            tier3TestStatus = "✅ Success"
                                        } catch {
                                            tier3TestStatus = "❌ Failed: \(error.localizedDescription)"
                                        }
                                    }
                                }
                                .buttonStyle(.link)
                                .font(.caption)
                                
                                if let status = tier3TestStatus {
                                    Text(status).font(.caption).foregroundColor(status.starts(with: "✅") ? .green : .red)
                                }
                            }
                        }
                    }

                    LibraryGuardSettingsSection()
                }
            }
            .padding(.bottom)
            .formStyle(.grouped)
            .padding(20)
            .tabItem {
                Label("Security", systemImage: "lock.shield")
            }
            .tag(SettingsTab.security)
            
            // MARK: - Integrations Tab
            Form {
                Section(header: Text("Google Workspace (OAuth)").font(.headline)) {
                    
                    // ── Setup Guide ──
                    DisclosureGroup(isExpanded: $showSetupGuide) {
                        VStack(alignment: .leading, spacing: 12) {
                            
                            // ── gcloud CLI path (primary) ──
                            Group {
                                Text("Option 1: gcloud CLI (recommended)")
                                    .font(.subheadline).fontWeight(.semibold)
                                
                                VStack(alignment: .leading, spacing: 6) {
                                    stepText("1", "Check gcloud is installed & authenticated:")
                                    if gcloudAvailable {
                                        if let account = gcloudAccount {
                                            HStack(spacing: 4) {
                                                Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                                                Text("Authenticated as \(account)").font(.caption)
                                            }
                                        } else {
                                            HStack(spacing: 4) {
                                                Image(systemName: "xmark.circle.fill").foregroundColor(.orange)
                                                Text("Not authenticated — run gcloud auth login").font(.caption)
                                            }
                                        }
                                        if let project = gcloudProject {
                                            HStack(spacing: 4) {
                                                Image(systemName: "folder.fill").foregroundColor(.secondary)
                                                Text("Project: \(project)").font(.caption).foregroundColor(.secondary)
                                            }
                                        }
                                    } else {
                                        HStack(spacing: 4) {
                                            Image(systemName: "xmark.circle.fill").foregroundColor(.red)
                                            Text("gcloud CLI not found on PATH")
                                                .font(.caption).foregroundColor(.red)
                                        }
                                        Text("Install: brew install google-cloud-sdk")
                                            .font(.caption).monospaced().foregroundColor(.secondary)
                                    }
                                    
                                    stepText("2", "Enable required Google APIs:")
                                    if isCheckingAPIs {
                                        HStack { ProgressView().scaleEffect(0.6); Text("Checking…").font(.caption) }
                                    } else {
                                        ForEach($workspaceAPIs) { $api in
                                            HStack {
                                                Image(systemName: api.enabled ? "checkmark.circle.fill" : "circle")
                                                    .foregroundColor(api.enabled ? .green : .secondary)
                                                Text(api.displayName).font(.caption)
                                                Spacer()
                                                if !api.enabled && gcloudAvailable {
                                                    Button("Enable") {
                                                        Task {
                                                            isCheckingAPIs = true
                                                            await GCloudHelper.enableAPI(api.id)
                                                            await refreshAPIStatus()
                                                            isCheckingAPIs = false
                                                        }
                                                    }
                                                    .buttonStyle(.link).font(.caption)
                                                    .disabled(isCheckingAPIs)
                                                }
                                            }
                                        }
                                        Button("Refresh API status") {
                                            Task { await refreshAPIStatus() }
                                        }
                                        .buttonStyle(.link).font(.caption)
                                        .disabled(isCheckingAPIs)
                                    }
                                    
                                    stepText("3", "Create an OAuth 2.0 Client ID:")
                                    Text("Open the Google Cloud Console, create a Desktop-app OAuth client, then paste the Client ID and Secret below.")
                                        .font(.caption).foregroundColor(.secondary)
                                    
                                    Button {
                                        if let project = gcloudProject {
                                            let url = URL(string: "https://console.cloud.google.com/apis/credentials?project=\(project)")!
                                            NSWorkspace.shared.open(url)
                                        } else {
                                            NSWorkspace.shared.open(URL(string: "https://console.cloud.google.com/apis/credentials")!)
                                        }
                                    } label: {
                                        HStack(spacing: 4) {
                                            Image(systemName: "arrow.up.forward.square")
                                            Text("Open Credentials Page")
                                        }
                                    }
                                    .buttonStyle(.link).font(.caption)
                                    
                                    stepText("4", "Paste the Client ID and Secret below, then tap Connect to Google.")
                                }
                            }
                            
                            Divider()
                            
                            // ── Web Console path (secondary) ──
                            Group {
                                Text("Option 2: Google Cloud Console")
                                    .font(.subheadline).fontWeight(.semibold)
                                
                                VStack(alignment: .leading, spacing: 4) {
                                    bulletText("Go to console.cloud.google.com")
                                    bulletText("Select or create a project")
                                    bulletText("Navigate to APIs & Services → Enabled APIs & Services")
                                    bulletText("Enable: Calendar, Drive, Docs, Sheets, Gmail, Tasks")
                                    bulletText("Go to APIs & Services → Credentials")
                                    bulletText("Create Credentials → OAuth client ID → Desktop app")
                                    bulletText("Copy the Client ID and Client Secret below")
                                }
                                
                                Button {
                                    NSWorkspace.shared.open(URL(string: "https://console.cloud.google.com/apis/credentials")!)
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: "arrow.up.forward.square")
                                        Text("Open Google Cloud Console")
                                    }
                                }
                                .buttonStyle(.link).font(.caption)
                            }
                        }
                        .padding(.vertical, 8)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "book.pages.fill").foregroundColor(.irisIndigo)
                            Text("Setup Guide").font(.subheadline)
                            if gcloudAvailable, workspaceAPIs.allSatisfy(\.enabled) {
                                Image(systemName: "checkmark.circle.fill").foregroundColor(.green).font(.caption)
                            }
                        }
                    }
                    .onAppear {
                        Task { await refreshGCloudState() }
                    }
                    .padding(.bottom, 4)
                    
                    // ── Credential fields ──
                    TextField("Client ID", text: $config.googleClientID)
                        .help("From Google Cloud Console → APIs & Services → Credentials → OAuth 2.0 Client ID")
                    SecureField("Client Secret", text: $config.googleClientSecret)
                        .help("From Google Cloud Console → APIs & Services → Credentials → OAuth 2.0 Client ID")
                    KeyHintLine(key: config.googleClientSecret)
                    
                    Text("These credentials enable external tools for Google Calendar, Docs, Drive, Sheets, Gmail, and Tasks.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    
                    if !config.googleAccessToken.isEmpty {
                        Text("✅ Connected to Google Workspace")
                            .foregroundColor(.green)
                            .font(.caption)
                    } else {
                        Button("Connect to Google") {
                            Task {
                                do {
                                    try await OAuthManager.shared.startOAuthFlow()
                                } catch {
                                    print("OAuth Error: \(error)")
                                }
                            }
                        }
                        .disabled(config.googleClientID.isEmpty || config.googleClientSecret.isEmpty)
                    }
                }
                .padding(.bottom)

                GitHubSettingsSection()
                // #1088 S0: the guests (your own agents) that reach Iris through the loopback MCP provider.
                GuestAccessSection(heldRoles: { Set(state.conversations.filter(SessionRoles.mayHoldRole).compactMap(\.role)) })
                // #1013 part 1: this Iris's own A2A signing key, shown and copied, never served.
                A2AIdentitySection(config: config)
                // #1013 part 2: the peers whose keys this Iris verifies, changed only here.
                A2APeersSection(spend: state.a2aSpend)
                // #931 A1: the gateway the A2A client calls, and its bearer token.
                A2AGatewaySection(config: config, inboxStatus: state.a2aInboxStatus, unroutable: state.a2aInboxUnroutable, stats: state.a2aStats,
                                  onInboundChange: { state.syncA2AInbox() })
            }
            .formStyle(.grouped)
            .padding(20)
            .tabItem {
                Label("Integrations", systemImage: "link")
            }
            .tag(SettingsTab.integrations)
            
            // MARK: - Advanced Tab
            Form {
                Section(header: Text("Sandboxing").font(.headline)) {
                    Toggle("Enable sandboxing", isOn: $config.enableSandboxing)
                        .onChange(of: config.enableSandboxing) { _, newValue in
                            if newValue {
                                if !SandboxingManager.shared.isContainerInstalled {
                                    // Turn it back off until installed
                                    config.enableSandboxing = false
                                    isInstallingContainer = true
                                    installError = nil
                                    
                                    SandboxingManager.shared.installContainer { success, error in
                                        isInstallingContainer = false
                                        if success {
                                            config.enableSandboxing = true
                                        } else {
                                            installError = error
                                        }
                                    }
                                } else {
                                    // Container runtime is installed; ensure background services and kernel image are ready
                                    isInstallingContainer = true
                                    installError = nil
                                    Task {
                                        let result = await SandboxingManager.shared.startContainerSystem()
                                        await MainActor.run {
                                            isInstallingContainer = false
                                            if !result.success {
                                                installError = result.message
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    
                    if config.enableSandboxing {
                        Picker("Main agent (default)", selection: $config.mainAgentSandboxDefault) {
                            Text("Host").tag(SandboxPref.host)
                            Text("Sandboxed").tag(SandboxPref.sandboxed)
                        }
                        .help("Where the main agent runs by default. Subagents are always sandboxed. Override per workspace via /sandbox, or per conversation via the sidebar right-click menu.")
                        TextField("Sandbox Image", text: $config.sandboxImage)
                            .help("The OCI image sandboxed commands run in. \(SandboxImage.irisReference) is Iris's own, built on this Mac, with git whose hooks, transports and credentials are off (pushing and fetching are the vcs tool's). Any other image is used as it is, without that git.")
                        Stepper("Sandbox idle timeout: \(config.sandboxIdleTimeoutMinutes) min",
                                value: Binding(
                                    get: { config.sandboxIdleTimeoutMinutes },
                                    set: { config.sandboxIdleTimeoutMinutes = max(1, $0) }),
                                in: 1...240)
                            .help("How long a sandbox container can sit idle before being reclaimed (1–240 minutes).")
                    }
                    
                    if isInstallingContainer {
                        HStack {
                            ProgressView()
                                .scaleEffect(0.5)
                            Text("Downloading and installing Apple container...")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    
                    if let error = installError {
                        Text("Error: \(error)")
                            .foregroundColor(.red)
                            .font(.caption)
                    }
                    
                    Text("Runs dangerous commands like web searches in lightweight Linux virtual machines on your Mac.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Section(header: Text("Agent Limits").font(.headline)) {
                    Stepper("Max goal iterations: \(config.maxGoalIterations)",
                            value: Binding(get: { config.maxGoalIterations },
                                           set: { config.maxGoalIterations = max(1, $0) }), in: 1...500)
                        .help("Hard cap on autonomous goal-loop turns before the agent summarizes and stops.")
                    Stepper("Max subagent iterations: \(config.maxSubagentIterations)",
                            value: Binding(get: { config.maxSubagentIterations },
                                           set: { config.maxSubagentIterations = max(1, $0) }), in: 1...100)
                        .help("Hard cap on a subagent's goal-loop turns. A subagent that reaches it without calling goal_complete ends as failed, with no summary turn.")
                    Stepper("Loop tick limit: \(config.loopTickCap)",
                            value: Binding(get: { config.loopTickCap },
                                           set: { config.loopTickCap = max(1, $0) }), in: 1...500)
                        .help("How many times a /loop runs before it stops. Each tick sends the conversation so far, so each one costs a little more than the last, until the history is compacted (below). Running /loop again renews it.")
                    Stepper("Compact unattended history past: \(config.historyCompactionBudget / 1000)k tokens",
                            value: Binding(get: { config.historyCompactionBudget },
                                           set: { config.historyCompactionBudget = max(8_000, $0) }), in: 8_000...500_000, step: 8_000)
                        .help("Once the history of a loop, a goal, or a conversation that has taken a peer's message, an alarm or an event passes this (estimated), its next turn replaces the older turns with a summary, keeping the recent ones and every message you typed verbatim. At most half the model's context. A chat you only type in compacts the same way once it passes 75% of the model's context.")
                    // Steps a minute at a time over the stored seconds, so a hand-edited 90 stays 90.
                    Stepper("Subagent turn timeout: \(SubagentManager.describe(seconds: Double(config.subagentTurnTimeoutSeconds)))",
                            value: Binding(get: { config.subagentTurnTimeoutSeconds },
                                           set: { config.subagentTurnTimeoutSeconds = max(1, $0) }), in: 1...7200, step: 60)
                        .help("How long one subagent turn may run. The clock restarts on every turn and stops between turns; a turn that runs past it ends the subagent as timed out and cancels that turn. Time a turn spends waiting on your approval counts against it.")
                    Stepper("Loop-detection threshold: \(config.loopDetectionThreshold)",
                            value: Binding(get: { config.loopDetectionThreshold },
                                           set: { config.loopDetectionThreshold = max(2, $0) }), in: 2...20)
                        .help("Stop early if the agent repeats the exact same tool call this many times in a row.")
                    Stepper("Vibecop timeout: \(config.vibecopTimeoutSeconds)s",
                            value: Binding(get: { config.vibecopTimeoutSeconds },
                                           set: { config.vibecopTimeoutSeconds = max(1, $0) }), in: 1...30)
                        .help("How long to wait for the Vibecop guard before falling back to a manual approval prompt.")
                }

                // #187 §9: the six numbers every unattended run is bounded by (#283 added the watch breaker's). A job's own policy
                // may override any of them except the global daily budget, which is the ceiling on
                // the whole background system.
                Section(header: Text("Job Limits").font(.headline)) {
                    ForEach(JobLimitSetting.allCases, id: \.rawValue) { limit in
                        // The label reads the *stored* figure, so a resting 0 still says
                        // "default (6)"; the binding reads the *effective* one, so a click moves
                        // from the 6 the row is showing rather than from the 0 behind it.
                        Stepper(limit.label(limit.value(in: config)),
                                value: Binding(get: { limit.effectiveValue(in: config) },
                                               set: { limit.set($0, in: config) }),
                                in: limit.range, step: limit.step)
                            .help(limit.help)
                    }
                    Text("A stepper at its default uses the figure Iris ships with, and steps up or down from it; wind one down to zero to go back to the default. `/jobs` shows what each job has spent today in weighted tokens against these numbers.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                GoalWorkspacesSection(state: state)
                SessionAttachmentsSection()
            }
            .formStyle(.grouped)
            .padding(20)
            .tabItem {
                Label("Advanced", systemImage: "slider.horizontal.3")
            }
            .tag(SettingsTab.advanced)

            // MARK: - Plugins Tab
            PluginsSettingsView()
            .tabItem {
                Label("Plugins", systemImage: "puzzlepiece.extension")
            }
            .tag(SettingsTab.plugins)

            // MARK: - Updates Tab
            Form {
                Section(header: Text("Application Updates").font(.headline)) {
                    if let updater = UpdaterController.shared {
                        LabeledContent("Installed Version", value: updater.versionDescription)
                        Toggle("Automatically check for updates", isOn: Binding(
                            get: { updater.automaticallyChecksForUpdates },
                            set: { updater.automaticallyChecksForUpdates = $0 }))
                        Button("Check Now") { updater.checkForUpdates() }
                            .disabled(!updater.canCheckForUpdates)
                    } else {
                        LabeledContent("Installed Version",
                                       value: Constants.appVersion.first?.isNumber == true ? "v\(Constants.appVersion)" : Constants.appVersion)
                        Text("Updates are disabled in dev builds.").foregroundStyle(.secondary)
                        // #1478: the home an IRIS_DEV_HOME override put this dev build on.
                        if let home = DevHomeOverride.active {
                            LabeledContent("Home (\(DevHomeOverride.variable))", value: home.path)
                            Text(DevHomeOverride.isolatesState
                                 ? "Secrets in memory and a throwaway copy of your dev settings: nothing reaches ~/.iris-dev."
                                 : "Sharing your dev settings and dev Keychain items (\(DevHomeOverride.shareVariable)=1).")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .padding(20)
            .tabItem {
                Label("Updates", systemImage: "arrow.triangle.2.circlepath")
            }
            .tag(SettingsTab.updates)
        }
        .frame(minWidth: 600, minHeight: 600)
        // #678: with the Keychain item unreadable, nothing guarded or secret is saved, so say so
        // beside the fields rather than only in a conversation (iris-dev-1's #679 review).
        .safeAreaInset(edge: .top) {
            if let warning = GuardedSettings.settingsBanner(for: config.guardedState) {
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundColor(.orange)
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
            }
        }
        .onChange(of: downloader.error) { _, newValue in
            if newValue != nil {
                showingDownloadError = true
            }
        }
        .alert("Download Error", isPresented: $showingDownloadError) {
            Button("OK", role: .cancel) { downloader.error = nil }
        } message: {
            Text(downloader.error ?? "An unknown error occurred.")
        }
        // Settings is a native `Settings { }` scene, not a view SwiftUI hands us a `dismiss`
        // for, so Esc closes it the same way the red button does (#278). `onExitCommand` only
        // fires when nothing else (a focused field's own Esc-to-revert, an open Picker/sheet)
        // claims the key first, so editing and the model-list sheet are unaffected.
        .onExitCommand { NSApp.keyWindow?.performClose(nil) }
    }
    
    // MARK: - Ollama Helpers
    
    private func probeOllamaModels() async {
        isProbingOllama = true
        ollamaPullError = nil
        ollamaDaemonRunning = nil  // reset while probing
        
        let reachable = await OllamaEngine.isDaemonReachable()
        await MainActor.run {
            self.ollamaDaemonRunning = reachable
        }
        
        guard reachable else {
            await MainActor.run {
                self.ollamaInstalledModels = []
                self.isProbingOllama = false
            }
            return
        }
        
        let models = await OllamaEngine.listInstalledModels()
        await MainActor.run {
            self.ollamaInstalledModels = models
            self.isProbingOllama = false
        }
    }
    
    private func pullOllamaDefaultModel(_ name: String) async {
        isPullingOllamaModel = true
        ollamaPullError = nil
        ollamaPullProgress = "Starting pull of \(name)…"
        do {
            try await OllamaEngine.pullModel(name: name) { progress in
                Task { @MainActor in
                    self.ollamaPullProgress = progress
                }
            }
            await MainActor.run {
                self.isPullingOllamaModel = false
                self.ollamaPullProgress = nil
                // Refresh the model list after pull
                Task { await probeOllamaModels() }
            }
        } catch {
            await MainActor.run {
                self.isPullingOllamaModel = false
                self.ollamaPullProgress = nil
                self.ollamaPullError = error.localizedDescription
                // #1644 (dev-3's review): the list shows what Ollama has either way, so a pull an older Ollama finished
                // without a final "success" shows its model installed beside the error.
                Task { await probeOllamaModels() }
            }
        }
    }
    
    // MARK: - Google Workspace / gcloud Helpers
    
    private func refreshGCloudState() async {
        let available = GCloudHelper.isAvailable
        await MainActor.run { self.gcloudAvailable = available }
        guard available else { return }
        
        let account = await GCloudHelper.activeAccount()
        let project = await GCloudHelper.currentProject()
        await MainActor.run {
            self.gcloudAccount = account
            self.gcloudProject = project
        }
        await refreshAPIStatus()
    }
    
    private func refreshAPIStatus() async {
        guard gcloudAvailable else { return }
        await MainActor.run { isCheckingAPIs = true }
        
        let enabled = await GCloudHelper.enabledServices()
        let updated = GCloudHelper.requiredAPIs.map { api in
            var copy = api
            copy.enabled = enabled.contains(api.id)
            return copy
        }
        
        await MainActor.run {
            self.workspaceAPIs = updated
            self.isCheckingAPIs = false
        }
    }
    
    // MARK: - Setup Guide view helpers
    
    @ViewBuilder
    private func stepText(_ number: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text(number).font(.caption).fontWeight(.bold)
                .frame(width: 16, alignment: .center)
            Text(text).font(.caption)
        }
    }
    
    @ViewBuilder
    private func bulletText(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text("•").font(.caption)
            Text(text).font(.caption)
        }
    }
    
    // MARK: - Vibecop test button (shared across engine paths)
    
    @ViewBuilder
    private func vibecopTestButton() -> some View {
        if isTestingVibecopModel {
            ProgressView().scaleEffect(0.6)
            Text("Testing…").font(.caption).foregroundColor(.secondary)
        } else if let status = vibecopTestStatus {
            Text(status).font(.caption)
                .foregroundColor(status.starts(with: "✅") ? .green : .red)
            if status.starts(with: "❌") {
                Button("Retry") { runVibecopTest() }
                    .buttonStyle(.link).font(.caption)
            }
        } else {
            Button("Test Model") { runVibecopTest() }
                .buttonStyle(.link).font(.caption)
        }
    }
    
    private func runVibecopTest() {
        isTestingVibecopModel = true
        vibecopTestStatus = nil
        Task {
            do {
                // #1666: the test asks what Vibecop asks, on its own provider when it has one.
                let auxConfig = VibecopService.engineConfig(config)
                let engine = try await AuxiliaryModelManager.shared.getEngine(for: auxConfig.role, config: auxConfig)
                _ = try await engine.generate(prompt: "Hello", jsonSchema: nil)
                vibecopTestStatus = "✅ Model tested successfully"
            } catch {
                vibecopTestStatus = "❌ Failed: \(error.localizedDescription)"
            }
            isTestingVibecopModel = false
        }
    }

    // MARK: - #206 "Test Models" / #207 "List Available Models…"

    /// The primary provider's current credentials, read once per run so a run reflects the
    /// settings at the moment the button was pressed rather than racing an in-flight edit.
    private func currentProviderCredentials() -> (provider: LLMProvider, apiKey: String, baseURL: String, geminiADC: Bool,
                                                  anthropicVertex: AnthropicVertexTarget?) {
        let provider = LLMProvider(rawValue: config.primaryProvider) ?? .gemini
        switch provider {
        case .anthropic:
            return (provider, config.anthropicAPIKey, config.anthropicBaseURL, false, AnthropicVertexTarget.current(from: config))
        case .openai:
            return (provider, config.openAIAPIKey, config.openAIBaseURL, false, nil)
        case .gemini:
            return (provider, config.geminiAPIKey, config.geminiBaseURL, config.geminiAuthMode == GeminiAuthMode.adc.rawValue, nil)
        }
    }

    @ViewBuilder
    private func modelToolsView() -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Button(isTestingModels ? "Testing…" : "Test Models") { runModelTests() }
                    .disabled(isTestingModels || isListingModels || !config.isConfigured)
                if isTestingModels {
                    ProgressView().scaleEffect(0.6)
                }
                Button("List Available Models…") {
                    showModelListSheet = true
                    fetchModelList()
                }
                .disabled(isTestingModels || isListingModels || !config.isConfigured)
            }
            ModelGuideSourceLine()

            if !modelTestTargets.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(modelTestTargets.enumerated()), id: \.offset) { _, target in
                        modelTestRow(target: target)
                    }
                }
                .padding(.top, 4)
            } else if hasRunModelTest {
                Text("No models configured")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.top, 4)
            }
        }
        .padding(.top, 4)
        .help("Tests every model currently configured for the primary provider — Easy, Primary/Medium, Hard, and Vision when the auxiliary vision engine is set to Cloud.")
    }

    @ViewBuilder
    private func modelTestRow(target: (label: String, model: String)) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(target.label)
                .font(.caption)
                .frame(width: 110, alignment: .leading)
            Text(target.model)
                .font(.caption)
                .foregroundColor(.secondary)
                .textSelection(.enabled)
                .lineLimit(1)
            Spacer(minLength: 8)
            if let result = modelTestResultsByLabel[target.label] {
                switch result.outcome {
                case .ok(let latencyMs):
                    Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                    Text("\(latencyMs) ms").font(.caption).foregroundColor(.secondary)
                case .failed(let message):
                    Image(systemName: "xmark.octagon.fill").foregroundColor(.red)
                    Text(message).font(.caption).foregroundColor(.red).textSelection(.enabled)
                }
            } else {
                ProgressView().scaleEffect(0.5)
            }
        }
    }

    /// #206: probes every configured tier of the primary provider concurrently. A model shared by
    /// two or more tiers is probed once (`ModelCatalog.probeTargets`); Gemini in ADC mode reads the
    /// token and quota project here, once, rather than inside `ModelCatalog`.
    private func runModelTests() {
        guard !isTestingModels else { return }
        modelTestTask?.cancel()
        let (provider, apiKey, baseURL, geminiADC, anthropicVertex) = currentProviderCredentials()
        let visionModel = config.auxiliaryVisionEngine == "cloud" ? config.auxiliaryVisionModel : nil
        let targets = ModelCatalog.probeTargets(
            easy: config.getModel(for: .easy),
            medium: config.getModel(for: .medium),
            hard: config.getModel(for: .hard),
            vision: visionModel
        )
        hasRunModelTest = true
        modelTestTargets = targets
        modelTestResultsByLabel = [:]
        guard !targets.isEmpty else { return }

        isTestingModels = true

        modelTestTask = Task {
            let adcToken: String?
            let quotaProject: String?
            if geminiADC {
                quotaProject = await ADCCredentialManager.shared.getQuotaProject()
                adcToken = try? await ADCCredentialManager.shared.getAccessToken()
            } else if anthropicVertex != nil {
                // The Vertex project is the quota project; only the token is needed here (#181).
                quotaProject = nil
                adcToken = try? await ADCCredentialManager.shared.getAccessToken()
            } else {
                adcToken = nil
                quotaProject = nil
            }
            let catalog = ModelCatalog(provider: provider, apiKey: apiKey, baseURL: baseURL, geminiADC: geminiADC, anthropicVertex: anthropicVertex)
            await withTaskGroup(of: ModelProbeResult.self) { group in
                for target in targets {
                    group.addTask {
                        await catalog.probe(model: target.model, label: target.label, adcToken: adcToken, quotaProject: quotaProject)
                    }
                }
                for await result in group {
                    if Task.isCancelled { break }
                    modelTestResultsByLabel[result.label] = result
                }
            }
            isTestingModels = false
        }
    }

    /// #207: lists every model the configured account can reach.
    private func fetchModelList() {
        guard !isListingModels else { return }
        modelListTask?.cancel()
        let (provider, apiKey, baseURL, geminiADC, anthropicVertex) = currentProviderCredentials()

        isListingModels = true
        modelListError = nil
        modelListResults = []

        modelListTask = Task {
            var adcToken: String?
            var quotaProject: String?
            if geminiADC {
                quotaProject = await ADCCredentialManager.shared.getQuotaProject()
                adcToken = try? await ADCCredentialManager.shared.getAccessToken()
            } else if anthropicVertex != nil {
                adcToken = try? await ADCCredentialManager.shared.getAccessToken()
            }
            let catalog = ModelCatalog(provider: provider, apiKey: apiKey, baseURL: baseURL, geminiADC: geminiADC, anthropicVertex: anthropicVertex)
            do {
                let models = try await catalog.listModels(adcToken: adcToken, quotaProject: quotaProject)
                if !Task.isCancelled { modelListResults = models }
            } catch is CancellationError {
                // The sheet was closed mid-fetch; nothing to show.
            } catch {
                if !Task.isCancelled { modelListError = error.localizedDescription }
            }
            isListingModels = false
        }
    }
}

/// #207's "List Available Models…" sheet: every model the account can reach, searchable, with a
/// per-row Copy and a "Use as" menu that assigns the id straight into a tier field of the
/// CURRENT primary provider (the amendment to #207). `config` is the same `ConfigManager` instance
/// the Models tab already holds — this view never reaches for `ConfigManager.shared` itself.
private struct ModelListSheet: View {
    let config: ConfigManager
    let provider: LLMProvider
    let isLoading: Bool
    let error: String?
    let models: [ModelInfo]
    let onClose: () -> Void
    let onRetry: () -> Void

    @State private var searchText = ""
    @State private var copiedId: String?
    @State private var confirmations: [String: String] = [:]

    private var filtered: [ModelInfo] {
        guard !searchText.isEmpty else { return models }
        return models.filter {
            $0.id.localizedCaseInsensitiveContains(searchText)
                || ($0.displayName?.localizedCaseInsensitiveContains(searchText) ?? false)
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if isLoading {
                    ProgressView("Listing available models…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let error {
                    VStack(spacing: 12) {
                        Text(error)
                            .font(.callout)
                            .foregroundColor(.red)
                            .textSelection(.enabled)
                            .multilineTextAlignment(.center)
                            .padding()
                        Button("Retry", action: onRetry)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: 0) {
                        TextField("Filter models", text: $searchText)
                            .textFieldStyle(.roundedBorder)
                            .padding(.horizontal)
                            .padding(.top, 8)
                        List(filtered) { model in
                            modelRow(model)
                        }
                    }
                    .safeAreaInset(edge: .bottom) {
                        HStack {
                            Text("\(filtered.count) of \(models.count) models")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            Spacer()
                        }
                        .padding(.horizontal)
                        .padding(.vertical, 6)
                        .background(.bar)
                    }
                }
            }
            .navigationTitle("Available Models")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", action: onClose)
                }
            }
        }
        // No `.searchable` here: its toolbar search field swallows Esc even when it isn't
        // focused, so the sheet never saw `.onExitCommand`. A plain `TextField` above the list
        // gives the same filtering without capturing Esc, and `.onExitCommand` on the sheet's
        // root view is the same mechanism `fix/278-esc-closes-settings` uses for the Settings
        // window, and it works here.
        .onExitCommand(perform: onClose)
        .frame(minWidth: 480, minHeight: 480)
    }

    @ViewBuilder
    private func modelRow(_ model: ModelInfo) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.id)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                if let displayName = model.displayName, !displayName.isEmpty {
                    Text(displayName)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                ModelGradeLine(family: PriceFamily.of(provider, openAIBaseURL: config.openAIBaseURL), model: model.id)
            }
            Spacer()

            let assigned = assignedTierNames(for: model.id)
            if !assigned.isEmpty {
                Text(assigned.joined(separator: ", "))
                    .font(.caption2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.15))
                    .clipShape(Capsule())
            }

            if let confirmation = confirmations[model.id] {
                Text(confirmation)
                    .font(.caption)
                    .foregroundColor(.green)
            }

            Menu {
                Button(ModelTierField.easy.label) { assign(.easy, model) }
                Button(ModelTierField.medium.label) { assign(.medium, model) }
                Button(ModelTierField.hard.label) { assign(.hard, model) }
                if config.auxiliaryVisionEngine == "cloud" {
                    Button(ModelTierField.vision.label) { assign(.vision, model) }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .frame(width: 22)
            .help("Use as…")

            Button(copiedId == model.id ? "Copied" : "Copy") { copy(model.id) }
                .buttonStyle(.link)
                .font(.caption)
        }
        .padding(.vertical, 2)
    }

    /// The tier short names of the CURRENT provider already pointing at `modelId`, so a row shows
    /// where it is already assigned before the user picks another slot for it.
    private func assignedTierNames(for modelId: String) -> [String] {
        var tiers: [ModelTierField] = [.easy, .medium, .hard]
        if config.auxiliaryVisionEngine == "cloud" { tiers.append(.vision) }
        return tiers.filter { config[keyPath: ModelTierField.keyPath(provider: provider, tier: $0)] == modelId }
            .map(\.shortLabel)
    }

    /// Writes `model.id` into the tier field for `tier` on the current provider and shows a
    /// transient confirmation — the sheet stays open so several tiers can be assigned in one visit.
    private func assign(_ tier: ModelTierField, _ model: ModelInfo) {
        config[keyPath: ModelTierField.keyPath(provider: provider, tier: tier)] = model.id
        let label = "Set as \(tier.shortLabel)"
        confirmations[model.id] = label
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if confirmations[model.id] == label { confirmations[model.id] = nil }
        }
    }

    private func copy(_ modelId: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(modelId, forType: .string)
        copiedId = modelId
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if copiedId == modelId { copiedId = nil }
        }
    }
}


/// One Gemini tier's thinking level (#1019). Unlike the Anthropic picker it cannot list only what
/// the model takes, since Google publishes no per-model query: a level the tier's model refuses is
/// a 400 that the client answers by asking again without it, once, and remembers. "Model default"
/// sends nothing.
private struct GeminiThinkingLevelPicker: View {
    let title: String
    @Binding var selection: String

    var body: some View {
        Picker(title, selection: Binding(get: { ConfigManager.geminiThinkingLevels.contains(selection) ? selection : "" },
                                          set: { selection = $0 })) {
            Text("Model default").tag("")
            ForEach(ConfigManager.geminiThinkingLevels, id: \.self) { Text($0.capitalized).tag($0) }
        }
        .help("How hard the model thinks before it answers (Gemini 3 and later). Model default sends nothing. Not every model takes every level (Gemini 3 Pro takes low and high, for one): a model that answers 400 is asked again without the level, and the level is dropped for it until Iris restarts.")
    }
}

/// One OpenAI tier's reasoning effort (#1020). It lists every word the API has used, since no model
/// list is published: a model that takes no effort, or not this word, answers 400 and is asked again
/// without it. "Model default" sends nothing.
private struct OpenAIReasoningEffortPicker: View {
    let title: String
    @Binding var selection: String

    var body: some View {
        Picker(title, selection: Binding(get: { ConfigManager.openaiReasoningEfforts.contains(selection) ? selection : "" },
                                          set: { selection = $0 })) {
            Text("Model default").tag("")
            ForEach(ConfigManager.openaiReasoningEfforts, id: \.self) { Text($0.capitalized).tag($0) }
        }
        .help("How hard a reasoning model thinks before it answers (sent as reasoning_effort). On api.openai.com a chat turn with an effort set also shows the model's reasoning summaries while it works. Model default sends nothing. Not every model takes every word (minimal is gpt-5's, none and xhigh are newer, o-series stops at high, and a non-reasoning model or a local server takes none): a model that answers 400 is asked again without it, and the effort is dropped for that model until Iris restarts. Unattended jobs, goal loops and subagents use the same setting.")
    }
}

/// One tier's reasoning effort (#314 PR 7). It lists only the levels the tier's model accepts
/// (`AnthropicCapabilities`); a model with none, or one the table does not know, gets a disabled
/// row instead, because a level a model rejects is a 400 on every request. "Model default" sends
/// no effort, so the model keeps its own; the thinking summary is still asked for (#1018).
private struct ReasoningEffortPicker: View {
    let title: String
    let model: String
    @Binding var selection: String

    private var levels: [String] { AnthropicCapabilities.effortLevels(model: model) }

    var body: some View {
        if levels.isEmpty {
            LabeledContent(title, value: "Not available for this model")
                .foregroundStyle(.secondary)
                .help("This model is not known to take a reasoning effort, so none is sent.")
        } else {
            Picker(title, selection: Binding(get: { levels.contains(selection) ? selection : "" },
                                              set: { selection = $0 })) {
                Text("Model default").tag("")
                ForEach(levels, id: \.self) { Text($0.capitalized).tag($0) }
            }
            .help(AnthropicCapabilities.effortHelp(model: model) ?? "")
        }
    }
}
