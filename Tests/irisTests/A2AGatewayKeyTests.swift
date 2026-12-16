import Testing
import Foundation
@testable import IrisKit

/// #1761: the gateway's pinned key, an entry of its own in this build's `iris.a2a.signing` Keychain item, never in the
/// peer registry. Every path that writes that item keeps it (the planner's condition for sharing the item).
@Suite("A2A: the gateway's pinned key (#1761)", .timeLimit(.minutes(1)))
struct A2AGatewayKeyTests {
    private func rig() -> (KeychainManager, URL, () -> Void) {
        let keychain = KeychainManager(serviceSuffix: ".test-\(UUID().uuidString)", inMemory: true)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("iris-1761-\(UUID().uuidString)")
        return (keychain, dir.appendingPathComponent("a2a-identity.json"), { try? FileManager.default.removeItem(at: dir) })
    }

    private func signing(_ keychain: KeychainManager, _ marker: URL) -> IrisSigningKeyStore {
        IrisSigningKeyStore(keychain: keychain, marker: marker, principal: "iris-dev", allowEphemeral: true)
    }

    @Test("pinned, read back, described by fingerprint, and removed; a wrapped paste is fine and anything else isn't a key")
    func pinReadRemove() throws {
        let (keychain, _, done) = rig(); defer { done() }
        let store = A2AGatewayKeyStore(keychain: keychain)
        #expect(store.wire() == nil && store.publicKey() == nil)
        #expect(A2AGatewayKeyStore.describe(wire: nil).hasPrefix("No gateway key pinned"))
        let gateway = IrisSigningKey()
        let wrapped = gateway.publicKeyWireString.enumerated().map { $0.offset % 64 == 63 ? "\($0.element)\n" : "\($0.element)" }.joined()
        #expect(store.pin(wrapped) == .success(gateway.publicKeyFingerprint))
        #expect(store.wire() == gateway.publicKeyWireString && store.publicKey() != nil)
        #expect(A2AGatewayKeyStore.describe(wire: store.wire()).contains(A2AIdentitySection.grouped(gateway.publicKeyFingerprint)))
        #expect(store.pin("ed25519:AAAA") == .failure(.badKey) && store.pin("mldsa65:AAAA") == .failure(.badKey))
        #expect(store.wire() == gateway.publicKeyWireString, "a bad paste leaves the pinned key")
        guard case .success = store.unpin() else { Issue.record("unpin failed"); return }
        #expect(store.wire() == nil)
    }

    @Test("never in the peer registry: the peer form refuses the gateway's name, as romar reserves it")
    func peerFormRefusesTheGatewaysName() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("iris-1761-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let actions = PeerKeyOwnerActions(paths: IrisPaths(root: root))
        guard case .failure(.reservedPrincipal) = actions.add(principal: A2AGatewayKeyStore.principal, keyId: nil,
                                                              publicKey: IrisSigningKey().publicKeyWireString) else {
            Issue.record("the gateway's name was accepted as a peer"); return
        }
        #expect(!actions.registry.principals().contains(A2AGatewayKeyStore.principal))
    }

    @Test("a registry file under the gateway's name, hand-placed or from an older build, resolves to no key (dev-2's review)")
    func registryIgnoresTheGatewaysName() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("iris-1761-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = PeerKeyRegistry(paths: IrisPaths(root: root))
        let key = IrisSigningKey()
        for name in [A2AGatewayKeyStore.principal, "clomp"] {
            try FileManager.default.createDirectory(at: registry.directory, withIntermediateDirectories: true)
            try JSONEncoder().encode([RegisteredKey(profile: name, keyId: name, publicKey: key.publicKeyWireString)])
                .write(to: registry.directory.appendingPathComponent("\(name).json"))
        }
        #expect(try registry.resolve(principal: A2AGatewayKeyStore.principal, keyId: nil) == nil)
        #expect(try registry.resolve(principal: "clomp", keyId: nil) != nil, "control: the same file under a peer's name resolves")
    }

    /// The paths that write the signing item, each run with a gateway key pinned beside the seed.
    enum Writer: String, CaseIterable, Sendable {
        case firstMint, laterLoad, ed25519Rekey, rekeyNoteDismissed, restoredLegacyThenMakeNewKey, signingKeyLostThenMakeNewKey
    }

    @Test("every writer of the signing item keeps the pinned gateway key", arguments: Writer.allCases)
    func signingWritersKeepIt(_ writer: Writer) throws {
        let (keychain, marker, done) = rig(); defer { done() }
        let service = KeychainManager.a2aSigningKeyService
        let gateway = IrisSigningKey()
        let store = A2AGatewayKeyStore(keychain: keychain)
        let pin = { _ = store.pin(gateway.publicKeyWireString) }
        switch writer {
        case .firstMint:
            pin()
            _ = try signing(keychain, marker).loadOrCreate()
        case .laterLoad:
            _ = try signing(keychain, marker).loadOrCreate()
            pin()
            _ = try signing(keychain, marker).loadOrCreate()
        case .ed25519Rekey, .rekeyNoteDismissed:
            // A pre-#1672 item, its marker naming the Ed25519 key: the one automatic re-key.
            let seed = Data((0..<32).map { UInt8($0) }).base64EncodedString()
            keychain.replaceSecrets(["seed": seed], service: service)
            try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
            let fingerprint = try #require(IrisSigningKeyStore.legacyFingerprint(seed))
            try Data(#"{"principal":"iris-dev","keyId":"iris-dev","publicKeyFingerprint":"\#(fingerprint)"}"#.utf8).write(to: marker)
            pin()
            _ = try signing(keychain, marker).loadOrCreate()
            #expect(keychain.secrets(service: service)["seed"] == nil, "the re-key ran")
            #expect(signing(keychain, marker).readMarker()?.rekeyedAt != nil, "with #1753's note")
            if writer == .rekeyNoteDismissed {
                signing(keychain, marker).dismissRekeyNote()
                _ = try signing(keychain, marker).loadOrCreate()
            }
        case .restoredLegacyThenMakeNewKey:
            // An Ed25519-only item over a migrated one reads as the key gone missing; Make a New Key recovers.
            _ = try signing(keychain, marker).loadOrCreate()
            keychain.replaceSecrets(["seed": Data((0..<32).map { UInt8($0) }).base64EncodedString()], service: service)
            pin()
            #expect(throws: IrisSigningKeyStore.StoreError.self) { try signing(keychain, marker).loadOrCreate() }
            _ = try signing(keychain, marker).makeNewKey()
        case .signingKeyLostThenMakeNewKey:
            _ = try signing(keychain, marker).loadOrCreate()
            keychain.replaceSecrets([:], service: service)
            pin()
            #expect(throws: IrisSigningKeyStore.StoreError.self) { try signing(keychain, marker).loadOrCreate() }
            _ = try signing(keychain, marker).makeNewKey()
        }
        #expect(store.wire() == gateway.publicKeyWireString, "\(writer): the gateway key is still pinned")
        #expect(try signing(keychain, marker).current() != nil, "\(writer): and the signing key is there")
        #expect(try signing(keychain, marker).current()?.publicKeyWireString != gateway.publicKeyWireString, "two different keys")
    }
}
