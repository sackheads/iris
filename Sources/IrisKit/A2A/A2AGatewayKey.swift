import Foundation
import CryptoKit

/// #1761: the gateway's own ML-DSA-65 public key, pinned by the owner in Settings → Integrations → A2A gateway. The
/// gateway signs the failures it issues from its own knowledge (a peer offline, a deadline passed) with it
/// (romar#597, peer-signature-spec §5.1), and only a failure that verifies under it ends an ask at once.
///
/// Kept beside this build's signing seed, as a second entry of the same Keychain item (`a2aSigningKeyService`), so a
/// dev build asks for no extra Keychain item (#578). Every writer of that item goes through `updateSecretsOrThrow`,
/// which leaves the other entries as they are. It is never in the peer registry: no peer path (the inbox, grants,
/// `/a2a ask`, revoke) can reach it, and the peer form refuses the gateway's name.
struct A2AGatewayKeyStore: Sendable {
    /// The principal the gateway signs as; romar reserves it (`POST /v1/keys/a2a-gateway` is a 403).
    static let principal = "a2a-gateway"
    static let entry = "gatewayKey"

    let keychain: KeychainManager
    let service: String

    init(keychain: KeychainManager = .shared, service: String = KeychainManager.a2aSigningKeyService) {
        self.keychain = keychain
        self.service = service
    }

    /// The pinned key in its `mldsa65:` wire form, nil when none is pinned or the item can't be read.
    func wire() -> String? { keychain.secrets(service: service)[Self.entry] }

    /// The pinned key, nil when none is pinned or what's stored isn't one (read as none: a failure stays a hint).
    func publicKey() -> MLDSA65.PublicKey? { wire().flatMap(PeerKeyRegistry.parsePublicKey) }

    enum Failure: Error, Equatable {
        case badKey, writesBlocked
        case store(String)

        var message: String {
            switch self {
            case .badKey: return "That isn't an ML-DSA-65 public key: paste the gateway's `mldsa65:` line exactly as its operator gave it."
            case .writesBlocked: return "The Keychain couldn't be read earlier, so Iris won't write to it until it relaunches."
            case .store(let why): return "The gateway key couldn't be saved: \(why)"
            }
        }
    }

    /// Pins `wire` (whitespace from a wrapped paste removed) and returns its fingerprint.
    func pin(_ wire: String) -> Result<String, Failure> {
        let wire = String(wire.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) })
        guard let fingerprint = PeerKeyRegistry.fingerprint(ofWire: wire) else { return .failure(.badKey) }
        if keychain.areWritesBlocked { return .failure(.writesBlocked) }
        do { try keychain.updateSecretsOrThrow(service: service) { $0[Self.entry] = wire } } catch {
            return .failure(.store(String(describing: error)))
        }
        return .success(fingerprint)
    }

    /// Removes the pinned key; the signing seed beside it stays.
    func unpin() -> Result<Void, Failure> {
        if keychain.areWritesBlocked { return .failure(.writesBlocked) }
        do { try keychain.updateSecretsOrThrow(service: service) { $0[Self.entry] = nil } } catch {
            return .failure(.store(String(describing: error)))
        }
        return .success(())
    }

    /// Settings' line for the key: its fingerprint, or what an ask does without one.
    static func describe(wire: String?) -> String {
        guard let wire, let fingerprint = PeerKeyRegistry.fingerprint(ofWire: wire) else {
            return "No gateway key pinned: a peer offline or a deadline the gateway reports can't be verified, so an ask waits for its own deadline before it ends."
        }
        return "Pinned (fingerprint \(A2AIdentitySection.grouped(fingerprint))). A peer offline or a deadline the gateway signs ends an ask at once."
    }
}
