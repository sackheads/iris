import Testing
import Foundation
import CryptoKit
@testable import IrisKit

/// #1013 part 1 (K1, K3, K4): this build's own A2A key is made on first need, only where it lasts, and a lost one is
/// never re-made silently.
@Suite("Iris's A2A identity key (#1013 part 1)", .timeLimit(.minutes(1)))
struct A2AIdentityTests {
    private func rig() -> (KeychainManager, URL, () -> Void) {
        let keychain = KeychainManager(serviceSuffix: ".test-\(UUID().uuidString)", inMemory: true)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("iris-1013-\(UUID().uuidString)")
        return (keychain, dir.appendingPathComponent("a2a-identity.json"), { try? FileManager.default.removeItem(at: dir) })
    }

    private func store(_ keychain: KeychainManager, _ marker: URL?, allowEphemeral: Bool = true) -> IrisSigningKeyStore {
        IrisSigningKeyStore(keychain: keychain, marker: marker, principal: "iris-dev", allowEphemeral: allowEphemeral)
    }

    @Test("an in-memory Keychain refuses to mint a key that wouldn't outlive the process")
    func inMemoryRefuses() throws {
        let (keychain, marker, done) = rig(); defer { done() }
        #expect(keychain.usesInMemoryStore, "precondition")
        #expect(throws: IrisSigningKeyStore.StoreError.notPersistent) { try store(keychain, marker, allowEphemeral: false).loadOrCreate() }
        #expect(try store(keychain, marker).current() == nil, "nothing was minted")
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test("the first key writes the marker: principal, keyId and fingerprint, nothing secret")
    func firstMintWritesMarker() throws {
        let (keychain, marker, done) = rig(); defer { done() }
        let key = try store(keychain, marker).loadOrCreate()
        let recorded = try #require(store(keychain, marker).readMarker())
        #expect(recorded == A2AIdentityMarker(principal: "iris-dev", keyId: "iris-dev", publicKeyFingerprint: key.publicKeyFingerprint))
        let text = try String(contentsOf: marker, encoding: .utf8)
        #expect(!text.contains(key.base64Seed), "the seed never leaves the Keychain")
    }

    @Test("a lost key is refused, not re-made; Make a New Key replaces it and records the new one")
    func lostKeyIsNotReminted() throws {
        let (keychain, marker, done) = rig(); defer { done() }
        let old = try store(keychain, marker).loadOrCreate()
        keychain.deleteSecrets(service: KeychainManager.a2aSigningKeyService)
        #expect(throws: IrisSigningKeyStore.StoreError.keyMissing(fingerprint: old.publicKeyFingerprint)) { try store(keychain, marker).loadOrCreate() }
        #expect(try store(keychain, marker).current() == nil, "the refusal minted nothing")

        let fresh = try store(keychain, marker).makeNewKey()
        #expect(fresh.publicKeyWireString != old.publicKeyWireString)
        #expect(store(keychain, marker).readMarker()?.publicKeyFingerprint == fresh.publicKeyFingerprint)
        #expect(try store(keychain, marker).loadOrCreate().publicKeyWireString == fresh.publicKeyWireString)
    }

    @Test("Make a New Key is refused while a key is still there: no rotation")
    func noRotation() throws {
        let (keychain, marker, done) = rig(); defer { done() }
        let key = try store(keychain, marker).loadOrCreate()
        #expect(throws: IrisSigningKeyStore.StoreError.keyPresent) { try store(keychain, marker).makeNewKey() }
        #expect(try store(keychain, marker).loadOrCreate().publicKeyWireString == key.publicKeyWireString)
    }

    @Test("a damaged marker still counts as a past key: no silent re-mint")
    func damagedMarkerCounts() throws {
        let (keychain, marker, done) = rig(); defer { done() }
        try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: marker)
        #expect(throws: IrisSigningKeyStore.StoreError.keyMissing(fingerprint: "unknown")) { try store(keychain, marker).loadOrCreate() }
    }

    @Test("a damaged record beside a working key is rewritten from the key")
    func damagedMarkerBesideKeyIsRewritten() throws {
        let (keychain, marker, done) = rig(); defer { done() }
        let key = try store(keychain, marker).loadOrCreate()
        try Data("not json".utf8).write(to: marker)
        #expect(try store(keychain, marker).loadOrCreate().publicKeyWireString == key.publicKeyWireString)
        #expect(store(keychain, marker).readMarker()?.publicKeyFingerprint == key.publicKeyFingerprint)
    }

    @Test("Make a New Key that can't mint leaves the lost key's record, so a later Show still refuses")
    func refusedNewKeyKeepsTheRecord() throws {
        let (keychain, marker, done) = rig(); defer { done() }
        _ = try store(keychain, marker).loadOrCreate()
        keychain.deleteSecrets(service: KeychainManager.a2aSigningKeyService)
        #expect(throws: IrisSigningKeyStore.StoreError.notPersistent) { try store(keychain, marker, allowEphemeral: false).makeNewKey() }
        #expect(FileManager.default.fileExists(atPath: marker.path), "the record of the lost key stands")
        guard case .failure(.keyMissing) = Result(catching: { try store(keychain, marker).loadOrCreate() })
                .mapError({ $0 as! IrisSigningKeyStore.StoreError }) else { Issue.record("still refused"); return }
    }

    @Test("a key from before the marker existed keeps working, and is recorded")
    func existingKeyBackfillsMarker() throws {
        let (keychain, marker, done) = rig(); defer { done() }
        let key = try store(keychain, nil).loadOrCreate()
        #expect(try store(keychain, marker).loadOrCreate().publicKeyWireString == key.publicKeyWireString)
        #expect(store(keychain, marker).readMarker()?.publicKeyFingerprint == key.publicKeyFingerprint)
    }

    // MARK: #1672: the one automatic re-key from Ed25519

    /// An item as a pre-#1672 build left it: the Ed25519 seed under "seed", and the marker recording its fingerprint.
    @Test("a damaged marker beside an Ed25519-only item is a past key gone missing, not a re-key (dev-2's #1752 review)")
    func damagedMarkerWithLegacyOnlyIsMissing() throws {
        let (keychain, marker, done) = rig(); defer { done() }
        keychain.replaceSecrets(["seed": Data((0..<32).map { UInt8($0) }).base64EncodedString()], service: KeychainManager.a2aSigningKeyService)
        try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: marker)
        #expect(throws: IrisSigningKeyStore.StoreError.keyMissing(fingerprint: "unknown")) { try store(keychain, marker).loadOrCreate() }
        #expect(keychain.secrets(service: KeychainManager.a2aSigningKeyService)["mldsa65Seed"] == nil, "nothing minted")
        #expect(keychain.secrets(service: KeychainManager.a2aSigningKeyService)["seed"] != nil, "the old seed is kept")
    }

    private func legacyItem(_ keychain: KeychainManager, _ marker: URL) throws -> Data {
        let seed = Data((0..<32).map { UInt8($0) })
        keychain.replaceSecrets(["seed": seed.base64EncodedString()], service: KeychainManager.a2aSigningKeyService)
        try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fingerprint = try #require(IrisSigningKeyStore.legacyFingerprint(seed.base64EncodedString()))
        try Data(#"{"principal":"iris-dev","keyId":"iris-dev","publicKeyFingerprint":"\#(fingerprint)"}"#.utf8).write(to: marker)
        return seed
    }

    @Test("the Ed25519 fingerprint is the one a pre-#1672 build recorded: the SHA-256 of the raw public key")
    func legacyFingerprintMatchesTheOldBuilds() throws {
        let key = Curve25519.Signing.PrivateKey()
        let expected = SHA256.hash(data: key.publicKey.rawRepresentation).map { String(format: "%02x", $0) }.joined()
        #expect(IrisSigningKeyStore.legacyFingerprint(key.rawRepresentation.base64EncodedString()) == expected)
        #expect(IrisSigningKeyStore.legacyFingerprint("not a seed") == nil)
    }

    @Test("an Ed25519-only item restored over a migrated one is the ML-DSA-65 key gone missing, never a silent new key; Make a New Key recovers (dev-1's #1752 review)")
    func restoredLegacyItemIsAMissingKey() throws {
        let (keychain, marker, done) = rig(); defer { done() }
        _ = try legacyItem(keychain, marker)
        let migrated = try store(keychain, marker).loadOrCreate()
        // A Keychain restore brings back the item as the old build left it.
        keychain.replaceSecrets(["seed": Data((0..<32).map { UInt8($0) }).base64EncodedString()], service: KeychainManager.a2aSigningKeyService)

        #expect(throws: IrisSigningKeyStore.StoreError.keyMissing(fingerprint: migrated.publicKeyFingerprint)) {
            try store(keychain, marker).loadOrCreate()
        }
        #expect(keychain.secrets(service: KeychainManager.a2aSigningKeyService)["mldsa65Seed"] == nil, "nothing minted")
        #expect(store(keychain, marker).readMarker()?.publicKeyFingerprint == migrated.publicKeyFingerprint, "the marker still names the lost key")
        guard case .missing(let shown) = A2AIdentitySection.shown(marker: { store(keychain, marker).readMarker() }, { try store(keychain, marker).loadOrCreate() })
        else { Issue.record("Settings doesn't say the key is missing"); return }
        #expect(shown == migrated.publicKeyFingerprint)

        // The recovery Settings offers: Make a New Key, which the Ed25519 seed doesn't block.
        let fresh = try store(keychain, marker).makeNewKey()
        #expect(fresh.publicKeyWireString != migrated.publicKeyWireString)
        #expect(store(keychain, marker).readMarker()?.publicKeyFingerprint == fresh.publicKeyFingerprint)
        #expect(Set(keychain.secrets(service: KeychainManager.a2aSigningKeyService).keys) == ["mldsa65Seed"])
    }

    @Test("an Ed25519-only item is re-keyed once: the old seed goes, an ML-DSA-65 key is minted and recorded, never both")
    func ed25519ItemIsRekeyed() throws {
        let (keychain, marker, done) = rig(); defer { done() }
        _ = try legacyItem(keychain, marker)
        #expect(try store(keychain, marker).current() == nil, "the Ed25519 seed is no key")

        let key = try store(keychain, marker).loadOrCreate()
        #expect(key.publicKeyWireString.hasPrefix("mldsa65:"))
        let secrets = keychain.secrets(service: KeychainManager.a2aSigningKeyService)
        #expect(secrets["seed"] == nil, "the Ed25519 seed is removed")
        #expect(secrets["mldsa65Seed"] == key.base64Seed)
        #expect(Set(secrets.keys) == ["mldsa65Seed"], "never both")
        var recorded = store(keychain, marker).readMarker()
        #expect(recorded?.rekeyedAt != nil, "the re-key's date, for Settings' note (#1753)")
        recorded?.rekeyedAt = nil
        #expect(recorded == A2AIdentityMarker(principal: "iris-dev", keyId: "iris-dev", publicKeyFingerprint: key.publicKeyFingerprint))

        // Stable from then on: the same key on every later load, and no further re-key.
        #expect(try store(keychain, marker).loadOrCreate().publicKeyWireString == key.publicKeyWireString)
        #expect(try store(keychain, marker).current()?.publicKeyWireString == key.publicKeyWireString)
        #expect(keychain.secrets(service: KeychainManager.a2aSigningKeyService) == secrets)
    }

    @Test("an Ed25519 seed is never read as an ML-DSA-65 seed, though both are 32 bytes")
    func ed25519SeedIsNotAnMLDSASeed() throws {
        let (keychain, marker, done) = rig(); defer { done() }
        let seed = try legacyItem(keychain, marker)
        let wouldBe = try #require(IrisSigningKey(base64Seed: seed.base64EncodedString()))
        let key = try store(keychain, marker).loadOrCreate()
        #expect(key.publicKeyWireString != wouldBe.publicKeyWireString, "a new key, not the old seed rebuilt as ML-DSA")
        #expect(key.base64Seed != seed.base64EncodedString())
    }

    @Test("a stray Ed25519 seed beside an ML-DSA-65 one is removed and the ML-DSA key kept")
    func strayLegacySeedIsRemoved() throws {
        let (keychain, marker, done) = rig(); defer { done() }
        let key = try store(keychain, marker).loadOrCreate()
        keychain.updateSecrets(service: KeychainManager.a2aSigningKeyService) { $0["seed"] = Data(count: 32).base64EncodedString() }
        #expect(try store(keychain, marker).loadOrCreate().publicKeyWireString == key.publicKeyWireString)
        #expect(Set(keychain.secrets(service: KeychainManager.a2aSigningKeyService).keys) == ["mldsa65Seed"])
        #expect(store(keychain, marker).readMarker()?.publicKeyFingerprint == key.publicKeyFingerprint)
    }

    @Test("an older build's Make New Key, after a return to it and back, is an unfinished re-key: its seed goes and the marker names the key in use (dev-1's #1752 review)")
    func olderBuildsNewKeyIsAnUnfinishedRekey() throws {
        let (keychain, marker, done) = rig(); defer { done() }
        let key = try store(keychain, marker).loadOrCreate()
        // The older build found no "seed", made one with Make New Key, and recorded its own fingerprint.
        keychain.updateSecrets(service: KeychainManager.a2aSigningKeyService) { $0["seed"] = Data(count: 32).base64EncodedString() }
        try Data(#"{"principal":"iris-dev","keyId":"iris-dev","publicKeyFingerprint":"\#(String(repeating: "ed", count: 32))"}"#.utf8)
            .write(to: marker)
        #expect(try store(keychain, marker).loadOrCreate().publicKeyWireString == key.publicKeyWireString)
        #expect(store(keychain, marker).readMarker()?.publicKeyFingerprint == key.publicKeyFingerprint)
        #expect(Set(keychain.secrets(service: KeychainManager.a2aSigningKeyService).keys) == ["mldsa65Seed"])
    }

    @Test("a re-key whose marker write fails keeps the Ed25519 seed, and the next load finishes it: the marker names the new key, never the old one (dev-2's #1752 review)")
    func rekeyWithAFailedMarkerWriteFinishesNextTime() throws {
        let (keychain, marker, done) = rig(); defer { done() }
        _ = try legacyItem(keychain, marker)
        // The marker's folder is a file for the first load, so its write fails.
        let folder = marker.deletingLastPathComponent()
        let saved = folder.deletingLastPathComponent().appendingPathComponent("saved-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: saved) }
        try FileManager.default.moveItem(at: folder, to: saved)
        try Data().write(to: folder)
        #expect(throws: (any Error).self) { try store(keychain, marker).loadOrCreate() }
        let mid = keychain.secrets(service: KeychainManager.a2aSigningKeyService)
        #expect(mid["seed"] != nil && mid["mldsa65Seed"] != nil, "the old seed stays until the marker names the new key")

        try FileManager.default.removeItem(at: folder)
        try FileManager.default.moveItem(at: saved, to: folder)
        let key = try store(keychain, marker).loadOrCreate()
        #expect(key.base64Seed == mid["mldsa65Seed"], "the key minted the first time, not another")
        #expect(store(keychain, marker).readMarker()?.publicKeyFingerprint == key.publicKeyFingerprint)
        #expect(Set(keychain.secrets(service: KeychainManager.a2aSigningKeyService).keys) == ["mldsa65Seed"])
        let notes = A2AIdentitySection.notes(marker: store(keychain, marker).readMarker(), fingerprint: key.publicKeyFingerprint, principal: "iris-dev")
        #expect(notes.count == 1 && notes[0].hasPrefix(A2AIdentitySection.rekeyNotePrefix),
                "Settings shows the re-key note (#1753), not a replaced-key one: \(notes)")
    }

    // MARK: #1753: the re-key's one-time note

    @Test("#1753: a re-key records its date, and Settings says so once: the note goes on Copy Public Key or after 14 days")
    func rekeyNoteShowsOnce() throws {
        let (keychain, marker, done) = rig(); defer { done() }
        _ = try legacyItem(keychain, marker)
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        var s = store(keychain, marker)
        s.now = { at }
        let key = try s.loadOrCreate()
        #expect(s.readMarker()?.rekeyedAt == at)
        let notes = A2AIdentitySection.notes(marker: s.readMarker(), fingerprint: key.publicKeyFingerprint, principal: "iris-dev", now: at)
        #expect(notes == ["\(A2AIdentitySection.rekeyNotePrefix) on \(at.formatted(date: .long, time: .omitted)). Peers that pinned the old Ed25519 key need this one: Copy Public Key and send it."])
        // A later load keeps the date: it isn't a second re-key.
        #expect(try store(keychain, marker).loadOrCreate().publicKeyWireString == key.publicKeyWireString)
        #expect(s.readMarker()?.rekeyedAt == at)
        // 14 days on, it's gone by itself.
        #expect(A2AIdentitySection.notes(marker: s.readMarker(), fingerprint: key.publicKeyFingerprint, principal: "iris-dev",
                                         now: at.addingTimeInterval(14 * 24 * 60 * 60)).isEmpty)
        // Copy Public Key ends it, and leaves the rest of the record as it was.
        s.dismissRekeyNote()
        #expect(s.readMarker() == A2AIdentityMarker(principal: "iris-dev", keyId: "iris-dev", publicKeyFingerprint: key.publicKeyFingerprint))
        #expect(A2AIdentitySection.notes(marker: s.readMarker(), fingerprint: key.publicKeyFingerprint, principal: "iris-dev", now: at).isEmpty)
    }

    @Test("#1753: a first key, or one that never replaced an Ed25519 key, has no re-key note")
    func noRekeyNoNote() throws {
        let (keychain, marker, done) = rig(); defer { done() }
        let key = try store(keychain, marker).loadOrCreate()
        #expect(store(keychain, marker).readMarker()?.rekeyedAt == nil)
        #expect(A2AIdentitySection.notes(marker: store(keychain, marker).readMarker(), fingerprint: key.publicKeyFingerprint, principal: "iris-dev").isEmpty)
        // A record naming another key never carries this key's note.
        let other = A2AIdentityMarker(principal: "iris-dev", keyId: "iris-dev", publicKeyFingerprint: "ab", rekeyedAt: Date())
        #expect(A2AIdentitySection.rekeyNote(other, fingerprint: key.publicKeyFingerprint, now: Date()) == nil)
    }

    @Test("#1753: Make a New Key never shows the re-key note, with or without an Ed25519 seed left in the item: the person asked for that key",
          arguments: [false, true])
    func makeNewKeyHasNoRekeyNote(legacySeedLeft: Bool) throws {
        let (keychain, marker, done) = rig(); defer { done() }
        if legacySeedLeft {
            // An Ed25519-only item restored over a migrated one: the ML-DSA-65 key reads as missing.
            _ = try legacyItem(keychain, marker)
            _ = try store(keychain, marker).loadOrCreate()
            keychain.replaceSecrets(["seed": Data((0..<32).map { UInt8($0) }).base64EncodedString()], service: KeychainManager.a2aSigningKeyService)
            try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(#"{"principal":"iris-dev","keyId":"iris-dev","publicKeyFingerprint":"ab"}"#.utf8).write(to: marker)
        } else {
            // A key that went missing with nothing left behind.
            _ = try store(keychain, marker).loadOrCreate()
            keychain.replaceSecrets([:], service: KeychainManager.a2aSigningKeyService)
        }
        #expect(throws: IrisSigningKeyStore.StoreError.self) { try store(keychain, marker).loadOrCreate() }
        let fresh = try store(keychain, marker).makeNewKey()
        #expect(store(keychain, marker).readMarker()?.rekeyedAt == nil)
        #expect(A2AIdentitySection.notes(marker: store(keychain, marker).readMarker(), fingerprint: fresh.publicKeyFingerprint, principal: "iris-dev").isEmpty)
    }

    @Test("#1753: a marker written before the re-key date existed still decodes (Invariant 1), and a bad date is no note, not a damaged record")
    func markerWithoutDateDecodes() throws {
        let old = try JSONDecoder().decode(A2AIdentityMarker.self, from: Data(#"{"principal":"iris","keyId":"iris","publicKeyFingerprint":"ab"}"#.utf8))
        #expect(old == A2AIdentityMarker(principal: "iris", keyId: "iris", publicKeyFingerprint: "ab"))
        let bad = try JSONDecoder().decode(A2AIdentityMarker.self, from: Data(#"{"principal":"iris","keyId":"iris","publicKeyFingerprint":"ab","rekeyedAt":"soon"}"#.utf8))
        #expect(bad.publicKeyFingerprint == "ab" && bad.rekeyedAt == nil)
    }

    @Test("the re-key still refuses where a mint would: blocked writes, an in-memory Keychain")
    func rekeyRefusesWhereAMintWould() throws {
        let (keychain, marker, done) = rig(); defer { done() }
        _ = try legacyItem(keychain, marker)
        #expect(throws: IrisSigningKeyStore.StoreError.notPersistent) { try store(keychain, marker, allowEphemeral: false).loadOrCreate() }
        #expect(keychain.secrets(service: KeychainManager.a2aSigningKeyService)["seed"] != nil, "nothing changed")
        keychain.blockWrites()
        #expect(throws: IrisSigningKeyStore.StoreError.writesBlocked) { try store(keychain, marker).loadOrCreate() }
        #expect(keychain.secrets(service: KeychainManager.a2aSigningKeyService)["seed"] != nil, "nothing changed")
    }

    @Test("Settings shows the ends of the 2.6 KB key, and Copy keeps the whole of it")
    func sectionAbbreviatesTheKey() throws {
        let (keychain, marker, done) = rig(); defer { done() }
        let key = try store(keychain, marker).loadOrCreate()
        let wire = key.publicKeyWireString
        let shown = A2AIdentitySection.abbreviated(wire)
        #expect(shown.hasPrefix("mldsa65:") && shown.hasSuffix(String(wire.suffix(8))) && shown.count < 40)
        guard case .key(let copied, _, _) = A2AIdentitySection.shown({ key }) else { Issue.record("a loaded key shows"); return }
        #expect(copied == wire, "the Copy button's string is the full key")
    }

    /// dev-2's #1491 notes: a replaced Keychain item and a changed principal are said, not refused.
    @Test("Settings notes a key that isn't the recorded one, and a principal changed since peers pinned it")
    func sectionNotes() throws {
        let (keychain, marker, done) = rig(); defer { done() }
        let key = try store(keychain, marker).loadOrCreate()
        let recorded = try #require(store(keychain, marker).readMarker())
        #expect(A2AIdentitySection.notes(marker: recorded, fingerprint: key.publicKeyFingerprint, principal: "iris-dev").isEmpty)
        let other = A2AIdentitySection.notes(marker: recorded, fingerprint: String(repeating: "f", count: 64), principal: "iris-dev")
        #expect(other.count == 1 && other[0].contains("isn't the one this Iris recorded"))
        let renamed = A2AIdentitySection.notes(marker: recorded, fingerprint: key.publicKeyFingerprint, principal: "home-iris")
        #expect(renamed.count == 1 && renamed[0].contains("under iris-dev"))
        guard case .key(_, _, let notes) = A2AIdentitySection.shown(marker: { recorded }, principal: "home-iris", { key }) else {
            Issue.record("a loaded key shows"); return
        }
        #expect(notes == renamed)
    }

    /// dev-2's #1491 blocking finding: the public initializer is the home's store, never a marker-less one.
    @Test("the public initializer keeps the home's marker, so it can't re-mint a lost key either")
    func publicInitKeepsTheMarker() throws {
        let keychain = KeychainManager(serviceSuffix: ".test-\(UUID().uuidString)", inMemory: true)
        let store = IrisSigningKeyStore(keychain: keychain)
        #expect(throws: IrisSigningKeyStore.StoreError.notPersistent) { try store.loadOrCreate() }
        let source = try String(contentsOf: PerfPaths.repoRoot().appendingPathComponent("Sources/IrisKit/A2A/Crypto/IrisSigningKey.swift"),
                                encoding: .utf8)
        #expect(!source.contains("marker: nil"), "no store in the sources is built without the marker")
    }

    @Test("each build signs as its own principal by default")
    func defaultPrincipals() {
        #expect(A2AIdentity.defaultPrincipal(.release) == "iris")
        #expect(A2AIdentity.defaultPrincipal(.dev) == "iris-dev")
    }

    @Test("a principal that isn't a valid name isn't saved")
    func principalIsValidated() {
        let suite = "iris-1013-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            IrisDefaults.removeSuiteFile(named: suite, in: IrisDefaults.preferencesDirectory)
        }
        let config = ConfigManager(store: defaults)
        #expect(config.a2aPrincipal == A2AIdentity.defaultPrincipal())
        config.a2aPrincipal = "home-iris"
        config.a2aPrincipal = "Not A Name"
        #expect(config.a2aPrincipal == "home-iris", "the invalid one was put back")
        #expect(ConfigManager(store: defaults).a2aPrincipal == "home-iris", "and never saved")
    }

    @Test("Settings shows a lost key as missing, and an in-memory Keychain as unable to hold one")
    func sectionStates() throws {
        #expect(A2AIdentitySection.shown { throw IrisSigningKeyStore.StoreError.keyMissing(fingerprint: "0123456789abcdef00") }
                == .missing(fingerprint: "0123456789abcdef00"))
        guard case .failed = A2AIdentitySection.shown({ throw IrisSigningKeyStore.StoreError.notPersistent }) else {
            Issue.record("notPersistent must read as a failure"); return
        }
        #expect(A2AIdentitySection.grouped("0123456789abcdef00") == "0123 4567 89ab cdef")
        #expect(A2AIdentitySection.grouped("unknown") == "unknown", "a damaged record's fingerprint isn't split up")
        #expect(A2AIdentitySection.missingText("0123456789abcdef").contains("nothing is signed"))
    }
}
