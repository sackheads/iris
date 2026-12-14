import Foundation

/// The outer frame every signed A2A message travels in (romar#396 §3, #931 A1):
/// `{"identity": {"verifiedBy", "principal", "keyId"?, "sig"}, "envelopeBytes": "<base64 of B>"}`.
/// It maps one way onto the core's `SignedFrameParts` and back; the signed bytes `B` are carried
/// verbatim and never re-encoded, since the signature covers exactly those bytes.
enum A2AWireFrame {
    /// Parses the outer frame from the bytes it arrived as. Duplicate keys in the outer frame are
    /// refused here (two `identity` or `envelopeBytes` members would let a relay show the verifier one
    /// and a router another); the scan over `B` itself is the verifier's (`verifyAndAdmit`).
    static func parts(from bytes: Data) throws -> SignedFrameParts {
        do {
            try StrictJSON.rejectDuplicateKeys(bytes)
        } catch StrictJSONError.duplicateKey {
            throw PeerVerificationError(reason: .duplicateKey, envelopeId: nil)
        }
        let frame = try JSONDecoder().decode(Outer.self, from: bytes)
        guard let identity = frame.identity else { throw FrameDecodeError.missingRequiredField("identity") }
        guard let verifiedBy = identity.verifiedBy else { throw FrameDecodeError.missingRequiredField("identity.verifiedBy") }
        guard let principal = identity.principal else { throw FrameDecodeError.missingRequiredField("identity.principal") }
        // A flat legacy envelope has no `envelopeBytes`: refused, never read as unsigned (romar#396 §8.1, F4).
        guard let encoded = frame.envelopeBytes else { throw FrameDecodeError.missingRequiredField("envelopeBytes") }
        guard let envelopeBytes = Data(base64Encoded: encoded) else { throw FrameDecodeError.invalidField("envelopeBytes") }
        let signature: Data
        if verifiedBy == PeerSignatureDomain.directVerifiedBy {
            guard let sig = identity.sig else { throw FrameDecodeError.missingRequiredField("identity.sig") }
            guard let decoded = Data(base64Encoded: sig) else { throw FrameDecodeError.invalidField("identity.sig") }
            signature = decoded
        } else {
            // Any other scheme's `sig` is never read: its caller decides on `verifiedBy` alone. A stream keeps the gateway's
            // relay as an unverified claim and refuses any other scheme as `unsupported_scheme` (the client's `decide`), and
            // the verifier refuses both (`gateway_attested_rejected`, `unsupported_scheme`), so neither is reported as a
            // bad signature (dev-1).
            signature = Data()
        }
        return SignedFrameParts(principal: principal, keyId: identity.keyId, verifiedBy: verifiedBy,
                                signature: signature, envelopeBytes: envelopeBytes)
    }

    /// The `verifiedBy` values romar's gateway writes on a frame it attests itself, matched exactly. Any other scheme
    /// with no `envelopeBytes` (a peer's, an unknown one, a case variant) is refused, never dropped (dev-1).
    static let gatewayAttestations: Set<String> = ["a2a-gateway"]

    /// Whether `bytes` is the gateway's own flat status with its attestation block and no `envelopeBytes`: romar's
    /// `submitted` echo when the addressee acks (iris-client-spec "200 OK", #1739). It can never be verified.
    static func isFlatAttestation(_ bytes: Data) -> Bool {
        guard let frame = try? JSONDecoder().decode(Outer.self, from: bytes), frame.envelopeBytes == nil,
              let verifiedBy = frame.identity?.verifiedBy else { return false }
        return gatewayAttestations.contains(verifiedBy)
    }

    /// The outer frame's shape, for the log (#1748): never its payload, and `verifiedBy` only when it reads as a scheme
    /// name, since a peer writes it.
    static func shape(_ bytes: Data) -> String {
        guard let frame = try? JSONDecoder().decode(Outer.self, from: bytes) else { return "unreadable" }
        guard let identity = frame.identity else { return "flat, no identity" }
        let scheme = identity.verifiedBy.map(schemeName) ?? "none"
        return "\(frame.envelopeBytes == nil ? "no bytes" : "bytes"), verifiedBy=\(scheme)"
    }

    /// `name` when it's a plausible scheme name (letters, digits, `.`, `_`, `-`, at most 32), else only its length.
    static func schemeName(_ name: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        guard !name.isEmpty, name.count <= 32, name.allSatisfy(allowed.contains) else { return "<\(name.count) chars, not a scheme name>" }
        return name
    }

    /// The outer frame for signed parts, as the bytes to send.
    static func bytes(for parts: SignedFrameParts) throws -> Data {
        let frame = Outer(identity: .init(verifiedBy: parts.verifiedBy, principal: parts.principal, keyId: parts.keyId,
                                          sig: parts.signature.base64EncodedString()),
                          envelopeBytes: parts.envelopeBytes.base64EncodedString())
        return try A2AEnvelope.encoder.encode(frame)
    }

    private struct Outer: Codable {
        struct Identity: Codable {
            let verifiedBy: String?
            let principal: String?
            let keyId: String?
            let sig: String?
        }
        let identity: Identity?
        let envelopeBytes: String?
    }
}

/// The signed envelope `B` (romar#396 §3): who sent it to whom, its replay id and time, and a
/// payload by kind. Wire input is attacker-controlled, so a required envelope field that's absent
/// is refused by name (`FrameDecodeError.missingRequiredField`), never defaulted: `envelopeId`, `ts`, `from` and
/// `protocol` and `payload` on every kind, and `to` on the `.in` kinds. A `message`'s deadline stays optional here
/// so the verifier refuses its absence with romar's own `deadline_missing`. `authority` is never
/// read: the relay's tier is untrusted (romar#396 §7.5). A required field nested deeper (a party's
/// `profile`, a part's `text`, a status update's `taskId`) fails as a `DecodingError` instead: no
/// romar code names it either way, and both are decided the same, consume-and-drop.
struct A2AEnvelope: Codable, Sendable, Equatable {
    struct Party: Codable, Sendable, Equatable {
        let session: String?
        let profile: String
        let agentType: String?

        init(session: String? = nil, profile: String, agentType: String? = nil) {
            self.session = session
            self.profile = profile
            self.agentType = agentType
        }
    }

    let envelopeId: String
    let correlationId: String?
    let traceparent: String?
    let taskId: String?
    let contextId: String?
    let ts: String
    let from: Party
    let to: Party?
    let kind: String
    let payload: A2APayload

    /// The kinds that arrive on a recipient's `.in` subject, where `to` is required (romar §5.1).
    static let inboundKinds: Set<String> = ["message", "cancel"]

    init(envelopeId: String, correlationId: String? = nil, traceparent: String? = nil, taskId: String?,
         contextId: String? = nil, ts: String, from: Party, to: Party?, payload: A2APayload) {
        self.envelopeId = envelopeId
        self.correlationId = correlationId
        self.traceparent = traceparent
        self.taskId = taskId
        self.contextId = contextId
        self.ts = ts
        self.from = from
        self.to = to
        self.kind = payload.kind
        self.payload = payload
    }

    private enum CodingKeys: String, CodingKey {
        case protocolName = "protocol"
        case envelopeId, correlationId, traceparent, taskId, contextId, ts, from, to, kind, payload
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func required<T: Decodable>(_ type: T.Type, _ key: CodingKeys, _ name: String) throws -> T {
            guard let value = try c.decodeIfPresent(type, forKey: key) else { throw FrameDecodeError.missingRequiredField(name) }
            return value
        }
        // The signed domain already pins the version; a `B` naming another protocol is refused, not guessed at.
        guard try required(String.self, .protocolName, "protocol") == PeerSignatureDomain.a2a else {
            throw FrameDecodeError.invalidField("protocol")
        }
        envelopeId = try required(String.self, .envelopeId, "envelopeId")
        ts = try required(String.self, .ts, "ts")
        from = try required(Party.self, .from, "from")
        kind = try required(String.self, .kind, "kind")
        to = try c.decodeIfPresent(Party.self, forKey: .to)
        if Self.inboundKinds.contains(kind), to == nil { throw FrameDecodeError.missingRequiredField("to") }
        correlationId = try c.decodeIfPresent(String.self, forKey: .correlationId)
        traceparent = try c.decodeIfPresent(String.self, forKey: .traceparent)
        taskId = try c.decodeIfPresent(String.self, forKey: .taskId)
        contextId = try c.decodeIfPresent(String.self, forKey: .contextId)
        guard c.contains(.payload) else { throw FrameDecodeError.missingRequiredField("payload") }
        payload = try A2APayload(kind: kind, from: c.superDecoder(forKey: .payload))
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(PeerSignatureDomain.a2a, forKey: .protocolName)
        try c.encode(envelopeId, forKey: .envelopeId)
        try c.encodeIfPresent(correlationId, forKey: .correlationId)
        try c.encodeIfPresent(traceparent, forKey: .traceparent)
        try c.encodeIfPresent(taskId, forKey: .taskId)
        try c.encodeIfPresent(contextId, forKey: .contextId)
        try c.encode(ts, forKey: .ts)
        try c.encode(from, forKey: .from)
        try c.encodeIfPresent(to, forKey: .to)
        try c.encode(kind, forKey: .kind)
        try payload.encode(to: c.superEncoder(forKey: .payload))
    }

    /// `B`: this envelope's bytes, encoded once. The signer signs exactly these and the frame carries
    /// exactly these; nothing ever encodes the envelope a second time to compare (#625).
    func signedBytes() throws -> Data {
        try Self.encoder.encode(self)
    }

    /// The verifier's `decode` step: `B` parsed once, after the signature over it has verified.
    static func decode(_ bytes: Data) throws -> A2AEnvelope {
        try JSONDecoder().decode(A2AEnvelope.self, from: bytes)
    }

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()
}

extension A2AEnvelope: VerifiableEnvelope {
    var fromProfile: String { from.profile }
    var toProfile: String? { to?.profile }
    var deadline: String? {
        guard case .message(let message) = payload else { return nil }
        return message.metadata?.deadline
    }
}

/// What an envelope carries, by its `kind`. A kind this client doesn't know still decodes (as
/// `.unrecognized`), so the verifier refuses it for its channel with `channel_kind_mismatch` rather
/// than a decode error with no romar code.
enum A2APayload: Sendable, Equatable {
    case message(A2AMessage)
    case cancel
    case statusUpdate(A2AStatusUpdate)
    case artifactUpdate(A2AArtifactUpdate)
    case unrecognized(String)

    var kind: String {
        switch self {
        case .message: "message"
        case .cancel: "cancel"
        case .statusUpdate: "status-update"
        case .artifactUpdate: "artifact-update"
        case .unrecognized(let kind): kind
        }
    }

    init(kind: String, from decoder: Decoder) throws {
        switch kind {
        case "message": self = .message(try A2AMessage(from: decoder))
        case "cancel": self = .cancel
        case "status-update": self = .statusUpdate(try A2AStatusUpdate(from: decoder))
        case "artifact-update": self = .artifactUpdate(try A2AArtifactUpdate(from: decoder))
        default: self = .unrecognized(kind)
        }
    }

    func encode(to encoder: Encoder) throws {
        switch self {
        case .message(let message): try message.encode(to: encoder)
        case .statusUpdate(let update): try update.encode(to: encoder)
        case .artifactUpdate(let update): try update.encode(to: encoder)
        case .cancel, .unrecognized:
            var c = encoder.singleValueContainer()
            try c.encode([String: String]())
        }
    }
}

struct A2AMessage: Codable, Sendable, Equatable {
    struct Metadata: Codable, Sendable, Equatable {
        /// RFC 3339 UTC, at most 24 h after the envelope's `ts` (romar §6); the verifier checks both.
        let deadline: String?
        /// `drop-if-offline` or `queue-with-ttl`.
        let queuePolicy: String?

        init(deadline: String?, queuePolicy: String? = nil) {
            self.deadline = deadline
            self.queuePolicy = queuePolicy
        }
    }

    let role: String
    let messageId: String
    let contextId: String?
    let taskId: String?
    let parts: [A2APart]
    let metadata: Metadata?

    init(role: String = "user", messageId: String, contextId: String? = nil, taskId: String? = nil,
         parts: [A2APart], metadata: Metadata?) {
        self.role = role
        self.messageId = messageId
        self.contextId = contextId
        self.taskId = taskId
        self.parts = parts
        self.metadata = metadata
    }
}

/// One part of a message or artifact. A part kind this client doesn't know is refused: it can't
/// show a part it can't read, and dropping it silently would show the rest as the whole reply.
enum A2APart: Codable, Sendable, Equatable {
    struct File: Codable, Sendable, Equatable {
        let name: String?
        let mimeType: String?
        /// Standard base64, inline (at most 128 KiB decoded, gateway-enforced); else `uri`.
        let bytes: String?
        let uri: String?
        /// Lowercase hex SHA-256 of the whole file. Inside the signed descriptor, so a `uri` part's fetched bytes are
        /// checked against what the peer signed (romar peer-signature spec, "URI file parts"); required on a `uri` part.
        let sha256: String?

        init(name: String?, mimeType: String?, bytes: String? = nil, uri: String? = nil, sha256: String? = nil) {
            self.name = name
            self.mimeType = mimeType
            self.bytes = bytes
            self.uri = uri
            self.sha256 = sha256
        }
    }

    case text(String)
    case data(JSONValue)
    case file(File)

    private enum CodingKeys: String, CodingKey { case kind, text, data, file }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decode(String.self, forKey: .kind)
        switch kind {
        case "text": self = .text(try c.decode(String.self, forKey: .text))
        case "data": self = .data(try c.decode(JSONValue.self, forKey: .data))
        case "file": self = .file(try c.decode(File.self, forKey: .file))
        default: throw FrameDecodeError.invalidField("parts.kind")
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .text(let text):
            try c.encode("text", forKey: .kind)
            try c.encode(text, forKey: .text)
        case .data(let data):
            try c.encode("data", forKey: .kind)
            try c.encode(data, forKey: .data)
        case .file(let file):
            try c.encode("file", forKey: .kind)
            try c.encode(file, forKey: .file)
        }
    }
}

struct A2AStatus: Codable, Sendable, Equatable {
    /// `submitted`, `working`, `input-required`, `completed`, `failed`, `canceled`, `rejected`.
    let state: String
    let timestamp: String?
    let message: A2AMessage?

    init(state: String, timestamp: String? = nil, message: A2AMessage? = nil) {
        self.state = state
        self.timestamp = timestamp
        self.message = message
    }
}

struct A2AStatusUpdate: Codable, Sendable, Equatable {
    let taskId: String
    let contextId: String?
    let status: A2AStatus
    /// The stream's last event when true. Absent reads as false: the stream's end is also decided by a
    /// terminal `state` (A2), so a peer that leaves it out can't hold a stream open past its task.
    let isFinal: Bool

    private enum CodingKeys: String, CodingKey {
        case taskId, contextId, status
        case isFinal = "final"
    }

    init(taskId: String, contextId: String? = nil, status: A2AStatus, isFinal: Bool) {
        self.taskId = taskId
        self.contextId = contextId
        self.status = status
        self.isFinal = isFinal
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        taskId = try c.decode(String.self, forKey: .taskId)
        contextId = try c.decodeIfPresent(String.self, forKey: .contextId)
        status = try c.decode(A2AStatus.self, forKey: .status)
        isFinal = try c.decodeIfPresent(Bool.self, forKey: .isFinal) ?? false
    }
}

struct A2AArtifact: Codable, Sendable, Equatable {
    let artifactId: String
    let name: String?
    let parts: [A2APart]
}

struct A2AArtifactUpdate: Codable, Sendable, Equatable {
    let taskId: String
    let contextId: String?
    let artifact: A2AArtifact
    let append: Bool?
    let lastChunk: Bool?
}

/// A JSON-RPC `task` result (`message/send`, `tasks/get`, `tasks/cancel`).
struct A2ATask: Codable, Sendable, Equatable {
    let kind: String
    let id: String
    let contextId: String?
    let status: A2AStatus
}
