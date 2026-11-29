import SwiftUI

/// Settings → Integrations → A2A peers (#1013 part 2): the peers this Iris will verify, each key added, revoked or
/// removed by the owner here and nowhere else (R1), with the last ten changes (R3).
struct A2APeersSection: View {
    var paths: IrisPaths = .default

    @State private var revision = 0
    @State private var adding = false
    @State private var draftPrincipal = ""
    @State private var draftKeyId = ""
    @State private var draftKey = ""
    @State private var error: String?
    @State private var confirming: Confirm?

    enum Confirm: Identifiable, Equatable {
        case revoke(principal: String, keyId: String)
        case remove(principal: String)
        var id: String {
            switch self {
            case .revoke(let p, let k): "revoke-\(p)-\(k)"
            case .remove(let p): "remove-\(p)"
            }
        }
    }

    private var actions: PeerKeyOwnerActions { PeerKeyOwnerActions(paths: paths) }

    var body: some View {
        let _ = revision
        let registry = actions.registry
        Section(header: Text("A2A peers").font(.headline)) {
            Text("The peers whose signed messages this Iris accepts, each by the public key it gave you. A revoked key is refused from the next message on.")
                .font(.caption).foregroundColor(.secondary)
            let principals = registry.principals()
            if principals.isEmpty { Text("No peers yet.").foregroundColor(.secondary) }
            ForEach(principals, id: \.self) { principal in
                peerRow(principal, keys: (try? registry.list(profile: principal)) ?? [])
            }
            if adding {
                TextField("Principal", text: $draftPrincipal)
                TextField("Key id (defaults to the principal)", text: $draftKeyId)
                TextField("Public key (ed25519:…)", text: $draftKey)
                HStack {
                    Button("Add Key") { add() }.disabled(draftPrincipal.isEmpty || draftKey.isEmpty)
                    Button("Cancel") { adding = false; error = nil }
                }
            } else {
                Button("Add Peer Key…") { adding = true }
            }
            if let error { Text(verbatim: error).font(.caption).foregroundColor(.red) }
            let changes = actions.recentChanges()
            if !changes.isEmpty {
                Text("Recent changes").font(.subheadline)
                ForEach(Array(changes.enumerated()), id: \.offset) { _, change in
                    Text(verbatim: Self.describe(change)).font(.caption).foregroundColor(.secondary)
                }
            }
        }
        .confirmationDialog(confirming.map(Self.title) ?? "", isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                            presenting: confirming) { which in
            Button(which.isRemove ? "Remove Peer" : "Revoke Key", role: .destructive) { apply(which) }
        } message: { _ in
            Text("Messages signed with it are refused from the next one on. Adding it back takes the peer's key again.")
        }
    }

    private func peerRow(_ principal: String, keys: [RegisteredKey]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(verbatim: principal).font(.body.weight(.medium))
                Spacer()
                Button("Remove Peer…") { confirming = .remove(principal: principal) }
            }
            ForEach(keys, id: \.keyId) { key in
                HStack {
                    Text(verbatim: "\(key.keyId): \(A2APeersSection.grouped(PeerKeyRegistry.fingerprint(ofWire: key.publicKey)))")
                        .font(.system(.caption, design: .monospaced))
                    Spacer()
                    Button("Revoke…") { confirming = .revoke(principal: principal, keyId: key.keyId) }
                }
            }
        }
    }

    private func add() {
        switch actions.add(principal: draftPrincipal, keyId: draftKeyId, publicKey: draftKey) {
        case .success:
            error = nil; adding = false; draftPrincipal = ""; draftKeyId = ""; draftKey = ""
        case .failure(let why):
            error = why.message
        }
        revision += 1
    }

    private func apply(_ which: Confirm) {
        let result: Result<Void, PeerKeyOwnerActions.Failure>
        switch which {
        case .revoke(let p, let k): result = actions.revoke(principal: p, keyId: k)
        case .remove(let p): result = actions.remove(principal: p)
        }
        if case .failure(let why) = result { error = why.message } else { error = nil }
        confirming = nil
        revision += 1
    }

    nonisolated static func title(_ which: Confirm) -> String {
        switch which {
        case .revoke(let p, let k): "Revoke \(p)'s key \(k)?"
        case .remove(let p): "Remove \(p) and all its keys?"
        }
    }

    nonisolated static func describe(_ change: PeerKeyOwnerActions.Change) -> String {
        let when = change.date.formatted(date: .abbreviated, time: .shortened)
        switch change.action {
        case .add: return "\(when): added \(change.principal)'s key \(change.keyId ?? "") (\(grouped(change.fingerprint)))"
        case .revoke: return "\(when): revoked \(change.principal)'s key \(change.keyId ?? "") (\(grouped(change.fingerprint)))"
        case .remove: return "\(when): removed \(change.principal)"
        }
    }

    /// The first 16 hex digits in groups of four; anything else as it is.
    nonisolated static func grouped(_ fingerprint: String?) -> String {
        guard let fingerprint, !fingerprint.isEmpty, fingerprint.allSatisfy(\.isHexDigit) else { return fingerprint ?? "unreadable" }
        return stride(from: 0, to: min(16, fingerprint.count), by: 4).map { i in
            let start = fingerprint.index(fingerprint.startIndex, offsetBy: i)
            return String(fingerprint[start..<fingerprint.index(start, offsetBy: min(4, fingerprint.count - i))])
        }.joined(separator: " ")
    }
}

extension A2APeersSection.Confirm {
    var isRemove: Bool { if case .remove = self { true } else { false } }
}
