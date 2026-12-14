import Foundation
import CryptoKit

/// Iris's own ML-DSA-65 identity for agent-to-agent message signing (#974 H4 Task 1, #1672). One keypair
/// per build identity: `KeychainManager`'s dev/release service suffix keeps the dev build's key
/// separate from the release build's, so a peer enrolls the right one and a dev build can never
/// sign as the release identity.
public struct IrisSigningKey: Sendable {
    private let privateKey: MLDSA65.PrivateKey

    /// A fresh random keypair. Only `IrisSigningKeyStore` should call this — everyone else loads
    /// the persisted key so the signing identity is stable across relaunches.
    init() {
        // CryptoKit throws here only if the system RNG fails, which no caller could recover from.
        guard let key = try? MLDSA65.PrivateKey() else {
            preconditionFailure("ML-DSA-65 key generation failed")
        }
        self.privateKey = key
    }

    /// Reconstructs from the base64 form of the 32-byte FIPS 204 seed as stored in the Keychain.
    /// `nil` for anything that isn't a 32-byte seed, so a corrupted stored value reads as "no usable
    /// key" rather than crashing.
    init?(base64Seed: String) {
        guard let seed = Data(base64Encoded: base64Seed), seed.count == 32,
              let key = try? MLDSA65.PrivateKey(seedRepresentation: seed, publicKey: nil) else { return nil }
        self.privateKey = key
    }

    /// The base64 form of the 32-byte seed, for Keychain storage.
    var base64Seed: String { privateKey.seedRepresentation.base64EncodedString() }

    /// A 3,309-byte pure ML-DSA-65 signature over `data`, empty context (romar §4). Randomized: two
    /// signatures over the same input differ, and both verify. CryptoKit throws only for malformed
    /// key material, which a key built by this type can't be.
    public func sign(_ data: Data) -> Data {
        guard let signature = try? privateKey.signature(for: data) else {
            preconditionFailure("ML-DSA-65 signing failed for a validly-constructed IrisSigningKey")
        }
        return signature
    }

    /// The wire form of the public key (romar §2): `mldsa65:` followed by the standard base64 (RFC 4648,
    /// padded) of the raw 1,952-byte public key. Pinned against the conformance fixture's `public_wire`.
    public var publicKeyWireString: String {
        PeerSignatureDomain.keyWirePrefix + privateKey.publicKey.rawRepresentation.base64EncodedString()
    }

    /// The public key's SHA-256, hex, for the identity marker and for a person comparing keys by eye (#1013 K4).
    public var publicKeyFingerprint: String {
        SHA256.hash(data: privateKey.publicKey.rawRepresentation).map { String(format: "%02x", $0) }.joined()
    }
}

/// #1013 K4: the non-secret record that this build once had a signing key, kept beside the peer registry in `config/`
/// (`IrisPaths.a2aIdentityMarker`). Present with no seed in the Keychain means the key was lost, and a new one is made
/// only when the person asks, since every peer pinned the old one. `DevHomeSeeder` never copies it.
struct A2AIdentityMarker: Codable, Equatable {
    /// The fingerprint a record that doesn't decode reads as.
    static let damaged = "unknown"

    var principal: String
    var keyId: String
    var publicKeyFingerprint: String
    /// #1753: when this build replaced its Ed25519 key with this one, for Settings' one-time note. Nil once the key is
    /// copied, and for a key that never replaced one.
    var rekeyedAt: Date?

    init(principal: String, keyId: String, publicKeyFingerprint: String, rekeyedAt: Date? = nil) {
        self.principal = principal
        self.keyId = keyId
        self.publicKeyFingerprint = publicKeyFingerprint
        self.rekeyedAt = rekeyedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        principal = try c.decodeIfPresent(String.self, forKey: .principal) ?? ""
        keyId = try c.decodeIfPresent(String.self, forKey: .keyId) ?? ""
        publicKeyFingerprint = try c.decode(String.self, forKey: .publicKeyFingerprint)
        // Only a note's date: one that doesn't decode is no note, never a damaged record.
        rekeyedAt = (try? c.decodeIfPresent(Date.self, forKey: .rekeyedAt)) ?? nil
    }
}

/// Keychain-backed store for `IrisSigningKey` (#974 H4 Task 1): one signing identity per build,
/// minted once and reused forever so a peer's pinned key stays valid across relaunches.
public struct IrisSigningKeyStore: Sendable {
    private let keychain: KeychainManager
    private let service: String
    /// #1013 K4: where the identity marker lives; nil keeps no marker (a test's own store).
    private let marker: URL?
    /// #1013 K3: the principal and keyId this build signs as, recorded in the marker when the key is minted.
    private let principal: String
    /// #1013 K1: a store over an in-memory Keychain (headless, `--perf`, a test) refuses to mint unless this says it may,
    /// since that key would be gone at exit.
    private let allowEphemeral: Bool
    /// The re-key's date in the marker (#1753).
    var now: @Sendable () -> Date = { Date() }

    /// The home's marker and the principal from Settings, as `app()` uses: no public way to build a store that would
    /// re-mint a lost key silently (dev-2's #1491 review). A test's own store uses the internal initializer.
    public init(keychain: KeychainManager = .shared, service: String = KeychainManager.a2aSigningKeyService) {
        self.init(keychain: keychain, service: service, marker: IrisPaths.default.a2aIdentityMarker,
                  principal: ConfigManager.shared.a2aPrincipal, allowEphemeral: false)
    }

    init(keychain: KeychainManager, service: String = KeychainManager.a2aSigningKeyService, marker: URL?,
         principal: String, allowEphemeral: Bool) {
        self.keychain = keychain
        self.service = service
        self.marker = marker
        self.principal = principal
        self.allowEphemeral = allowEphemeral
    }

    /// The app's own store: the build's Keychain, its home's marker, and the principal from Settings.
    static func app(config: ConfigManager = .shared, paths: IrisPaths = .default) -> IrisSigningKeyStore {
        // `IrisPaths.default` is the test home under test, and `.shared`'s Keychain is in memory there, so a test
        // reaching this can't mint (`notPersistent`) or write that home's marker.
        IrisSigningKeyStore(keychain: .shared, marker: paths.a2aIdentityMarker, principal: config.a2aPrincipal, allowEphemeral: false)
    }

    /// Thrown instead of generating or returning a key that isn't durably persisted. A caller
    /// that can't tell "persisted" from "ephemeral" could sign with a key that's gone on the next
    /// relaunch, which breaks the pinned-key trust model this crypto core exists to support.
    public enum StoreError: Error, Equatable {
        /// `KeychainManager.areWritesBlocked` was set: the secrets item couldn't be read earlier
        /// in this process, so writing now would replace what's there with only what this call
        /// knows (#678's rationale, applied here rather than minting an ephemeral key instead).
        case writesBlocked
        /// A seed was stored under this service but doesn't decode as a 32-byte ML-DSA-65 seed.
        case corruptSeed
        /// #1013 K1: the Keychain is in-memory here (headless, `--perf`), so a minted key wouldn't outlive the process.
        case notPersistent
        /// #1013 K4: this build had a key (its marker says so) and the Keychain no longer holds it. Never re-minted
        /// silently: peers pinned the old one. `makeNewKey()` is the person's choice.
        case keyMissing(fingerprint: String)
        /// `makeNewKey()` while a key is still there: rotation is out of scope (romar#396 §8).
        case keyPresent
    }

    /// #1672: the ML-DSA-65 seed. A new key, never the Ed25519 one's: both seeds are 32 bytes, and an old seed read as
    /// an ML-DSA seed would quietly become a different identity.
    private static let seedKey = "mldsa65Seed"
    /// The Ed25519 seed from before #1672. Never signs or verifies: read only to compare its fingerprint with the marker's
    /// (`legacyFingerprint`), then removed.
    private static let legacySeedKey = "seed"

    /// Loads the persisted key, or mints and persists one if none exists yet. The absent-check,
    /// generate and store all happen inside one `updateSecretsOrThrow` mutate, which runs under
    /// `KeychainManager`'s single cross-instance lock (#750) — so two callers racing here can
    /// never mint two different seeds; whichever runs second always sees what the first just
    /// wrote and returns that instead of generating its own.
    ///
    /// #1672: an item holding only an Ed25519 seed is re-keyed once: an ML-DSA-65 key is minted, the marker rewritten,
    /// and only then the old seed removed, so a failed marker write leaves both and the next call finishes the re-key
    /// (dev-2's #1752 review). An Ed25519 seed found beside an ML-DSA-65 one (that, or an older build's Make New Key
    /// after a return to it) is the same unfinished re-key. Peers must pin the new key; the old one is gone.
    public func loadOrCreate() throws -> IrisSigningKey { try loadOrCreate(notingRekey: true) }

    /// `notingRekey` false: the person asked for this key (Make a New Key), so an Ed25519 seed it replaces is no key
    /// peers pinned, and Settings shows no re-key note (#1753).
    private func loadOrCreate(notingRekey: Bool) throws -> IrisSigningKey {
        if keychain.areWritesBlocked { throw StoreError.writesBlocked }
        if keychain.usesInMemoryStore && !allowEphemeral { throw StoreError.notPersistent }
        let recorded = readMarker()
        var minted: IrisSigningKey?
        var corrupt = false
        var missing = false
        var rekeying = false
        try keychain.updateSecretsOrThrow(service: service) { secrets in
            let legacy = secrets[Self.legacySeedKey]
            rekeying = legacy != nil
            if let seed = secrets[Self.seedKey] {
                guard let existing = IrisSigningKey(base64Seed: seed) else {
                    corrupt = true
                    return
                }
                minted = existing
                return
            }
            // An Ed25519 seed alone is re-keyed only when the marker is absent or names that very key. One restored over a
            // migrated item, whose marker names the lost ML-DSA-65 key, is that key gone missing, never a silent new key
            // (dev-1's #1752 review).
            if let legacy, let recorded, recorded.publicKeyFingerprint != Self.legacyFingerprint(legacy) {
                rekeying = false
                missing = true
                return
            }
            if !rekeying, recorded != nil {
                missing = true
                return
            }
            let fresh = IrisSigningKey()
            secrets[Self.seedKey] = fresh.base64Seed
            minted = fresh
        }
        if let recorded, missing { throw StoreError.keyMissing(fingerprint: recorded.publicKeyFingerprint) }
        if corrupt { throw StoreError.corruptSeed }
        guard let key = minted else { throw StoreError.corruptSeed }
        // A key minted now, one that predates the marker, or one beside a damaged record is recorded, so a later loss is
        // told apart from a first run (dev-1's #1491 review: a damaged record was never rewritten). A marker naming
        // another key is otherwise left as it is: Settings says the Keychain item was replaced.
        if rekeying || recorded == nil || recorded?.publicKeyFingerprint == A2AIdentityMarker.damaged {
            // Peers pinned the Ed25519 key unless the marker already names this one, so Settings says so once (#1753).
            let replaced = notingRekey && rekeying && recorded?.publicKeyFingerprint != key.publicKeyFingerprint
            try writeMarker(for: key, rekeyedAt: replaced ? now() : recorded?.rekeyedAt)
        }
        // The re-key's last step, after the marker names the new key: never both seeds from here on.
        if rekeying { try keychain.updateSecretsOrThrow(service: service) { $0[Self.legacySeedKey] = nil } }
        return key
    }

    /// The fingerprint a pre-#1672 build recorded for its Ed25519 key: the SHA-256, hex, of the raw public key. Nil for
    /// a seed that isn't one.
    static func legacyFingerprint(_ base64Seed: String) -> String? {
        guard let seed = Data(base64Encoded: base64Seed), seed.count == 32,
              let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed) else { return nil }
        return SHA256.hash(data: key.publicKey.rawRepresentation).map { String(format: "%02x", $0) }.joined()
    }

    /// #1013 K4: the person's answer to `keyMissing`: forgets the lost key's marker and mints a new one. Refused while a
    /// key is still there, since rotating a working key is out of scope.
    func makeNewKey() throws -> IrisSigningKey {
        guard try current() == nil else { throw StoreError.keyPresent }
        // The checks `loadOrCreate` would fail on, before the marker goes: a refused mint after it had gone would leave
        // the next Show free to mint silently (dev-1's #1491 review).
        if keychain.areWritesBlocked { throw StoreError.writesBlocked }
        if keychain.usesInMemoryStore && !allowEphemeral { throw StoreError.notPersistent }
        if let marker { try? FileManager.default.removeItem(at: marker) }
        return try loadOrCreate(notingRekey: false)
    }

    /// The marker as recorded, nil when there's none (or no marker file is kept). One that doesn't decode counts as
    /// present with an unknown fingerprint: a damaged record of a past key must not license a silent re-mint.
    func readMarker() -> A2AIdentityMarker? {
        guard let marker, let data = FileManager.default.contents(atPath: marker.path) else { return nil }
        return (try? JSONDecoder().decode(A2AIdentityMarker.self, from: data))
            ?? A2AIdentityMarker(principal: "", keyId: "", publicKeyFingerprint: A2AIdentityMarker.damaged)
    }

    /// #1753: the person copied the new key, so Settings' re-key note is done. Leaves everything else as recorded.
    func dismissRekeyNote() {
        guard let marker, var record = readMarker(), record.rekeyedAt != nil else { return }
        record.rekeyedAt = nil
        try? JSONEncoder().encode(record).write(to: marker, options: .atomic)
    }

    private func writeMarker(for key: IrisSigningKey, rekeyedAt: Date? = nil) throws {
        guard let marker else { return }
        let record = A2AIdentityMarker(principal: principal, keyId: principal, publicKeyFingerprint: key.publicKeyFingerprint,
                                       rekeyedAt: rekeyedAt)
        try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(record).write(to: marker, options: .atomic)
    }

    /// `nil` only if `loadOrCreate` was never called for this service; any Keychain read failure
    /// throws rather than reading as "never created" (`secretsOrThrow`'s contract).
    public func current() throws -> IrisSigningKey? {
        let secrets = try keychain.secretsOrThrow(service: service)
        guard let seed = secrets[Self.seedKey] else { return nil }
        guard let key = IrisSigningKey(base64Seed: seed) else { throw StoreError.corruptSeed }
        return key
    }

    /// The wire-form public key for enrollment display. Mints the key if it doesn't exist yet, so
    /// the first-run enrollment flow doesn't need a separate "ensure key exists" step. Which
    /// build's key this is comes from the caller's `KeychainManager` — its dev/release service
    /// suffix is already baked in, so dev and release Iris always show different keys.
    public func publicKeyWireString() throws -> String {
        try loadOrCreate().publicKeyWireString
    }
}

/// #1013 K3: who this build signs as.
enum A2AIdentity {
    /// `iris` for the installed app, `iris-dev` for a dev build, so a peer pins each separately (or the dev one not at
    /// all) and a dev build never signs as the release identity.
    static func defaultPrincipal(_ identity: BuildIdentity = .current) -> String { identity == .release ? "iris" : "iris-dev" }

    /// A principal this Iris may sign as: 1 to 32 lowercase letters, digits and single dashes, starting with a letter or
    /// digit and not ending in a dash. A task id is `{principal}--{nuid}` and the gateway splits it at the first `--`, so
    /// `iris--dev`'s tasks would read as `iris`'s (#1664, dev-1's review). Its own grammar, not a role name's: `iris` is
    /// a reserved role name, and it's the installed app's principal.
    static func isValidPrincipal(_ name: String) -> Bool {
        let scalars = name.unicodeScalars
        guard (1...32).contains(scalars.count), let first = scalars.first, first != "-", scalars.last != "-",
              !name.contains("--") else { return false }
        return scalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }
    }
}
