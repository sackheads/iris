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

    @Environment(\.dismiss) private var dismiss
    @State private var prompt = ""
    @State private var role = ""
    @State private var tier: ModelTier?
    @State private var toolsNarrowed = false
    @State private var tools: [String] = []
    @State private var skillsNarrowed = false
    @State private var skills: [String] = []
    @State private var vibecop = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: "Agent profile: \(profile.name)").font(.headline)
            Form {
                TextField("Role", text: $role, prompt: Text("none"))
                Picker("Tier", selection: $tier) {
                    Text("Default (medium)").tag(ModelTier?.none)
                    ForEach(ModelTier.allCases, id: \.self) { Text($0.rawValue).tag(Optional($0)) }
                }
                Section {
                    names("Tools", narrowed: $toolsNarrowed, names: $tools, known: knownTools,
                          always: AgentProfile.flowTools.sorted())
                    names("Skills", narrowed: $skillsNarrowed, names: $skills, known: knownSkills, always: [])
                } header: {
                    Text("Focus: what this profile's conversations are offered. Not a permission.")
                }
                Section("Vibecop guidance") {
                    TextEditor(text: $vibecop).font(.body.monospaced()).frame(minHeight: 60, maxHeight: 120)
                    Text("Text Vibecop reads when it judges this profile's conversations. It adds allowances inside Vibecop's own rules and decides nothing itself.")
                        .font(.caption).foregroundColor(.secondary)
                    if vibecop.utf8.count > AgentProfileStore.vibecopSoftCap {
                        Text("Over 4 KB: Vibecop reads only the first 4 KB.").font(.caption).foregroundColor(.orange)
                    }
                }
                Section("Prompt") {
                    TextEditor(text: $prompt).font(.body.monospaced()).frame(minHeight: 160)
                    if prompt.utf8.count > AgentProfileStore.promptSoftCap {
                        Text("Over 32 KB: every turn of this profile's conversations carries all of it.").font(.caption).foregroundColor(.orange)
                    }
                }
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
        .frame(minWidth: 520, minHeight: 560)
        .onAppear(perform: load)
    }

    private var knownTools: [String] { (appState.knownCapabilities?.tools ?? []).sorted() }
    private var knownSkills: [String] { (appState.knownCapabilities?.skills ?? []).sorted() }

    /// A list key: all (no list), or a checklist of what this launch knows plus any name the file already has, which is
    /// kept even when it's unknown now (an MCP server can simply be off).
    private func names(_ title: String, narrowed: Binding<Bool>, names: Binding<[String]>, known: [String],
                       always: [String]) -> some View {
        VStack(alignment: .leading) {
            Toggle("\(title): only these", isOn: narrowed)
            if narrowed.wrappedValue {
                let all = Array(Set(known).union(names.wrappedValue)).sorted()
                ScrollView {
                    VStack(alignment: .leading) {
                        ForEach(all, id: \.self) { name in
                            Toggle(isOn: Binding(get: { names.wrappedValue.contains(name) }, set: { on in
                                if on { names.wrappedValue.append(name) } else { names.wrappedValue.removeAll { $0 == name } }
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

    private func load() {
        prompt = profile.prompt
        role = profile.role ?? ""
        tier = profile.tier
        toolsNarrowed = profile.tools != nil
        tools = profile.tools ?? []
        skillsNarrowed = profile.skills != nil
        skills = profile.skills ?? []
        vibecop = profile.vibecop ?? ""
    }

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
        if prompt.trimmingCharacters(in: .whitespacesAndNewlines) != profile.prompt { e.prompt = prompt }
        return e
    }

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
