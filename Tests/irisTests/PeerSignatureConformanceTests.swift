import Foundation
import CryptoKit
import Testing
@testable import IrisKit

/// #974 H4 Task 6, ML-DSA-65 since #1672: the vendored romar conformance vector, driven generically rather than
/// hand-built per case. `PeerSignerTests.swift` and `PeerSignatureVerifierTests.swift` (Tasks 3
/// and 4) already cover the fixture's individual vectors with purpose-built Swift test functions,
/// one per vector; this file's distinct value is a single loop over the fixture's actual
/// `negative_vectors` JSON array, so a vector romar adds tomorrow is exercised without a code
/// change here. Every `now` is injected into `VerificationContext`, never read from the system
/// clock (AGENTS.md Invariant 7), and every registry lives under its own temp `IrisPaths(root:)`.
@Suite("Peer-signature conformance vector (#974 H4 Task 6, #1672)")
struct PeerSignatureConformanceTests {

    // MARK: - Fixture decoding

    /// Mirrors `Fixtures/peer-signature-conformance.json`'s exact shape — both the positive
    /// vector's top-level fields and the `negative_vectors` array, each entry's `frame.identity`
    /// and `frame.envelopeBytes`, `self_profile`, `expected_kind` and `pubkeys` — so the generic
    /// loop below decodes real JSON structure, not a Swift literal standing in for it.
    private struct ConformanceFixture: Decodable {
        struct NegativeVector: Decodable {
            struct Identity: Decodable {
                let verifiedBy: String
                let principal: String
                let sig: String
            }
            struct Frame: Decodable {
                let identity: Identity
                let envelopeBytes: String
            }
            /// The outstanding request an `.events` vector answers (romar §9.1).
            struct EventsRequest: Decodable {
                let fromProfile: String
                let taskId: String
                let correlationId: String?

                enum CodingKeys: String, CodingKey {
                    case fromProfile = "from_profile"
                    case taskId = "task_id"
                    case correlationId = "correlation_id"
                }
            }
            let name: String
            let reason: String
            let frame: Frame
            let selfProfile: String
            let expectedKind: [String]?
            let pubkeys: [String: String]
            let now: String
            let eventsRequest: EventsRequest?

            enum CodingKeys: String, CodingKey {
                case name, reason, frame, pubkeys, now
                case selfProfile = "self_profile"
                case expectedKind = "expected_kind"
                case eventsRequest = "events_request"
            }
        }

        let protocolDomain: String
        let bHex: String
        let signingInputHex: String
        let publicHex: String
        let publicWire: String
        let privateSeedHex: String
        let sigB64: String
        let negativeVectors: [NegativeVector]

        enum CodingKeys: String, CodingKey {
            case protocolDomain = "protocol_domain"
            case bHex = "B_hex"
            case signingInputHex = "signing_input_hex"
            case publicHex = "public_hex"
            case publicWire = "public_wire"
            case privateSeedHex = "private_seed_hex"
            case sigB64 = "sig_b64"
            case negativeVectors = "negative_vectors"
        }
    }

    private static func dataFromHex(_ hex: String) -> Data {
        var bytes = [UInt8]()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            bytes.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        return Data(bytes)
    }

    private static func loadFixture() throws -> ConformanceFixture {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/peer-signature-conformance.json")
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(ConformanceFixture.self, from: data)
    }

    // MARK: - VerifiableEnvelope conformer + naive decode (first-wins on this platform, see below)

    private struct TestEnvelope: VerifiableEnvelope, Equatable {
        let fromProfile: String
        let toProfile: String?
        let kind: String
        let envelopeId: String
        let ts: String
        let deadline: String?
        let taskId: String?
        let correlationId: String?
    }

    private static func decodeTestEnvelope(_ data: Data) throws -> TestEnvelope {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw FrameDecodeError.missingRequiredField("root")
        }
        func requireString(_ key: String) throws -> String {
            guard let value = obj[key], !(value is NSNull), let str = value as? String else {
                throw FrameDecodeError.missingRequiredField(key)
            }
            return str
        }
        func optionalString(_ key: String) -> String? {
            guard let value = obj[key], !(value is NSNull) else { return nil }
            return value as? String
        }
        guard let from = obj["from"] as? [String: Any], let fromProfile = from["profile"] as? String else {
            throw FrameDecodeError.missingRequiredField("fromProfile")
        }
        let to = obj["to"] as? [String: Any]
        let toProfile = to?["profile"] as? String
        let kind = try requireString("kind")
        let envelopeId = try requireString("envelopeId")
        let ts = try requireString("ts")
        var deadline: String?
        if let payload = obj["payload"] as? [String: Any],
           let metadata = payload["metadata"] as? [String: Any],
           let d = metadata["deadline"], !(d is NSNull) {
            deadline = d as? String
        }
        return TestEnvelope(
            fromProfile: fromProfile,
            toProfile: toProfile,
            kind: kind,
            envelopeId: envelopeId,
            ts: ts,
            deadline: deadline,
            taskId: optionalString("taskId"),
            correlationId: optionalString("correlationId")
        )
    }

    // MARK: - In-memory SeenSetStore stub

    private final class InMemorySeenSet: SeenSetStore, @unchecked Sendable {
        private let lock = NSLock()
        private var seenByPeer: [String: Set<String>] = [:]

        func admit(peer: String, envelopeId: String, retainUntil: Date, maxPerPeer: Int, now: Date) throws -> AdmitResult {
            lock.lock()
            defer { lock.unlock() }
            var ids = seenByPeer[peer, default: []]
            if ids.contains(envelopeId) { return .duplicate }
            guard ids.count < maxPerPeer else { throw SeenSetStoreError.full }
            ids.insert(envelopeId)
            seenByPeer[peer] = ids
            return .fresh
        }
    }

    private func freshRegistry() -> (PeerKeyRegistry, URL) {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("peer-sig-conformance-\(UUID().uuidString)")
        return (PeerKeyRegistry(paths: IrisPaths(root: tempDir)), tempDir)
    }

    /// `expected_kind` doubles, in the vendored fixture, as the only per-vector signal of which
    /// channel the vector means to exercise: `null` for every vector whose envelope carries a
    /// `message`/`cancel` kind bound for `.inbox`'s rules, and romar's own `allowedKinds` array
    /// for the one vector (`channel_kind_mismatch`) that means `.events`. Deriving the channel
    /// from that field — rather than hand-picking it per vector name — is what lets the loop below
    /// stay generic: a future vector naming `.events`'s kinds here routes itself without a code
    /// change, exactly as this task's local vector does.
    private func channel(for expectedKind: [String]?) throws -> A2AChannel {
        guard let expectedKind else { return .inbox }
        let wanted = Set(expectedKind)
        if wanted == A2AChannel.events.allowedKinds { return .events }
        if wanted == A2AChannel.inbox.allowedKinds { return .inbox }
        throw VerifierUsageError(message: "expected_kind \(expectedKind) matches no known channel's allowedKinds")
    }

    // MARK: - 1. signingInput byte-identical to the fixture's signing_input

    @Test("signingInput over the fixture's positive-vector envelope bytes equals signing_input_hex byte-identically")
    func signingInputMatchesFixtureByteForByte() throws {
        let fixture = try Self.loadFixture()
        let B = Self.dataFromHex(fixture.bHex)
        let expected = Self.dataFromHex(fixture.signingInputHex)

        #expect(fixture.protocolDomain == PeerSignatureDomain.a2a)
        let actual = signingInput(domain: PeerSignatureDomain.a2a, envelopeBytes: B)
        #expect(actual == expected)
    }

    // MARK: - 2. The fixture seed rebuilds the fixture key; signing round-trips; the fixture's own sig verifies

    @Test("the fixture's private seed rebuilds a key whose public key is public_hex, and its signatures verify")
    func fixtureSeedRebuildsKeyAndRoundTrips() throws {
        let fixture = try Self.loadFixture()
        let seed = Self.dataFromHex(fixture.privateSeedHex)
        #expect(seed.count == 32)
        let key = try #require(IrisSigningKey(base64Seed: seed.base64EncodedString()))

        let expectedPublicKey = Self.dataFromHex(fixture.publicHex)
        #expect(expectedPublicKey.count == 1952)
        #expect(key.publicKeyWireString == fixture.publicWire)
        #expect(fixture.publicWire == "mldsa65:" + expectedPublicKey.base64EncodedString())

        let B = Self.dataFromHex(fixture.bHex)
        let parts = PeerSigner(key: key).sign(envelopeBytes: B, principal: "clomp", keyId: nil)
        let publicKey = try MLDSA65.PublicKey(rawRepresentation: expectedPublicKey)
        let expectedInput = signingInput(domain: PeerSignatureDomain.a2a, envelopeBytes: B)

        // Round trip, never byte-equality: ML-DSA-65 signing is randomized, so a fresh signature never equals sig_b64.
        #expect(parts.signature.count == 3309)
        #expect(publicKey.isValidSignature(parts.signature, for: expectedInput))

        // KAT: the fixture's externally produced sig_b64 (Python `cryptography`) verifies here too.
        let fixtureSignature = try #require(Data(base64Encoded: fixture.sigB64))
        #expect(fixtureSignature.count == 3309)
        #expect(publicKey.isValidSignature(fixtureSignature, for: expectedInput))
    }

    // MARK: - 3. The verifier admits the positive vector end-to-end

    @Test("verifyAndAdmit admits the fixture's positive vector end-to-end")
    func positiveVectorAdmittedEndToEnd() throws {
        let fixture = try Self.loadFixture()
        let (registry, tempDir) = freshRegistry()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        try registry.enroll(RegisteredKey(profile: "clomp", keyId: "clomp", publicKey: fixture.publicWire))

        let envelopeBytes = Self.dataFromHex(fixture.bHex)
        let signature = try #require(Data(base64Encoded: fixture.sigB64))
        let frame = SignedFrameParts(principal: "clomp", keyId: nil, verifiedBy: "mldsa65", signature: signature, envelopeBytes: envelopeBytes)

        let now = try #require(ISO8601DateFormatter().date(from: "2026-11-09T15:30:00Z"))
        let context = VerificationContext(selfProfile: "iris", channel: .inbox, outstanding: nil, now: now)
        let verifier = PeerSignatureVerifier(registry: registry, seenSet: InMemorySeenSet())

        let result = try verifier.verifyAndAdmit(frame, context: context, decode: Self.decodeTestEnvelope)
        #expect(result.envelopeId == "conformance-vector-0002")
        #expect(result.fromProfile == "clomp")
    }

    // MARK: - 4. The generic loop: every negative vector, vendored plus local, by reason code

    @Test("every negative vector in romar's fixture rejects with exactly its stated reason")
    func everyNegativeVectorRejectsWithStatedReason() throws {
        let fixture = try Self.loadFixture()
        let vectors = fixture.negativeVectors
        #expect(vectors.count == 27)

        var rejected: Set<String> = []
        for vector in vectors {
            let (registry, tempDir) = freshRegistry()
            defer { try? FileManager.default.removeItem(at: tempDir) }

            let pubkeys = try PeerSignatureFixtureDefects.pubkeys(for: vector.name, listed: vector.pubkeys,
                                                                  principal: vector.frame.identity.principal)
            for (profile, wire) in pubkeys {
                if wire.hasPrefix("mldsa65:") {
                    try registry.enroll(RegisteredKey(profile: profile, keyId: profile, publicKey: wire))
                } else {
                    // A legacy entry (ed25519_key_in_key_slot): enroll refuses it, so it's written as a record from
                    // before #1672 would be.
                    #expect(throws: RegistryError.unavailable) {
                        try registry.enroll(RegisteredKey(profile: profile, keyId: profile, publicKey: wire))
                    }
                    try FileManager.default.createDirectory(at: registry.directory, withIntermediateDirectories: true)
                    try JSONEncoder().encode([RegisteredKey(profile: profile, keyId: profile, publicKey: wire)])
                        .write(to: registry.directory.appendingPathComponent(profile + ".json"))
                }
            }

            guard let envelopeBytes = Data(base64Encoded: vector.frame.envelopeBytes),
                  let signature = Data(base64Encoded: vector.frame.identity.sig) else {
                Issue.record("vector \(vector.name): envelopeBytes/sig did not base64-decode")
                continue
            }
            let frame = SignedFrameParts(
                principal: vector.frame.identity.principal,
                keyId: nil,
                verifiedBy: vector.frame.identity.verifiedBy,
                signature: signature,
                envelopeBytes: envelopeBytes
            )

            guard let now = ISO8601DateFormatter().date(from: vector.now) else {
                Issue.record("vector \(vector.name): now (\(vector.now)) did not parse as RFC3339")
                continue
            }
            guard let resolvedChannel = try? channel(for: vector.expectedKind) else {
                Issue.record("vector \(vector.name): expected_kind \(String(describing: vector.expectedKind)) matches no known channel")
                continue
            }
            let outstanding = vector.eventsRequest.map {
                OutstandingRequest(addressee: $0.fromProfile, taskId: $0.taskId, correlationId: $0.correlationId)
            }
            let context = VerificationContext(selfProfile: vector.selfProfile, channel: resolvedChannel, outstanding: outstanding, now: now)

            guard let expectedReason = PeerRejectReason(rawValue: vector.reason) else {
                Issue.record("vector \(vector.name): reason \"\(vector.reason)\" is not a known PeerRejectReason raw value")
                continue
            }

            let verifier = PeerSignatureVerifier(registry: registry, seenSet: InMemorySeenSet())
            do {
                _ = try verifier.verifyAndAdmit(frame, context: context, decode: Self.decodeTestEnvelope)
                Issue.record("vector \(vector.name): expected rejection (\(expectedReason)) but was admitted")
            } catch let error as PeerVerificationError {
                #expect(error.reason == expectedReason, "vector \(vector.name)")
                if error.reason == expectedReason { rejected.insert(vector.name) }
            } catch {
                Issue.record("vector \(vector.name): expected PeerVerificationError(\(expectedReason)) but threw \(error)")
            }
        }
        #expect(rejected == Set(vectors.map(\.name)), "every vector, each by its own reason")
    }

    // MARK: - 5. macOS duplicate-key grounding: a naive decode keeps FIRST, the core rejects regardless

    @Test("a naive decode of a repeated top-level key keeps the FIRST value on this platform; the core rejects the same bytes outright")
    func duplicateKeyPlatformGroundingAndCoreRejection() throws {
        let data = Data(#"{"a":"first-value","a":"second-value"}"#.utf8)

        // Pin the actual platform behavior (Task 4's security review measured this empirically:
        // both JSONSerialization and JSONDecoder keep the FIRST value for a duplicate key on this
        // Mac, not the last) rather than assuming either direction.
        let obj = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let serializationValue = try #require(obj["a"] as? String)
        #expect(serializationValue == "first-value")

        struct Pair: Decodable { let a: String }
        let decoded = try JSONDecoder().decode(Pair.self, from: data)
        #expect(decoded.a == "first-value")

        // Regardless of which value a downstream decoder would have silently picked, the core's
        // own scan — the thing `verifyAndAdmit` actually calls before any decode runs — rejects
        // these bytes outright.
        #expect(throws: StrictJSONError.duplicateKey) {
            try StrictJSON.rejectDuplicateKeys(data)
        }
    }
}
