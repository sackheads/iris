import SwiftUI

/// Settings → Models → Agent profiles (#1429 slice 5, #961): each profile's `model:` and a picker that writes only that
/// line (`AgentProfileStore.writeProfileModel`), never another key. The only caller of that write, and of S2's
/// `createProfile`, `duplicateProfile` and `deleteProfile`.
struct AgentProfileModelsSection: View {
    @Bindable var config: ConfigManager
    /// Settings' `AppState`, for the editor (#961).
    let appState: AppState
    var store = AgentProfileStore()
    var keychain: KeychainManager = .shared

    /// Bumped after a write, so rows re-read their files.
    @State private var revision = 0
    @State private var errors: [String: String] = [:]
    /// #961: the profile whose editor is open.
    @State private var editing: AgentProfile?
    /// #961 S2: a New or Duplicate in progress (`copying` nil for New), the name typed, and a Delete awaiting its confirm.
    @State private var naming = false
    @State private var copying: AgentProfile?
    @State private var newName = ""
    @State private var deleting: AgentProfile?
    @State private var listError: String?

    var body: some View {
        profilesSection
        // #1847: beside the profiles, sharing their revision, so a secret a profile edit names shows at once (the minder).
        RoleEnvSecretsSection(store: store, keychain: keychain, profilesRevision: revision)
    }

    @ViewBuilder private var profilesSection: some View {
        let _ = revision
        let profiles = store.list()
        let registered = config.registeredModels(keychain: keychain)
        Section(header: Text("Agent profiles").font(.headline)) {
            Text("The model each agent profile's conversations run on. Picking one changes only the `model:` line of its file. It applies to new conversations and to Apply Agent Profile; a conversation already running keeps the model it started with. Edit… changes the rest of the profile, which its conversations take on their next turn.")
                .font(.caption).foregroundColor(.secondary)
            if profiles.isEmpty {
                Text("No agent profiles yet.").foregroundColor(.secondary)
            }
            Button("New Agent Profile…") { copying = nil; newName = ""; naming = true }
            if let listError {
                Text(verbatim: listError).font(.caption).foregroundColor(.red)
            }
            ForEach(profiles, id: \.name) { entry in
                switch entry.load {
                case .loaded(let profile): row(profile, registered: registered)
                case .unreadable(let why): Text(verbatim: "\(entry.name): \(why)").foregroundColor(.orange)
                case .missing: EmptyView()
                }
            }
        }
        .alert(copying.map { "Duplicate \($0.name)" } ?? "New agent profile", isPresented: $naming) {
            TextField("name", text: $newName)
            Button(copying == nil ? "Create" : "Duplicate") { create() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(verbatim: Self.nameNote(ProfileUsage.of(newName.trimmingCharacters(in: .whitespaces), in: appState.conversations)))
        }
        .confirmationDialog(deleting.map { "Move \($0.name) to the Trash?" } ?? "", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { profile in
            Button("Move to Trash", role: .destructive) { delete(profile) }
            Button("Cancel", role: .cancel) {}
        } message: { profile in
            Text(verbatim: Self.deleteNote(ProfileUsage.of(profile.name, in: appState.conversations)))
        }
    }

    /// What New and Duplicate say about the name. A conversation remembers its profile by name, so one still naming a
    /// deleted profile takes up a new one of that name on its next turn (dev-3): said when any does.
    static func nameNote(_ usage: ProfileUsage) -> String {
        let base = "Lowercase letters, digits and dashes. The name is also the file's, in the agent profiles folder."
        let count = usage.conversations + usage.loops
        guard count > 0 else { return base }
        return base + " \(count) conversation\(count == 1 ? " still names" : "s still name") this profile and will take this one on its next turn."
    }

    /// What Delete's confirm says: the file goes to the Trash, and what's using the profile keeps running on its last copy.
    static func deleteNote(_ usage: ProfileUsage) -> String {
        var parts: [String] = []
        if usage.loops > 0 { parts.append("\(usage.loops) running loop\(usage.loops == 1 ? "" : "s")") }
        if usage.conversations > 0 { parts.append("\(usage.conversations) open conversation\(usage.conversations == 1 ? "" : "s")") }
        let using = parts.isEmpty ? "" : " Used by " + parts.joined(separator: " and ") + ": they keep running on the copy they last read."
        return "The file moves to the Trash, so it can be put back." + using
    }

    private func create() {
        let name = newName.trimmingCharacters(in: .whitespaces)
        let result = copying.map { store.duplicateProfile($0.name, as: name, expectingHash: $0.contentHash) } ?? store.createProfile(name)
        switch result {
        case .success: listError = nil
        case .failure(let why): listError = why.message
        }
        copying = nil
        revision += 1
    }

    private func delete(_ profile: AgentProfile) {
        switch store.deleteProfile(profile.name, expectingHash: profile.contentHash) {
        case .success: errors[profile.name] = nil
        case .failure(let why): errors[profile.name] = why.message
        }
        deleting = nil
        revision += 1
    }

    private func row(_ profile: AgentProfile, registered: [ModelRef]) -> some View {
        let status = config.profileModelStatus(profile, keychain: keychain)
        let defaultLabel = "Default (primary, \((profile.tier ?? .medium).rawValue))"
        return VStack(alignment: .leading, spacing: 4) {
            if case .unreadable = status {
                // A `model:` the parser can't read is shown, not rewritten (Fork P2).
                LabeledContent(profile.name, value: defaultLabel)
            } else {
                // The current model stays listed even when it isn't usable, so the picker never hides what the file says.
                let options = profile.model.map { registered.contains($0) ? registered : [$0] + registered } ?? registered
                Picker(profile.name, selection: Binding(get: { profile.model }, set: { pick($0, for: profile) })) {
                    Text(verbatim: defaultLabel).tag(ModelRef?.none)
                    ForEach(options, id: \.self) { ref in
                        Text(verbatim: ref == profile.model && status.isUnavailable ? "\(ref.text) (unavailable)" : ref.text).tag(Optional(ref))
                    }
                }
            }
            if let caption = status.caption {
                Text(verbatim: caption).font(.caption).foregroundColor(.orange)
            }
            if let error = errors[profile.name] {
                Text(verbatim: error).font(.caption).foregroundColor(.red)
            }
            HStack {
                Button("Edit…") { editing = profile }
                // The suggested name stays within the 32-character limit (dev-1).
                Button("Duplicate…") { copying = profile; newName = String(profile.name.prefix(27)) + "-copy"; naming = true }
                Button("Delete…", role: .destructive) { deleting = profile }
            }
        }
        .sheet(isPresented: Binding(get: { editing?.name == profile.name }, set: { if !$0 { editing = nil } })) {
            if let editing { AgentProfileEditorSheet(profile: editing, store: store, appState: appState) { revision += 1 } }
        }
    }

    private func pick(_ ref: ModelRef?, for profile: AgentProfile) {
        guard ref != profile.model else { return }
        switch store.writeProfileModel(ref, forProfile: profile.name, expectingHash: profile.contentHash) {
        case .success: errors[profile.name] = nil
        case .failure(let why): errors[profile.name] = why.message
        }
        revision += 1
    }
}
