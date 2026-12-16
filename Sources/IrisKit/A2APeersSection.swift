import SwiftUI
import AppKit

/// Settings → Integrations → A2A peers (#1013 part 2): the peers this Iris will verify, each key added, revoked or
/// removed by the owner here and nowhere else (R1), with the last ten changes (R3).
struct A2APeersSection: View {
    var paths: IrisPaths = .default
    /// #1575: where each peer's day's spend is read; nil shows no spend line.
    var spend: GuestSpendLedger?

    @State private var revision = 0
    @State private var adding = false
    @State private var draftPrincipal = ""
    @State private var draftKeyId = ""
    @State private var draftKey = ""
    @State private var error: String?
    @State private var confirming: Confirm?
    /// #1754: the legacy row whose Add New Key… opened the form; its key is replaced, not added beside.
    @State private var replacing: Replacing?

    struct Replacing: Equatable { let principal: String; let keyId: String }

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
                // Replace mode replaces the row it was opened from, so its name and id can't be edited (the minder's #1792 review).
                TextField("Principal", text: $draftPrincipal).disabled(replacing != nil)
                TextField("Key id (defaults to the principal)", text: $draftKeyId).disabled(replacing != nil)
                // Multi-line: an ML-DSA-65 key is about 2,600 characters, often pasted wrapped.
                TextField("Public key (mldsa65:…)", text: $draftKey, axis: .vertical)
                    .lineLimit(3...8)
                    .font(.system(.caption, design: .monospaced))
                HStack {
                    Button(replacing == nil ? "Add Key" : "Replace Key") { add() }.disabled(draftPrincipal.isEmpty || draftKey.isEmpty)
                    Button("Cancel") { adding = false; replacing = nil; error = nil }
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
                    if let legacy = Self.legacyKeyNote(key) {
                        Text(verbatim: legacy).font(.caption).foregroundColor(.orange)
                    } else {
                        Text(verbatim: "\(key.keyId): \(A2APeersSection.grouped(PeerKeyRegistry.fingerprint(ofWire: key.publicKey)))")
                            .font(.system(.caption, design: .monospaced))
                    }
                    Spacer()
                    if Self.legacyKeyNote(key) != nil {
                        // #1754: one step, the principal and key id filled in; the Ed25519 key goes only once the new one is saved.
                        Button("Add New Key…") {
                            draftPrincipal = principal; draftKeyId = key.keyId; draftKey = ""
                            replacing = Replacing(principal: principal, keyId: key.keyId); error = nil; adding = true
                        }
                    }
                    Button("Revoke…") { confirming = .revoke(principal: principal, keyId: key.keyId) }
                }
            }
            accessRows(principal)
            if let spend { A2APeerSpendLine(principal: principal, ledger: spend) }
        }
    }

    /// #931 B2a: what this peer's tasks may use. Unlinked (nothing) until a tool or folder is granted.
    @ViewBuilder
    private func accessRows(_ principal: String) -> some View {
        switch actions.access(principal: principal) {
        case .unlinked:
            Text("Access: none. Its tasks can't run anything until you grant a tool or a folder.").font(.caption).foregroundColor(.secondary)
            accessEditor(principal, grant: A2APeerGrants.Grant())
        case .linked(let grant):
            Text("Access: what its tasks may use.").font(.caption).foregroundColor(.secondary)
            accessEditor(principal, grant: grant)
        case .ownerMapped(let id):
            Text(verbatim: "Access: the profile \(id), changed there.").font(.caption).foregroundColor(.secondary)
        case .unreadable:
            HStack {
                Text("Access: can't be read, so its tasks can't run anything.").font(.caption).foregroundColor(.red)
                Button("Clear Access") { setAccess(principal, A2APeerGrants.Grant()) }
            }
        }
    }

    private func accessEditor(_ principal: String, grant: A2APeerGrants.Grant) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(A2APeerGrants.eligibleTools.sorted(), id: \.self) { tool in
                Toggle(tool, isOn: Binding(get: { grant.tools.contains(tool) }, set: { on in
                    var next = grant
                    if on { next.tools.insert(tool) } else { next.tools.remove(tool) }
                    setAccess(principal, next)
                })).font(.caption)
            }
            ForEach(grant.roots, id: \.self) { root in
                HStack {
                    Text(verbatim: root.path).font(.system(.caption, design: .monospaced))
                    Spacer()
                    Toggle("Read-only", isOn: Binding(get: { root.readOnly }, set: { readOnly in
                        var next = grant
                        next.roots = grant.roots.map { $0 == root ? A2APeerGrants.Root(path: root.path, readOnly: readOnly) : $0 }
                        setAccess(principal, next)
                    })).font(.caption)
                    Button("Remove") {
                        var next = grant
                        next.roots.removeAll { $0 == root }
                        setAccess(principal, next)
                    }
                }
            }
            Button("Add Folder…") { addFolder(principal, grant: grant) }
        }
    }

    private func addFolder(_ principal: String, grant: A2APeerGrants.Grant) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Give Access"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        var next = grant
        // Read-only until the owner says otherwise.
        next.roots.append(A2APeerGrants.Root(path: IrisPaths.canonicalPath(url.path), readOnly: true))
        setAccess(principal, next)
    }

    private func setAccess(_ principal: String, _ grant: A2APeerGrants.Grant) {
        if case .failure(let why) = actions.setAccess(principal: principal, grant) { error = why.message } else { error = nil }
        revision += 1
    }

    private func add() {
        switch Self.save(actions, replacing: replacing, principal: draftPrincipal, keyId: draftKeyId, publicKey: draftKey) {
        case .success:
            error = nil; adding = false; replacing = nil; draftPrincipal = ""; draftKeyId = ""; draftKey = ""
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

    /// The form's save: the legacy row's replace when it was opened from that row and its principal and key id are still
    /// that row's, else the ordinary add, whose refusal of a second key under a key id is unchanged (#1754).
    nonisolated static func save(_ actions: PeerKeyOwnerActions, replacing: Replacing?, principal: String, keyId: String,
                     publicKey: String) -> Result<Void, PeerKeyOwnerActions.Failure> {
        // Replace Key replaces the row the form was opened from, whatever the fields say: never an add beside it.
        if let replacing { return actions.replaceLegacyKey(principal: replacing.principal, keyId: replacing.keyId, publicKey: publicKey) }
        return actions.add(principal: principal, keyId: keyId, publicKey: publicKey)
    }

    nonisolated static func title(_ which: Confirm) -> String {
        switch which {
        case .revoke(let p, let k): "Revoke \(p)'s key \(k)?"
        case .remove(let p): "Remove \(p), all its keys and its access?"
        }
    }

    nonisolated static func describe(_ change: PeerKeyOwnerActions.Change) -> String {
        let when = change.date.formatted(date: .abbreviated, time: .shortened)
        switch change.action {
        case .add: return "\(when): added \(change.principal)'s key \(change.keyId ?? "") (\(grouped(change.fingerprint)))"
        case .revoke: return "\(when): revoked \(change.principal)'s key \(change.keyId ?? "") (\(grouped(change.fingerprint)))"
        case .remove: return "\(when): removed \(change.principal)"
        case .access: return "\(when): \(change.principal) may use \(change.detail ?? "unreadable")"
        }
    }

    /// #1672: a key enrolled before the clean break reads as needing a new key, never as a working one.
    nonisolated static func legacyKeyNote(_ key: RegisteredKey) -> String? {
        guard key.publicKey.hasPrefix(PeerKeyRegistry.legacyKeyPrefix) else { return nil }
        return "\(key.keyId): Ed25519 key, no longer accepted: use Add New Key… to replace it with the peer's ML-DSA-65 key"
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

/// #1575: "Today: X of N tokens." for one peer, read when the row appears. No Inbox item: a peer at its cap is refused
/// with a signed `rejected` that names it, and this is where the owner sees why.
private struct A2APeerSpendLine: View {
    let principal: String
    let ledger: GuestSpendLedger
    @State private var spent: Int?

    var body: some View {
        Text(verbatim: spent.map(A2APeerSpend.todayLine) ?? " ")
            .font(.caption).foregroundColor(.secondary)
            .task(id: principal) {
                _ = await ledger.unreadable()  // re-reads a store that failed before
                spent = await ledger.todayTotal(for: A2APeerSpend.key(principal))
            }
    }
}
