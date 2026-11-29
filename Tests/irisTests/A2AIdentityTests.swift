import Testing
import Foundation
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

    @Test("a key from before the marker existed keeps working, and is recorded")
    func existingKeyBackfillsMarker() throws {
        let (keychain, marker, done) = rig(); defer { done() }
        let key = try store(keychain, nil).loadOrCreate()
        #expect(try store(keychain, marker).loadOrCreate().publicKeyWireString == key.publicKeyWireString)
        #expect(store(keychain, marker).readMarker()?.publicKeyFingerprint == key.publicKeyFingerprint)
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
        #expect(A2AIdentitySection.missingText("0123456789abcdef").contains("nothing is signed"))
    }
}
