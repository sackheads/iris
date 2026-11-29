import SwiftUI

/// Settings → Integrations → A2A gateway (#931 A1): the gateway's URL and bearer token. The URL is a
/// guarded setting; the token goes in its own Keychain item (`a2aGatewayService`) and is never shown back.
struct A2AGatewaySection: View {
    @Bindable var config: ConfigManager
    var keychain: KeychainManager = .shared

    @State private var urlDraft = ""
    @State private var tokenDraft = ""
    @State private var status = ""
    @State private var problem: String?

    var body: some View {
        Section(header: Text("A2A gateway").font(.headline)) {
            Text("The gateway Iris sends its A2A calls through. Every call carries this token.")
                .font(.caption).foregroundColor(.secondary)
            TextField("Gateway URL (https://…)", text: $urlDraft)
                .onSubmit { commitURL() }
            SecureField("Gateway token", text: $tokenDraft)
                .onSubmit { saveToken() }
            HStack {
                Button("Save Token") { saveToken() }.disabled(tokenDraft.isEmpty)
                Button("Remove Token", role: .destructive) { removeToken() }
            }
            Text(verbatim: problem ?? status).font(.caption).foregroundColor(problem == nil ? .secondary : .orange)
        }
        .onAppear {
            urlDraft = config.a2aGatewayBaseURL
            refresh()
        }
    }

    private func refresh() { status = A2AConfig.status(config: config, keychain: keychain) }

    private func commitURL() {
        config.a2aGatewayBaseURL = urlDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        problem = nil
        refresh()
    }

    private func saveToken() {
        guard let token = A2AConfig.normalizedToken(tokenDraft) else {
            problem = "That isn't a token: it's empty, or has spaces or line breaks in it."
            return
        }
        do {
            try keychain.updateSecretsOrThrow(service: KeychainManager.a2aGatewayService) { $0["token"] = token }
            tokenDraft = ""
            problem = nil
        } catch {
            problem = "The token couldn't be saved to the Keychain: \(error.localizedDescription)"
        }
        refresh()
    }

    private func removeToken() {
        do {
            try keychain.updateSecretsOrThrow(service: KeychainManager.a2aGatewayService) { $0["token"] = nil }
            problem = nil
        } catch {
            problem = "The token couldn't be removed from the Keychain: \(error.localizedDescription)"
        }
        refresh()
    }
}
