import SwiftUI

/// Settings → Integrations → A2A gateway (#931 A1): the gateway's URL and bearer token. The URL is a
/// guarded setting; the token goes in its own Keychain item (`a2aGatewayService`) and is never shown back.
/// #931 B1: and whether Iris accepts peers' tasks there (a guarded flag, off by default), with the inbox's status.
struct A2AGatewaySection: View {
    @Bindable var config: ConfigManager
    var keychain: KeychainManager = .shared
    var inboxStatus: A2AInbox.Status = .stopped
    var unroutable = 0
    /// This launch's inbox counters, for the details below the status (#1729 S1).
    var stats: A2AStats?
    /// Opens or closes the inbox after the toggle changes.
    var onInboundChange: () -> Void = {}

    @State private var urlDraft = ""
    @State private var tokenDraft = ""
    @State private var status = ""
    @State private var problem: String?
    @State private var gatewayKeyDraft = ""
    @State private var gatewayKeyLine = ""
    @State private var gatewayKeyProblem: String?

    var body: some View {
        Section(header: Text("A2A gateway").font(.headline)) {
            Text("The gateway Iris sends its A2A calls through. Every call carries this token.")
                .font(.caption).foregroundColor(.secondary)
            TextField("Gateway URL (https://…)", text: $urlDraft)
                .commitsOnBlur { commitURL() }
            if let unsaved = UnsavedDraft.note(draft: urlDraft, saved: config.a2aGatewayBaseURL) {
                Text(verbatim: unsaved).font(.caption).foregroundColor(.orange)
            }
            SecureField("Gateway token", text: $tokenDraft)
                .onSubmit { saveToken() }
            // The minder's #1671 pass: a field of dots looks as done as a typed URL, so a token not yet saved says so.
            if let unsaved = UnsavedDraft.tokenNote(tokenDraft) {
                Text(verbatim: unsaved).font(.caption).foregroundColor(.orange)
            }
            HStack {
                Button("Save Token") { saveToken() }.disabled(tokenDraft.isEmpty)
                Button("Remove Token", role: .destructive) { removeToken() }
            }
            Text(verbatim: problem ?? status).font(.caption).foregroundColor(problem == nil ? .secondary : .orange)
            // #1761: the gateway's own key, which it signs a peer offline or a deadline with. Kept apart from the peers.
            TextField("Gateway key (mldsa65:…)", text: $gatewayKeyDraft)
                .onSubmit { pinGatewayKey() }
            HStack {
                Button("Pin Gateway Key") { pinGatewayKey() }.disabled(gatewayKeyDraft.isEmpty)
                Button("Remove Gateway Key", role: .destructive) { unpinGatewayKey() }
            }
            Text(verbatim: gatewayKeyProblem ?? gatewayKeyLine).font(.caption)
                .foregroundColor(gatewayKeyProblem == nil ? .secondary : .orange)
            Toggle("Accept tasks from peers", isOn: Binding(get: { config.a2aAcceptInbound },
                                                            set: { config.a2aAcceptInbound = $0; onInboundChange() }))
            Text("While Iris runs, it keeps its inbox open at this gateway. A peer's signed task runs on the access you gave that peer, one at a time: every call is checked first, and one that isn't approved waits in your Inbox, unless the judge's provider refused to read it as unsafe. Turning this off, sleep and quit stop a running task. Iris signs off when the Mac sleeps or Iris quits.")
                .font(.caption).foregroundColor(.secondary)
            if config.a2aAcceptInbound {
                Text(verbatim: Self.describe(inboxStatus) + Self.describe(unroutable: unroutable)).font(.caption)
                    .foregroundColor({ if case .failed = inboxStatus { return Color.orange } else { return Color.secondary } }())
                if let stats {
                    // #1749: a setup mistake the inbox's signals point to, under its status; re-read like the details.
                    TimelineView(.periodic(from: .now, by: 2)) { _ in
                        let setup = A2AStats.setupLines(stats.snapshot)
                        if !setup.isEmpty {
                            Text(verbatim: setup.joined(separator: "\n")).font(.caption).foregroundColor(.orange)
                        }
                    }
                }
                if let stats {
                    // #1729 S1: re-read every 2 s; the counters change off the main actor, unobserved.
                    DisclosureGroup("Inbox details") {
                        TimelineView(.periodic(from: .now, by: 2)) { context in
                            Text(verbatim: A2AStats.lines(stats.snapshot, time: { A2AStats.localTime($0, now: context.date) },
                                                         clock: { A2AStats.localClock($0, now: context.date) })
                                .joined(separator: "\n"))
                                .font(.caption.monospaced()).foregroundColor(.secondary)
                        }
                    }
                    .font(.caption)
                }
            }
        }
        .onAppear {
            urlDraft = config.a2aGatewayBaseURL
            refresh()
        }
    }

    private func refresh() {
        status = A2AConfig.status(config: config, keychain: keychain)
        gatewayKeyLine = A2AGatewayKeyStore.describe(wire: A2AGatewayKeyStore(keychain: keychain).wire())
    }

    private func pinGatewayKey() {
        switch A2AGatewayKeyStore(keychain: keychain).pin(gatewayKeyDraft) {
        case .success: gatewayKeyDraft = ""; gatewayKeyProblem = nil
        case .failure(let why): gatewayKeyProblem = why.message
        }
        refresh()
    }

    private func unpinGatewayKey() {
        if case .failure(let why) = A2AGatewayKeyStore(keychain: keychain).unpin() { gatewayKeyProblem = why.message } else { gatewayKeyProblem = nil }
        refresh()
    }

    static func describe(unroutable: Int) -> String {
        unroutable == 0 ? "" : " \(unroutable) deliver\(unroutable == 1 ? "y" : "ies") Iris couldn't read since it opened (each fails that task and reconnects)."
    }

    static func describe(_ status: A2AInbox.Status) -> String {
        switch status {
        case .stopped: "Inbox: closed."
        case .connecting: "Inbox: connecting…"
        case .connected: "Inbox: open."
        case .retrying(let why): "Inbox: reconnecting (\(why))."
        case .failed(let why): "Inbox: stopped. \(why) Turn it off and on to try again."
        }
    }

    private func commitURL() {
        status = Self.commitURL(urlDraft, config: config, keychain: keychain)
        problem = nil
    }

    /// Saves the URL draft, trimmed, and returns the status it now gives, which names the https rule for one that breaks
    /// it. #1663: called on Return, focus loss and the section going away, not on Return alone. An unchanged draft
    /// writes nothing: the URL is a guarded setting, and each save rewrites its Keychain item.
    static func commitURL(_ draft: String, config: ConfigManager, keychain: KeychainManager) -> String {
        let url = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if url != config.a2aGatewayBaseURL { config.a2aGatewayBaseURL = url }
        return A2AConfig.status(config: config, keychain: keychain)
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
