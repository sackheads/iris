import SwiftUI

/// Settings → Models → Secrets for agent profiles (#1847): the values behind the names profiles pass to their role
/// sessions' commands (`env:`), kept in one Keychain item (`RoleEnv.keychainService`). A value is only ever written or
/// cleared here, never shown back. The profiles and the item's names are read on appear, after a profile edit
/// (`profilesRevision`) and after a save, never in `body`, so typing a value reads neither (the minder's review).
struct RoleEnvSecretsSection: View {
    var store = AgentProfileStore()
    var keychain: KeychainManager = .shared
    /// `AgentProfileModelsSection`'s revision, bumped by a profile save, so a newly named secret shows at once.
    var profilesRevision = 0

    @State private var usedBy: [String: [String]] = [:]
    @State private var stored: Set<String> = []
    @State private var typed: [String: String] = [:]

    var body: some View {
        let names = usedBy.keys.sorted() + stored.subtracting(usedBy.keys).sorted()
        Section(header: Text("Secrets for agent profiles").font(.headline)) {
            Text(Self.caption).font(.caption).foregroundColor(.secondary)
            if names.isEmpty {
                Text("No profile passes a secret yet. Name one in a profile's editor (Secrets passed).").foregroundColor(.secondary)
            }
            ForEach(names, id: \.self) { name in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(verbatim: name).font(.body.monospaced())
                        Spacer()
                        Text(stored.contains(name) ? "set" : "not set").font(.caption)
                            .foregroundColor(stored.contains(name) ? .secondary : .orange)
                    }
                    HStack {
                        SecureField("value", text: Binding(get: { typed[name] ?? "" }, set: { typed[name] = $0 }))
                        Button("Save") { save(name, typed[name] ?? "") }.disabled((typed[name] ?? "").isEmpty)
                        Button("Clear", role: .destructive) { save(name, nil) }.disabled(!stored.contains(name))
                    }
                    Text(verbatim: usedBy[name].map { "Passed by " + $0.joined(separator: ", ") } ?? "Passed by no profile now")
                        .font(.caption).foregroundColor(.secondary)
                }
            }
        }
        .onAppear(perform: load)
        .onChange(of: profilesRevision) { load() }
    }

    nonisolated static let caption = "The values of the secrets agent profiles pass to their role sessions' commands, on your own turns only. Every session of a profile that names one gets it. Stored in Iris's Keychain, and never shown here again."

    /// Each passed name and the profiles that pass it.
    nonisolated static func usedBy(_ profiles: [(name: String, load: AgentProfileStore.Load)]) -> [String: [String]] {
        var out: [String: [String]] = [:]
        for entry in profiles {
            guard case .loaded(let profile) = entry.load else { continue }
            for name in profile.env { out[name, default: []].append(profile.name) }
        }
        return out
    }

    private func load() {
        usedBy = Self.usedBy(store.list())
        stored = Set(keychain.secrets(service: RoleEnv.keychainService).keys)
    }

    private func save(_ name: String, _ value: String?) {
        guard RoleEnv.refusal(name) == nil else { return }
        keychain.updateSecrets(service: RoleEnv.keychainService) { $0[name] = value }
        typed[name] = nil
        stored = Set(keychain.secrets(service: RoleEnv.keychainService).keys)
    }
}
