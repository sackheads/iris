import Foundation
import Testing
@testable import IrisKit

/// #1672: two vectors in romar PR #563's head (048e2471) that no correct verifier can reject with their stated reason,
/// so the vendored copy stays verbatim and each conformance loop enrolls these keys instead. Each workaround checks the
/// defect is still there, so a re-vendored, fixed fixture fails here and the workaround is deleted.
/// - `unknown_key` lists the principal's real key in `pubkeys` (the Ed25519-era vector listed none), so it verifies.
/// - `principal_mismatch` is signed with the fixture key but registers a different `rune` key, so it fails the signature
///   check before the principal check. Registering the fixture key under `rune` reaches the check it means to test.
enum PeerSignatureFixtureDefects {
    /// The keys to enroll for vector `name`: `listed` unless it's one of the two above.
    static func pubkeys(for name: String, listed: [String: String], principal: String) throws -> [String: String] {
        switch name {
        case "unknown_key":
            #expect(listed[principal] != nil, "romar fixed unknown_key: delete this workaround")
            return [:]
        case "principal_mismatch":
            let fixtureKey = try publicWire()
            #expect(listed[principal] != nil && listed[principal] != fixtureKey, "romar fixed principal_mismatch: delete this workaround")
            return [principal: fixtureKey]
        default:
            return listed
        }
    }

    private static func publicWire() throws -> String {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/peer-signature-conformance.json")
        let fixture = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        return try #require(fixture["public_wire"] as? String)
    }
}
