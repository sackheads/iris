import SwiftUI
import AppKit

/// Settings → Integrations → A2A peer key (#1013 part 1): the principal this build signs as, and its public key to copy
/// to each peer by hand (K2: out of band, never served by the gateway or an agent card). The key is made the first time
/// it's shown (K1), and a lost one is replaced only when the person asks (K4).
struct A2AIdentitySection: View {
    @Bindable var config: ConfigManager
    var paths: IrisPaths = .default

    enum Shown: Equatable {
        case hidden
        case key(wire: String, fingerprint: String, notes: [String])
        case missing(fingerprint: String)
        case failed(String)
    }

    @State private var shown: Shown = .hidden
    @State private var confirmingNewKey = false
    @State private var principalDraft = ""

    private var store: IrisSigningKeyStore { .app(config: config, paths: paths) }

    var body: some View {
        Section(header: Text("A2A peer key").font(.headline)) {
            Text("Peers verify what this Iris sends with this key. Copy it to each peer yourself; Iris never publishes it. A dev build has its own key and principal.")
                .font(.caption).foregroundColor(.secondary)
            TextField("Principal", text: $principalDraft)
                // Return only (dev-3's #1671 review): a principal is what every peer pinned, so a half-typed one is never
                // saved by leaving the field. The note below says it isn't saved yet.
                .onSubmit { commitPrincipal() }
                .help("The name this Iris signs as, and its key id: lowercase letters, digits and single dashes, at most 32, not ending in a dash.")
            if Self.committablePrincipal(principalDraft) == nil {
                Text("Lowercase letters, digits and single dashes, at most 32 characters, not ending in a dash. Still signing as \(config.a2aPrincipal).")
                    .font(.caption).foregroundColor(.orange)
            } else if let name = Self.committablePrincipal(principalDraft), name != config.a2aPrincipal {
                Text(verbatim: UnsavedDraft.principalNote(name, saved: config.a2aPrincipal)).font(.caption).foregroundColor(.orange)
            }
            switch shown {
            case .hidden:
                Button("Show This Iris's Peer Key") { show() }
            case .key(let wire, let fingerprint, let notes):
                LabeledContent("Key id", value: config.a2aPrincipal)
                // The whole key is about 2,600 characters: show its ends, and Copy takes all of it.
                Text(verbatim: Self.abbreviated(wire)).font(.system(.caption, design: .monospaced))
                Text(verbatim: "Fingerprint \(Self.grouped(fingerprint))").font(.caption).foregroundColor(.secondary)
                ForEach(notes, id: \.self) { Text(verbatim: $0).font(.caption).foregroundColor(.orange) }
                Button("Copy Public Key") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(wire, forType: .string)
                    // Copied to send on: the re-key note has done its job (#1753).
                    if notes.contains(where: { $0.hasPrefix(Self.rekeyNotePrefix) }) {
                        store.dismissRekeyNote()
                        show()
                    }
                }
            case .missing(let fingerprint):
                Text(verbatim: Self.missingText(fingerprint)).font(.caption).foregroundColor(.orange)
                Button("Make a New Key…") { confirmingNewKey = true }
            case .failed(let why):
                Text(verbatim: why).font(.caption).foregroundColor(.red)
                Button("Try Again") { show() }
            }
        }
        .onAppear { principalDraft = config.a2aPrincipal }
        .confirmationDialog("Make a new peer key?", isPresented: $confirmingNewKey) {
            Button("Make a New Key", role: .destructive) { makeNew() }
        } message: {
            Text("Every peer that pinned the old key must pin the new one before it accepts anything this Iris sends.")
        }
    }

    private func commitPrincipal() {
        guard let name = Self.committablePrincipal(principalDraft) else { return }
        principalDraft = name
        config.a2aPrincipal = name
    }

    /// The draft as a principal, trimmed of the spaces and line break a copied name brings with it (the minder's #1671
    /// pass), or nil when it isn't one.
    nonisolated static func committablePrincipal(_ draft: String) -> String? {
        let name = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        return A2AIdentity.isValidPrincipal(name) ? name : nil
    }

    private func show() { shown = Self.shown(marker: { store.readMarker() }, principal: config.a2aPrincipal) { try store.loadOrCreate() } }
    private func makeNew() { shown = Self.shown(marker: { store.readMarker() }, principal: config.a2aPrincipal) { try store.makeNewKey() } }

    /// What the section shows for a store call's outcome; static so a test reads it without a view. `marker` is read
    /// after the load, which records a first key.
    nonisolated static func shown(marker: () -> A2AIdentityMarker? = { nil }, principal: String = "",
                                  _ load: () throws -> IrisSigningKey) -> Shown {
        do {
            let key = try load()
            return .key(wire: key.publicKeyWireString, fingerprint: key.publicKeyFingerprint,
                        notes: notes(marker: marker(), fingerprint: key.publicKeyFingerprint, principal: principal))
        } catch IrisSigningKeyStore.StoreError.keyMissing(let fingerprint) {
            return .missing(fingerprint: fingerprint)
        } catch IrisSigningKeyStore.StoreError.notPersistent {
            return .failed("This Iris keeps its secrets in memory only (a headless or measurement run), so it can't hold a lasting key.")
        } catch {
            return .failed("The key couldn't be read from the Keychain: \(error.localizedDescription)")
        }
    }

    /// dev-2's #1491 notes: the key no longer matching what was recorded (its Keychain item was replaced from outside),
    /// and a principal changed since peers pinned it. Both say so; neither refuses.
    nonisolated static func notes(marker: A2AIdentityMarker?, fingerprint: String, principal: String, now: Date = Date()) -> [String] {
        guard let marker else { return [] }
        var notes: [String] = []
        if let note = rekeyNote(marker, fingerprint: fingerprint, now: now) { notes.append(note) }
        if marker.publicKeyFingerprint != fingerprint {
            notes.append("This key isn't the one this Iris recorded (fingerprint \(grouped(marker.publicKeyFingerprint))): its Keychain item was replaced. Peers that pinned the recorded key won't accept it.")
        }
        if !marker.principal.isEmpty, marker.principal != principal {
            notes.append("Peers pinned this key under \(marker.principal). Signing as \(principal) means each of them registers it again under that name.")
        }
        return notes
    }

    nonisolated static let rekeyNotePrefix = "This Iris's peer key was replaced with an ML-DSA-65 key"
    /// How long the re-key note shows if the key is never copied.
    nonisolated static let rekeyNoteDays = 14

    /// #1753: the one-time note after this build replaced its Ed25519 key, until Copy Public Key or 14 days.
    nonisolated static func rekeyNote(_ marker: A2AIdentityMarker, fingerprint: String, now: Date) -> String? {
        guard let at = marker.rekeyedAt, marker.publicKeyFingerprint == fingerprint,
              now.timeIntervalSince(at) < Double(rekeyNoteDays) * 24 * 60 * 60 else { return nil }
        return "\(rekeyNotePrefix) on \(at.formatted(date: .long, time: .omitted)). Peers that pinned the old Ed25519 key need this one: Copy Public Key and send it."
    }

    nonisolated static func missingText(_ fingerprint: String) -> String {
        "This Iris's peer key is missing from the Keychain (peers pinned the key with fingerprint \(grouped(fingerprint))). Until you make a new one, nothing is signed."
    }

    /// The wire key's first 24 and last 8 characters, enough to tell it's the `mldsa65:` key the fingerprint names.
    nonisolated static func abbreviated(_ wire: String) -> String {
        guard wire.count > 40 else { return wire }
        return "\(wire.prefix(24))…\(wire.suffix(8))"
    }

    /// The fingerprint's first 16 hex digits in groups of four, enough to compare by eye; anything else (a damaged
    /// record's "unknown") as it is.
    nonisolated static func grouped(_ fingerprint: String) -> String {
        guard !fingerprint.isEmpty, fingerprint.allSatisfy(\.isHexDigit) else { return fingerprint }
        return stride(from: 0, to: min(16, fingerprint.count), by: 4).map { i in
            let start = fingerprint.index(fingerprint.startIndex, offsetBy: i)
            return String(fingerprint[start..<fingerprint.index(start, offsetBy: min(4, fingerprint.count - i))])
        }.joined(separator: " ")
    }
}
