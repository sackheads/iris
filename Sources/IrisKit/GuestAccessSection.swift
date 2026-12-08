import SwiftUI
import AppKit

/// Settings → Integrations → Guest access (#1088 S0), drawn over `GuestAccessModel`, which holds every rule.
/// A guest is one of your own agents: it reaches Iris through the loopback MCP provider with a named token,
/// steers the roles ticked here, and those roles may spend the Iris accounts ticked here for it.
struct GuestAccessSection: View {
    @State private var model: GuestAccessModel
    @State private var nameDraft = ""

    init(heldRoles: @escaping @MainActor () -> Set<String>) {
        _model = State(initialValue: GuestAccessModel(heldRoles: heldRoles))
    }

    private var editable: Bool { model.editState == .editable }

    var body: some View {
        Section(header: Text("Guest access").font(.headline)) {
            if case .disabled(let reason) = model.editState {
                Text(reason).font(.caption).foregroundColor(.orange)
            }
            Text("Let your own agents reach Iris over a local connection. Each guest gets its own token, may steer only the roles you tick, and its own session never holds a credential.")
                .font(.caption).foregroundColor(.secondary)

            Toggle("Accept guests", isOn: Binding(get: { model.providerEnabled },
                                                  set: { on in Task { await model.setProviderEnabled(on) } }))
                .disabled(!editable)
            statusLine
            Toggle("Let guests start their own sessions", isOn: Binding(get: { model.guestSessionsEnabled },
                                                                       set: { on in Task { await model.setGuestSessionsEnabled(on) } }))
                .disabled(!editable)
            if model.guestSessionsEnabled && !model.providerEnabled {
                Text("This does nothing while Accept guests is off.").font(.caption).foregroundColor(.secondary)
            }
            if !model.unmigratedGuests.isEmpty {
                Text("Roles for \(model.unmigratedGuests.joined(separator: ", ")) couldn't be copied from the old store, so they have none until Iris can write its access profiles.")
                    .font(.caption).foregroundColor(.orange)
            }

            if model.tokenStoreUnreadable {
                Text("The guest token store couldn't be read, so guests can't be added or changed. Turn Accept guests off and on to try again.")
                    .font(.caption).foregroundColor(.orange)
            }
            if let issued = model.issued {
                issuedTokenRow(issued)
            }
            ForEach(model.guests) { guest in
                guestRow(guest)
            }
            HStack {
                TextField("New guest name", text: $nameDraft)
                    .disabled(!editable)
                    .onSubmit(add)
                Button("Add guest", action: add)
                    .disabled(!editable || nameDraft.isEmpty)
            }
            if let message = model.message {
                Text(message).font(.caption).foregroundColor(.orange)
            }
        }
        .onAppear { model.reload() }
    }

    @ViewBuilder private var statusLine: some View {
        switch model.status {
        case .off:
            Text(model.providerEnabled ? "Starting…" : "Off: nothing is listening.").font(.caption).foregroundColor(.secondary)
        case .running(let port):
            Text("Listening on 127.0.0.1:\(String(port))").font(.caption.monospaced()).foregroundColor(.secondary)
        case .failed(.keychainLoad(let reason)):
            Text("Not started: the token store couldn't be read (\(reason)).").font(.caption).foregroundColor(.orange)
        case .failed(.bind(let port, let reason)):
            Text("Not started: couldn't listen on 127.0.0.1:\(String(port)) (\(reason)).").font(.caption).foregroundColor(.orange)
        }
    }

    private func issuedTokenRow(_ issued: GuestAccessModel.IssuedToken) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Token for \(issued.clientId). Copy it now: Iris won't show it again.").font(.caption)
            HStack {
                Text(issued.token).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(issued.token, forType: .string)
                }
                Button("Done") { model.dismissIssuedToken() }
            }
        }
    }

    @ViewBuilder private func guestRow(_ guest: GuestAccessModel.Guest) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(guest.clientId).font(.body.monospaced())
                Spacer()
                Button("Reissue token") { model.reissue(guest.clientId) }
                    .disabled(!editable)
                Button("Revoke", role: .destructive) { Task { await model.revoke(guest.clientId) } }
                    .disabled(!editable)
            }
            switch guest.holder {
            case .registry, .none:
                grantControls(guest)
            case .operatorOwned(let profileId, let grant):
                Text("Managed elsewhere: mapped to the \(profileId) profile"
                     + (grant.map { $0.roles.isEmpty ? ", which grants no roles." : ", roles: \($0.roles.sorted().joined(separator: ", "))." }
                        ?? ", which can't be read, so it has no roles."))
                    .font(.caption).foregroundColor(.secondary)
            case .unreadable:
                Text("Its access can't be read, so it has no roles.").font(.caption).foregroundColor(.orange)
            }
        }
    }

    @ViewBuilder private func grantControls(_ guest: GuestAccessModel.Guest) -> some View {
        let grant: ProviderGuestGrants.Grant = if case .registry(let g) = guest.holder { g } else { .init() }
        let roles = model.roleChoices(for: guest)
        if roles.isEmpty {
            Text("No session holds a role yet, so there's nothing to steer.").font(.caption).foregroundColor(.secondary)
        }
        ForEach(roles, id: \.self) { role in
            Toggle("Steer role:\(role)", isOn: Binding(get: { grant.roles.contains(role) },
                                                      set: { model.setRole(role, $0, for: guest.clientId) }))
                .disabled(!editable)
        }
        Toggle("Its roles may use Iris's GitHub account", isOn: Binding(get: { grant.accounts.contains(.irisGitHub) },
                                                                       set: { model.setGitHubAccount($0, for: guest.clientId) }))
            .disabled(!editable || !(model.githubAccountAvailable || grant.accounts.contains(.irisGitHub)))
        if grant.accounts.contains(.irisGitHub) {
            Text("The roles it steers may fetch and read pull requests, checks and issues in the repositories listed under GitHub above, private ones included, and what they read can reach this guest. They may also push to their own agent/<role>/ branches and open draft pull requests from them. Commenting, readying, approving and merging stay off for guests.")
                .font(.caption).foregroundColor(.secondary)
        }
        if !model.githubAccountAvailable {
            Text("Set up Iris's GitHub account above to offer it.").font(.caption).foregroundColor(.secondary)
        }
    }

    private func add() {
        model.addGuest(nameDraft)
        if model.message == nil { nameDraft = "" }
    }
}
