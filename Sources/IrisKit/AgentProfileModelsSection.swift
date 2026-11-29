import SwiftUI

/// Settings → Models → Agent profiles (#1429 slice 5, #961): each profile's `model:` and a picker that writes only that
/// line (`AgentProfileStore.writeProfileModel`), never another key. The only caller of that write.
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

    var body: some View {
        let _ = revision
        let profiles = store.list()
        let registered = config.registeredModels(keychain: keychain)
        Section(header: Text("Agent profiles").font(.headline)) {
            Text("The model each agent profile's conversations run on. Picking one changes only the `model:` line of its file. It applies to new conversations and to Apply Agent Profile; a conversation already running keeps the model it started with. Edit… changes the rest of the profile, which its conversations take on their next turn.")
                .font(.caption).foregroundColor(.secondary)
            if profiles.isEmpty {
                Text("No agent profiles yet.").foregroundColor(.secondary)
            }
            ForEach(profiles, id: \.name) { entry in
                switch entry.load {
                case .loaded(let profile): row(profile, registered: registered)
                case .unreadable(let why): Text(verbatim: "\(entry.name): \(why)").foregroundColor(.orange)
                case .missing: EmptyView()
                }
            }
        }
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
            Button("Edit…") { editing = profile }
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
