import SwiftUI

/// #961 S1: Settings' editor for one agent profile: its prompt, role, tier, tools, skills and Vibecop guidance. It's the
/// only caller of `AgentProfileStore.writeProfile` (`AgentProfileWriteTests` pins that). Tools and skills are focus,
/// what the profile's conversations are offered, never a permission (`AgentToolScope`).
struct AgentProfileEditorSheet: View {
    let profile: AgentProfile
    var store = AgentProfileStore()
    /// For the profile's users and the known tool and skill names; Settings passes its own.
    let appState: AppState
    /// Called after a save, or a refusal that re-read the file, so the list re-reads it.
    var onChange: () -> Void
    /// Whether Iris has a GitHub token, as last read (at launch, or a Settings save, #1861): without one the GitHub switch gives the network alone (the minder).
    var hasGitHubToken = ConfigManager.shared.hasGitHubToken

    @Environment(\.dismiss) private var dismiss
    @State private var prompt = ""
    @State private var role = ""
    @State private var tier: ModelTier?
    @State private var toolsNarrowed = false
    @State private var tools: [String] = []
    @State private var skillsNarrowed = false
    @State private var skills: [String] = []
    @State private var vibecop = ""
    @State private var github = false
    @State private var network = false
    @State private var envText = ""
    @State private var error: String?

    init(profile: AgentProfile, store: AgentProfileStore = AgentProfileStore(), appState: AppState, onChange: @escaping () -> Void) {
        self.profile = profile
        self.store = store
        self.appState = appState
        self.onChange = onChange
        // Seeded here rather than on appear, so the first layout, and a test's measurement, already has the file's content.
        _prompt = State(initialValue: profile.prompt)
        _role = State(initialValue: profile.role ?? "")
        _tier = State(initialValue: profile.tier)
        _toolsNarrowed = State(initialValue: profile.tools != nil)
        _tools = State(initialValue: profile.tools ?? [])
        _skillsNarrowed = State(initialValue: profile.skills != nil)
        _skills = State(initialValue: profile.skills ?? [])
        _vibecop = State(initialValue: profile.vibecop ?? "")
        _github = State(initialValue: profile.github)
        _network = State(initialValue: profile.network)
        _envText = State(initialValue: profile.env.joined(separator: ", "))
    }

    /// #1825: the least height the sheet asks for. It asked for 560, more than a sheet gets in a small Settings window, and
    /// the presenter clipped the title and the buttons rather than shrink anything. Settings' window is at least 600 pt, and
    /// a window's own chrome takes about 90 of that from a sheet (#631 measured 310 of 400).
    static let minHeight: CGFloat = 420

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: "Agent profile: \(profile.name)").font(.headline)
            // A grouped form scrolls, so what doesn't fit scrolls inside it. Its priority gives it room before the prompt,
            // up to its cap: the prompt takes the slack and is the first to shrink.
            Form {
                TextField("Role", text: $role, prompt: Text("none"))
                Picker("Tier", selection: $tier) {
                    Text("Default (medium)").tag(ModelTier?.none)
                    ForEach(ModelTier.allCases, id: \.self) { Text($0.rawValue).tag(Optional($0)) }
                }
                Section {
                    FocusList(title: "Tools", narrowed: $toolsNarrowed, names: $tools, known: knownTools,
                              always: AgentProfile.flowTools.sorted())
                    FocusList(title: "Skills", narrowed: $skillsNarrowed, names: $skills, known: knownSkills, always: [])
                } header: {
                    Text("Focus: what this profile's conversations are offered.")
                } footer: {
                    Text(FocusList.caption).font(.caption).foregroundColor(.secondary)
                }
                Section("Network and GitHub") {
                    // GitHub needs the network, so it shows the network on with it (Brian: split before merge).
                    Toggle("Network", isOn: github ? .constant(true) : $network).disabled(github)
                    Text(Self.networkSwitchText).font(.caption).foregroundColor(.secondary)
                    Toggle("GitHub", isOn: $github)
                    Text(Self.githubSwitchText(hasToken: hasGitHubToken)).font(.caption).foregroundColor(.secondary)
                    Text(github ? Self.githubSwitchRisk : Self.networkSwitchRisk).font(.caption).foregroundColor(.orange)
                    Link("What these give a session, and the risk", destination: Self.githubDocsURL).font(.caption)
                    // #1847: named secrets, beside the switches. The values are set in Settings, never here.
                    TextField("Secrets passed", text: $envText, prompt: Text("none, e.g. NPM_TOKEN"))
                    Text(Self.envText).font(.caption).foregroundColor(.secondary)
                    if !envNames.isEmpty {
                        Text(Self.envRisk).font(.caption).foregroundColor(.orange)
                    }
                }
                Section("Vibecop guidance") {
                    TextEditor(text: $vibecop).font(.body.monospaced()).frame(minHeight: 60, maxHeight: 120)
                    Text("Text Vibecop reads when it judges this profile's conversations. It adds allowances inside Vibecop's own rules and decides nothing itself.")
                        .font(.caption).foregroundColor(.secondary)
                    if vibecop.utf8.count > AgentProfileStore.vibecopSoftCap {
                        Text("Over 4 KB: Vibecop reads only the first 4 KB.").font(.caption).foregroundColor(.orange)
                    }
                }
            }
            .formStyle(.grouped)
            .frame(minHeight: 150, idealHeight: 340, maxHeight: 340)
            .layoutPriority(1)
            Text("Prompt").font(.subheadline.weight(.semibold))
            TextEditor(text: $prompt).font(.body.monospaced())
                .frame(minHeight: 90, maxHeight: .infinity)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.secondary.opacity(0.3)))
            if prompt.utf8.count > AgentProfileStore.promptSoftCap {
                Text("Over 32 KB: every turn of this profile's conversations carries all of it.").font(.caption).foregroundColor(.orange)
            }
            if let note = ProfileUsage.of(profile.name, in: appState.conversations).note {
                Text(verbatim: note).font(.caption).foregroundColor(.secondary)
            } else {
                Text("A saved change applies to this profile's conversations on their next turn, as an edit of the file does.")
                    .font(.caption).foregroundColor(.secondary)
            }
            if let error {
                Text(verbatim: error).font(.caption).foregroundColor(.red)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") { save() }.keyboardShortcut(.defaultAction).disabled(edit.isEmpty)
            }
        }
        .padding()
        .frame(minWidth: 520, idealWidth: 560, minHeight: Self.minHeight, idealHeight: 680)
    }

    private var knownTools: [String] { (appState.knownCapabilities?.tools ?? []).sorted() }
    private var knownSkills: [String] { (appState.knownCapabilities?.skills ?? []).sorted() }

    /// Only what differs from the file.
    private var edit: ProfileEdit {
        var e = ProfileEdit()
        let newRole = role.trimmingCharacters(in: .whitespaces)
        if (newRole.isEmpty ? nil : newRole) != profile.role { e.role = .some(newRole.isEmpty ? nil : newRole) }
        if tier != profile.tier { e.tier = .some(tier) }
        let newTools = toolsNarrowed ? tools : nil
        if newTools != profile.tools { e.tools = .some(newTools) }
        let newSkills = skillsNarrowed ? skills : nil
        if newSkills != profile.skills { e.skills = .some(newSkills) }
        let newVibecop = vibecop.trimmingCharacters(in: .whitespacesAndNewlines)
        if (newVibecop.isEmpty ? nil : newVibecop) != profile.vibecop { e.vibecop = .some(newVibecop.isEmpty ? nil : newVibecop) }
        if github != profile.github { e.github = github }
        if network != profile.network { e.network = network }
        if envNames != profile.env { e.env = envNames }
        if prompt.trimmingCharacters(in: .whitespacesAndNewlines) != profile.prompt { e.prompt = prompt }
        return e
    }

    /// #1847: the names typed, split on commas and spaces, in order, each once.
    private var envNames: [String] { Self.envNames(envText) }

    nonisolated static func envNames(_ text: String) -> [String] {
        text.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init)
            .reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
    }

    nonisolated static let envText = "On your own turns, this profile's sessions' commands get these secrets as environment variables, their values from Iris's Keychain (set in Settings → Models → Secrets for agent profiles). Usually needs Network too."
    nonisolated static let envRisk = "Every session using this profile gets them, and anything it runs can use or send them, a cloned repository's build scripts included. A value printed back is hidden as a convenience, not a guarantee."

    /// #1837: one line on what each switch gives, one on the risk, and the docs for the rest (planner).
    nonisolated static let networkSwitchText = "On your own turns, this profile's sessions' commands get the internet, with no GitHub account: curl, a public clone in their own checkout folder."
    nonisolated static let networkSwitchRisk = "Anything they run can send out what the session can read, a cloned repository's build scripts included."
    nonisolated static func githubSwitchText(hasToken: Bool) -> String {
        hasToken
            ? "Turns the network on too, and adds Iris's GitHub account: gh, git fetch and push."
            : "Turns the network on too. Iris has no GitHub token yet, so they get no GitHub account until one is set in Settings → GitHub."
    }
    static let githubSwitchRisk = "Anything they run can use or send that token, a cloned repository's build scripts included. Give Iris a fine-grained token limited to the repositories they need."
    static let githubDocsURL = URL(string: "https://github.com/sackheads/iris/blob/main/docs/agent_profiles.md#network-and-github")!

    private func save() {
        switch store.writeProfile(edit, forProfile: profile.name, expectingHash: profile.contentHash) {
        case .success:
            onChange()
            dismiss()
        case .failure(let why):
            // The sheet stays open on every refusal, so the message is read and the typed edit isn't lost (dev-3).
            error = why.message
            if why == .changedOnDisk { onChange() }
        }
    }
}

/// #1854: a list key as a two-way choice that reads right at a glance: all (the default, no list in the file) or a list,
/// with the checklist under the second. It used to be a "<Title>: only these" checkbox, which unchecked looked like
/// nothing was offered. A checklist of what this launch knows plus any name the file already has, which is kept even
/// when it's unknown now (an MCP server can simply be off).
struct FocusList: View {
    let title: String
    @Binding var narrowed: Bool
    @Binding var names: [String]
    let known: [String]
    let always: [String]

    static let allLabel = "All (default)"
    static let listLabel = "Limit to a list…"
    // A left-out tool isn't declared, so a call to it is refused (#811): "not a permission" is the true line, not "blocks nothing".
    static let caption = "Narrowing lowers prompt cost and tool eagerness. It isn't a permission: approvals don't change, and a command can still do what a left-out tool would."

    var body: some View {
        VStack(alignment: .leading) {
            Picker("\(title):", selection: $narrowed) {
                Text(Self.allLabel).tag(false)
                Text(Self.listLabel).tag(true)
            }
            .pickerStyle(.radioGroup)
            if narrowed {
                let all = Array(Set(known).union(names)).sorted()
                ScrollView {
                    VStack(alignment: .leading) {
                        ForEach(all, id: \.self) { name in
                            Toggle(isOn: Binding(get: { names.contains(name) }, set: { on in
                                if on { names.append(name) } else { names.removeAll { $0 == name } }
                            })) {
                                Text(verbatim: known.contains(name) ? name : "\(name) (unknown now)")
                            }
                        }
                    }
                }
                .frame(maxHeight: 160)
                if !always.isEmpty {
                    Text(verbatim: "Always offered: " + always.joined(separator: ", ")).font(.caption).foregroundColor(.secondary)
                }
            }
        }
    }
}
