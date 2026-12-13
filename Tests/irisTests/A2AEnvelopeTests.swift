import Foundation
import Testing
@testable import IrisKit

/// #931 A1: the outer frame and envelope types against romar#396's vendored conformance vectors,
/// through the real verifier, plus the shapes the vectors don't cover.
@Suite("A2A wire frame and envelope (#931 A1)")
struct A2AEnvelopeTests {
    private static let fixtureURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("Fixtures/peer-signature-conformance.json")

    private static func fixture() throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(contentsOf: fixtureURL)) as? [String: Any])
    }

    private static func hex(_ string: String) -> Data {
        var bytes = [UInt8]()
        var index = string.startIndex
        while index < string.endIndex {
            let next = string.index(index, offsetBy: 2)
            bytes.append(UInt8(string[index..<next], radix: 16)!)
            index = next
        }
        return Data(bytes)
    }

    private static func json(_ object: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    private final class SeenSet: SeenSetStore, @unchecked Sendable {
        private let lock = NSLock()
        private var seen: Set<String> = []
        func admit(peer: String, envelopeId: String, retainUntil: Date, maxPerPeer: Int, now: Date) throws -> AdmitResult {
            lock.withLock { seen.insert("\(peer)|\(envelopeId)").inserted ? .fresh : .duplicate }
        }
    }

    private struct Rig {
        let registry: PeerKeyRegistry
        let dir: URL
        var verifier: PeerSignatureVerifier { PeerSignatureVerifier(registry: registry, seenSet: SeenSet()) }
    }

    private static func rig(_ keys: [String: String]) throws -> Rig {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("a2a-envelope-\(UUID().uuidString)")
        let registry = PeerKeyRegistry(paths: IrisPaths(root: dir))
        for (profile, wire) in keys {
            let record = RegisteredKey(profile: profile, keyId: profile, publicKey: wire)
            if wire.hasPrefix("mldsa65:") {
                try registry.enroll(record)
            } else {
                // A legacy `ed25519:` entry can't be enrolled (#1672); it's on disk as a record from before.
                try FileManager.default.createDirectory(at: registry.directory, withIntermediateDirectories: true)
                try JSONEncoder().encode([record]).write(to: registry.directory.appendingPathComponent(profile + ".json"))
            }
        }
        return Rig(registry: registry, dir: dir)
    }

    private static func date(_ rfc3339: String) throws -> Date {
        try #require(ISO8601DateFormatter().date(from: rfc3339))
    }

    @Test("the positive vector's outer frame carries B byte for byte, and verifies and decodes through A2AEnvelope")
    func positiveVectorThroughTheFrame() throws {
        let f = try Self.fixture()
        let b = Self.hex(try #require(f["B_hex"] as? String))
        let sig = try #require(f["sig_b64"] as? String)
        let wire = try #require(f["public_wire"] as? String)
        #expect(wire == "mldsa65:" + Self.hex(try #require(f["public_hex"] as? String)).base64EncodedString())
        let outer = try Self.json(["identity": ["verifiedBy": "mldsa65", "principal": "clomp", "sig": sig],
                                   "envelopeBytes": b.base64EncodedString()])

        let parts = try A2AWireFrame.parts(from: outer)
        #expect(parts.envelopeBytes == b, "B is carried verbatim, never re-encoded")
        #expect(parts.principal == "clomp" && parts.keyId == nil && parts.verifiedBy == "mldsa65")
        let again = try A2AWireFrame.parts(from: A2AWireFrame.bytes(for: parts))
        #expect(again.envelopeBytes == b && again.signature == parts.signature, "the frame round-trips without touching B")

        let r = try Self.rig(["clomp": wire]); defer { try? FileManager.default.removeItem(at: r.dir) }
        let context = VerificationContext(selfProfile: "iris", channel: .inbox, outstanding: nil, now: try Self.date("2026-11-09T15:30:00Z"))
        let envelope = try r.verifier.verifyAndAdmit(parts, context: context, decode: A2AEnvelope.decode)
        #expect(envelope.envelopeId == "conformance-vector-0002")
        #expect(envelope.from.profile == "clomp" && envelope.to?.profile == "iris")
        #expect(envelope.taskId == "clomp--conformance" && envelope.correlationId == "corr-conformance")
        #expect(envelope.deadline == "2026-11-09T18:30:00Z")
        guard case .message(let message) = envelope.payload else { Issue.record("not a message: \(envelope.payload)"); return }
        #expect(message.parts == [.text("conformance vector")] && message.metadata?.queuePolicy == "drop-if-offline")
    }

    @Test("every romar negative vector, read as its outer frame and decoded by A2AEnvelope, is refused with exactly its reason")
    func negativeVectorsKeepTheirReasons() throws {
        let vectors = try #require(Self.fixture()["negative_vectors"] as? [[String: Any]])
        #expect(vectors.count == 27)
        for vector in vectors {
            let name = vector["name"] as? String ?? "?"
            let reason = try #require(PeerRejectReason(rawValue: vector["reason"] as? String ?? ""), "\(name)")
            let principal = ((vector["frame"] as? [String: Any])?["identity"] as? [String: Any])?["principal"] as? String ?? ""
            let keys = try PeerSignatureFixtureDefects.pubkeys(for: name, listed: vector["pubkeys"] as? [String: String] ?? [:], principal: principal)
            let r = try Self.rig(keys); defer { try? FileManager.default.removeItem(at: r.dir) }
            let channel: A2AChannel = vector["expected_kind"] is NSNull || vector["expected_kind"] == nil ? .inbox : .events
            let outstanding = (vector["events_request"] as? [String: Any]).map {
                OutstandingRequest(addressee: $0["from_profile"] as? String ?? "", taskId: $0["task_id"] as? String ?? "",
                                   correlationId: $0["correlation_id"] as? String)
            }
            let context = VerificationContext(selfProfile: vector["self_profile"] as? String ?? "iris", channel: channel,
                                              outstanding: outstanding, now: try Self.date(vector["now"] as? String ?? ""))
            do {
                let parts = try A2AWireFrame.parts(from: Self.json(try #require(vector["frame"])))
                _ = try r.verifier.verifyAndAdmit(parts, context: context, decode: A2AEnvelope.decode)
                Issue.record("\(name): admitted")
            } catch let error as PeerVerificationError {
                #expect(error.reason == reason, "\(name)")
            } catch {
                Issue.record("\(name): expected \(reason), threw \(error)")
            }
        }
    }

    @Test("a duplicate key anywhere in the outer frame is refused before anything is read from it")
    func outerFrameDuplicateKeys() throws {
        let b64 = Data(#"{"a":1}"#.utf8).base64EncodedString()
        let doubled = [
            #"{"identity":{"verifiedBy":"mldsa65","principal":"clomp","sig":"AA=="},"envelopeBytes":"\#(b64)","envelopeBytes":"\#(b64)"}"#,
            #"{"identity":{"verifiedBy":"mldsa65","principal":"clomp","principal":"rune","sig":"AA=="},"envelopeBytes":"\#(b64)"}"#,
            #"{"identity":{"verifiedBy":"mldsa65","principal":"clomp","sig":"AA=="},"identity":{"verifiedBy":"mldsa65","principal":"rune","sig":"AA=="},"envelopeBytes":"\#(b64)"}"#,
        ]
        for text in doubled {
            #expect(throws: PeerVerificationError(reason: .duplicateKey, envelopeId: nil), "\(text)") {
                try A2AWireFrame.parts(from: Data(text.utf8))
            }
        }
    }

    @Test("a legacy flat envelope, a frame with no identity and one with no sig are refused, never read as unsigned")
    func noDowngrade() throws {
        let b64 = Data(#"{"a":1}"#.utf8).base64EncodedString()
        let cases: [(String, FrameDecodeError)] = [
            (#"{"protocol":"a2a-jetstream/0.5","envelopeId":"env-1","identity":null,"kind":"status-update"}"#, .missingRequiredField("identity")),
            (#"{"identity":{"verifiedBy":"mldsa65","principal":"clomp","sig":"AA=="}}"#, .missingRequiredField("envelopeBytes")),
            (#"{"identity":{"verifiedBy":"mldsa65","principal":"clomp"},"envelopeBytes":"\#(b64)"}"#, .missingRequiredField("identity.sig")),
            (#"{"identity":{"principal":"clomp","sig":"AA=="},"envelopeBytes":"\#(b64)"}"#, .missingRequiredField("identity.verifiedBy")),
            (#"{"identity":{"verifiedBy":"mldsa65","sig":"AA=="},"envelopeBytes":"\#(b64)"}"#, .missingRequiredField("identity.principal")),
            (#"{"identity":{"verifiedBy":"mldsa65","principal":"clomp","sig":"AA=="},"envelopeBytes":"not base64!"}"#, .invalidField("envelopeBytes")),
            (#"{"identity":{"verifiedBy":"mldsa65","principal":"clomp","sig":"%%"},"envelopeBytes":"\#(b64)"}"#, .invalidField("identity.sig")),
        ]
        for (text, expected) in cases {
            #expect(throws: expected, "\(text)") { try A2AWireFrame.parts(from: Data(text.utf8)) }
        }
    }

    @Test("a relay attestation or another scheme, with no sig, a garbage sig or a null one, reaches the verifier, which refuses it by scheme")
    func gatewayAttestationKeepsItsReason() throws {
        let b = Data(#"{"protocol":"a2a-jetstream/0.5"}"#.utf8).base64EncodedString()
        let identities: [([String: Any], PeerRejectReason)] = [
            (["verifiedBy": "a2a-gateway", "principal": "clomp"], .gatewayAttestedRejected),
            (["verifiedBy": "a2a-gateway", "principal": "clomp", "sig": "%% not base64 %%"], .gatewayAttestedRejected),
            (["verifiedBy": "a2a-gateway", "principal": "clomp", "sig": NSNull()], .gatewayAttestedRejected),
            // #1672: the clean break. An Ed25519 frame, or any other scheme, is `unsupported_scheme`.
            (["verifiedBy": "ed25519", "principal": "clomp", "sig": Data(repeating: 7, count: 64).base64EncodedString()], .unsupportedScheme),
            (["verifiedBy": "ed25519", "principal": "clomp"], .unsupportedScheme),
            (["verifiedBy": "something-else", "principal": "clomp", "sig": "AA=="], .unsupportedScheme),
        ]
        let r = try Self.rig([:]); defer { try? FileManager.default.removeItem(at: r.dir) }
        let context = VerificationContext(selfProfile: "iris", channel: .inbox, outstanding: nil, now: Date())
        for (identity, reason) in identities {
            let parts = try A2AWireFrame.parts(from: Self.json(["identity": identity, "envelopeBytes": b]))
            #expect(throws: PeerVerificationError(reason: reason, envelopeId: nil), "\(identity)") {
                try r.verifier.verifyAndAdmit(parts, context: context, decode: A2AEnvelope.decode)
            }
        }
    }

    private static func envelope(_ fields: [String: Any]) throws -> Data {
        var base: [String: Any] = [
            "protocol": "a2a-jetstream/0.5", "envelopeId": "env-0123456789abcdef", "ts": "2026-11-29T12:00:00Z",
            "from": ["profile": "clomp"], "to": ["profile": "iris"], "kind": "message",
            "payload": ["role": "user", "messageId": "m-1", "parts": [["kind": "text", "text": "hi"]],
                        "metadata": ["deadline": "2026-11-29T12:05:00Z"]],
        ]
        for (key, value) in fields { base[key] = value is NSNull ? nil : value }
        return try json(base)
    }

    @Test("a required wire field that's absent is refused by name, never defaulted; to is required only on the .in kinds")
    func requiredFields() throws {
        for field in ["envelopeId", "ts", "from", "kind", "to", "payload", "protocol"] {
            #expect(throws: FrameDecodeError.missingRequiredField(field), "\(field)") {
                try A2AEnvelope.decode(Self.envelope([field: NSNull()]))
            }
        }
        #expect(throws: FrameDecodeError.missingRequiredField("to")) {
            try A2AEnvelope.decode(Self.envelope(["kind": "cancel", "to": NSNull(), "payload": [String: String]()]))
        }
        let event = try A2AEnvelope.decode(Self.envelope([
            "kind": "status-update", "to": NSNull(), "taskId": "iris--ab12",
            "payload": ["taskId": "iris--ab12", "status": ["state": "working"], "final": false],
        ]))
        #expect(event.to == nil && event.deadline == nil, "a .events response carries neither to nor a deadline")
        #expect(event.payload == .statusUpdate(A2AStatusUpdate(taskId: "iris--ab12", status: A2AStatus(state: "working"), isFinal: false)))

        let noDeadline = try A2AEnvelope.decode(Self.envelope(["payload": ["role": "user", "messageId": "m-1", "parts": [[String: Any]]()]]))
        #expect(noDeadline.deadline == nil, "left to the verifier, which refuses it as deadline_missing")
    }

    @Test("another protocol, an unknown part kind and a null where a string goes are refused; an unknown envelope kind decodes for the verifier")
    func refusedShapes() throws {
        #expect(throws: FrameDecodeError.invalidField("protocol")) { try A2AEnvelope.decode(Self.envelope(["protocol": "a2a-jetstream/0.3"])) }
        // #1672: the Ed25519-era protocol is refused too, with no dual-accept.
        #expect(throws: FrameDecodeError.invalidField("protocol")) { try A2AEnvelope.decode(Self.envelope(["protocol": "a2a-jetstream/0.4"])) }
        #expect(throws: FrameDecodeError.invalidField("parts.kind")) {
            try A2AEnvelope.decode(Self.envelope(["payload": ["role": "user", "messageId": "m", "parts": [["kind": "video"]]]]))
        }
        #expect(throws: (any Error).self) { try A2AEnvelope.decode(Self.envelope(["ts": 1_764_417_600])) }
        let odd = try A2AEnvelope.decode(Self.envelope(["kind": "push-notification", "payload": ["x": 1]]))
        #expect(odd.payload == .unrecognized("push-notification"), "so the verifier refuses it with channel_kind_mismatch")
    }

    @Test("an envelope Iris builds is signed once, framed, and verified and decoded back to itself by its peer")
    func outboundRoundTrip() throws {
        let key = IrisSigningKey()
        let built = A2AEnvelope(
            envelopeId: "iris-env-0123456789abcdef", correlationId: "corr-1", taskId: "iris--9f8e7d6c", contextId: "ctx-1",
            ts: "2026-11-29T12:00:00Z", from: .init(session: "iris", profile: "iris"), to: .init(profile: "clomp"),
            payload: .message(A2AMessage(messageId: "msg-1", parts: [.text("summarize the NATS changes"), .data(.object(["max": .int(5)]))],
                                         metadata: .init(deadline: "2026-11-29T12:05:00Z", queuePolicy: "drop-if-offline"))))
        let b = try built.signedBytes()
        let sent = try #require(JSONSerialization.jsonObject(with: b) as? [String: Any])
        #expect(sent["protocol"] as? String == "a2a-jetstream/0.5", "#1672: Iris sends the 0.5 protocol")
        let frame = try A2AWireFrame.bytes(for: PeerSigner(key: key).sign(envelopeBytes: b, principal: "iris", keyId: nil))
        let parts = try A2AWireFrame.parts(from: frame)
        #expect(parts.envelopeBytes == b)

        let r = try Self.rig(["iris": key.publicKeyWireString]); defer { try? FileManager.default.removeItem(at: r.dir) }
        let context = VerificationContext(selfProfile: "clomp", channel: .inbox, outstanding: nil, now: try Self.date("2026-11-29T12:00:30Z"))
        #expect(try r.verifier.verifyAndAdmit(parts, context: context, decode: A2AEnvelope.decode) == built)
    }
}
