import Foundation
import CryptoKit

/// Iris's outbound A2A client (#931 A2): it asks a peer behind the gateway for its card, sends it a signed message,
/// and streams back the peer's answer, verifying every frame before a caller sees it. Its callers are the typed
/// `/a2a` command (A2b), whose files ride on it through `A2AFileTransfer` (A3), and the model's `ask_peer` (#1888).
///
/// What it trusts and what it doesn't:
/// - **Sends are always signed.** A message Iris can't sign (no key, a key store that refuses) throws before any
///   request is made; there is no unsigned path.
/// - **Every received frame is verified** (`PeerSignatureVerifier.verifyAndAdmit` on the `.events` channel, bound to
///   this call's `OutstandingRequest`), so a frame for another task or from another peer is refused, and a replay
///   within a call is caught by this call's own seen set.
/// - **A signed frame that fails verification ends the stream** with `A2AStreamError.verificationFailed`.
/// - **A frame signed under another scheme than ML-DSA-65** (a peer still on Ed25519) ends the stream with
///   `A2AStreamError.unsupportedScheme`, naming the scheme (#1672).
/// - **An unsigned frame** (the gateway's own `.supervisor` status, a relay attestation) can't be verified, so it's
///   dropped, counted and kept as an unverified claim, never the task's result. **An unsigned final failure is a hint,
///   not the end of the ask** (#1761): anyone who can get a frame relayed can write one, so the ask keeps following, at
///   `hintBackoffSeconds` between tries, until a verified answer or its own bound, where it fails with `timedOut` naming
///   the claim. A stream that closes with no verified end and no such hint fails with `endedWithoutVerifiedResult`
///   after its reconnects.
/// - **A failure the gateway signed** (a peer offline, a deadline; romar#597) ends the ask at once with `gatewayFailed`,
///   once it verifies under the gateway key the owner pinned (`gatewayKey`), bound to this task and fresh. A frame that
///   names the gateway as its signer and doesn't verify that way is only the hint above, never a verification failure.
/// - **The card and `tasks/get`/`tasks/cancel` results are the gateway's own JSON**, unsigned: what it says, not what
///   the peer signed.
struct A2AClient: Sendable {
    struct Limits: Sendable {
        /// No byte (not even the gateway's 15 s keepalive) for this long: the connection is treated as dropped.
        var idleSeconds: Double = 45
        /// Reconnects after a drop with no verified end, before giving up.
        var reconnects = 3
        /// Retries of a frame whose verification couldn't be decided (an unreadable key registry, a full seen set).
        var undecidedRetries = 3
        /// Waits before each reconnect or retry, the last one repeating.
        var backoffSeconds: [Double] = [1, 2, 4]
        /// Past the message's deadline, how long the stream may still run for its last events.
        var graceSeconds: Double = 30
        /// Between tries once an unsigned final failure was seen (#1761). The gateway closes each resubscribe at once on a
        /// task it already ended, so at the 4 s backoff a 300 s ask would make about 80 requests waiting for its bound;
        /// at 15 s, about 20.
        var hintBackoffSeconds: Double = 15
    }

    let transport: A2ATransport
    /// The principal Iris signs as (`ConfigManager.a2aPrincipal`), and the key it signs with.
    let principal: String
    let signingKey: @Sendable () throws -> IrisSigningKey
    let registry: PeerKeyRegistry
    var limits = Limits()
    var now: @Sendable () -> Date = { Date() }
    var clock: UptimeClock = .live
    var pause: @Sendable (Double) async throws -> Void = A2AClient.dispatchPause
    /// For tests: stands in for `verifyAndAdmit`, to reach outcomes this channel can't produce on its own (a full seen
    /// set, a caller defect).
    var verifyOverride: (@Sendable (SignedFrameParts, VerificationContext) throws -> A2AEnvelope)?
    /// Where an ask whose deadline passed is kept for Settings and `iris --a2a-status` (#1747); the app's `a2aStats`.
    var stats: A2AStats?
    /// The gateway's pinned key (#1761), nil when none is: then a failure the gateway signed is only a hint.
    var gatewayKey: @Sendable () -> MLDSA65.PublicKey? = { nil }
    /// Called once per ask, the first time an unsigned failure becomes a hint (#1761, the minder's review): its claim and
    /// the wall-clock time the ask gives up, so the person sees the likely reason while it waits and can Stop.
    var onHint: @Sendable (_ claim: A2AUnverifiedClaim?, _ until: Date) -> Void = { _, _ in }

    // MARK: Card

    /// The peer's agent card, as the gateway serves it (unsigned).
    func agentCard(_ addressee: String) async throws -> A2AAgentCard {
        guard A2ATransport.isValidAddressee(addressee) else { throw A2AError.invalidAddressee(addressee) }
        return try await transport.get(["a2a", addressee, ".well-known", "agent-card.json"])
    }

    // MARK: Send

    /// A message Iris sends: its parts, an optional conversation to continue, and how long the peer has.
    struct Outbound: Sendable {
        var parts: [A2APart]
        var contextId: String?
        /// Seconds from now; romar caps a message's deadline at 24 h after its `ts`.
        var deadlineSeconds: Double = 300
        var queuePolicy = "drop-if-offline"
        /// A task id the caller minted (`mintTaskId`) before the send, so a file could be uploaded under it first
        /// (#931 A3, romar §5.2). Nil mints one at the send.
        var taskId: String?

        init(parts: [A2APart], contextId: String? = nil, deadlineSeconds: Double = 300, taskId: String? = nil) {
            self.parts = parts
            self.contextId = contextId
            self.deadlineSeconds = deadlineSeconds
            self.taskId = taskId
        }
    }

    /// What a send produced: the gateway's task, the request later events must match, and when the peer's time ends.
    struct Sent: Sendable, Equatable {
        let task: A2ATask
        let outstanding: OutstandingRequest
        let deadline: Date
    }

    /// Signs and sends one message (`message/send` with `params.frame`, the gateway's signed path), with a task id Iris
    /// mints, or the caller's own minted one. Throws `A2AClientError.cannotSign` before any request when it can't sign.
    func send(to addressee: String, _ message: Outbound) async throws -> Sent {
        guard A2ATransport.isValidAddressee(addressee) else { throw A2AError.invalidAddressee(addressee) }
        if let given = message.taskId, !isOwnTaskId(given) {
            throw A2AError.malformedResponse("\"\(A2AError.shown(given))\" isn't a task id Iris mints")
        }
        let key: IrisSigningKey
        do { key = try signingKey() } catch { throw A2AClientError.cannotSign(A2AError.shown("\(error)")) }

        let at = now()
        let deadline = at.addingTimeInterval(min(max(message.deadlineSeconds, 1), 24 * 60 * 60))
        let taskId = message.taskId ?? mintTaskId()
        let correlationId = "corr-\(UUID().uuidString.lowercased())"
        let envelope = A2AEnvelope(
            envelopeId: "iris-\(UUID().uuidString.lowercased())", correlationId: correlationId, taskId: taskId,
            contextId: message.contextId, ts: Self.rfc3339(at),
            from: .init(session: principal, profile: principal), to: .init(session: addressee, profile: addressee),
            payload: .message(A2AMessage(messageId: "msg-\(UUID().uuidString.lowercased())", contextId: message.contextId,
                                         taskId: taskId, parts: message.parts,
                                         metadata: .init(deadline: Self.rfc3339(deadline), queuePolicy: message.queuePolicy))))
        let frame = try A2AWireFrame.bytes(for: PeerSigner(key: key).sign(envelopeBytes: try envelope.signedBytes(),
                                                                          principal: principal, keyId: nil))
        let task: A2ATask = try await transport.rpc(addressee: addressee, method: "message/send",
                                                    params: SendParams(frame: try JSONDecoder().decode(JSONValue.self, from: frame)))
        guard task.id == taskId else { throw A2AError.malformedResponse("the gateway answered for another task") }
        return Sent(task: task, outstanding: OutstandingRequest(addressee: addressee, taskId: taskId, correlationId: correlationId),
                    deadline: deadline)
    }

    /// `<principal>--` and 24 random hex digits: the gateway's identifier grammar (a DNS-1123 label, spec §2.3) with the
    /// prefix its ownership rule (C4) requires of a task the token's principal started. Never a fixed `iris--`: a build
    /// signing as `iris-dev` was refused every task (#1664).
    static func mintTaskId(principal: String) -> String {
        var bytes = [UInt8](repeating: 0, count: 12)
        for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255) }
        return principal + "--" + bytes.map { String(format: "%02x", $0) }.joined()
    }

    func mintTaskId() -> String { Self.mintTaskId(principal: principal) }

    /// A task id `principal` minted: its prefix and exactly 24 lowercase hex digits, so a principal that is a prefix of
    /// another's (`iris` and `iris--dev`) never takes the other's task for its own.
    static func isOwnTaskId(_ id: String, principal: String) -> Bool {
        let prefix = principal + "--"
        guard id.hasPrefix(prefix), A2ATransport.isValidAddressee(id) else { return false }
        let nuid = id.unicodeScalars.dropFirst(prefix.unicodeScalars.count)
        return nuid.count == 24 && nuid.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    func isOwnTaskId(_ id: String) -> Bool { Self.isOwnTaskId(id, principal: principal) }

    // MARK: Stream

    /// Sends `message` and streams the peer's verified events until a terminal one. The gateway doesn't stream a signed
    /// `message/stream` (romar#504), so this is a send and then `tasks/resubscribe` from the task's first event, so an
    /// event the peer published before the resubscribe opened is still read. A drop reconnects from the last frame
    /// decided (verified, or dropped as unverifiable), never past one whose verification couldn't be decided.
    func stream(to addressee: String, _ message: Outbound) -> AsyncThrowingStream<A2AEnvelope, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let sent = try await send(to: addressee, message)
                    try await follow(sent, yield: { continuation.yield($0) })
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Follows a sent task's events to their end. Internal so a test can follow a task it set up itself.
    func follow(_ sent: Sent, yield: (A2AEnvelope) -> Void) async throws {
        do { try await followEvents(sent, yield: yield) } catch let error as A2AStreamError {
            Self.noteDeadline(error, sent, stats: stats)
            throw error
        }
    }

    /// The log's line for a frame of an ask's answer that wasn't verified (#1748). It only observes: what `decide`
    /// returned is acted on as before.
    static func noteUnverified(_ decision: Decision, _ event: A2ATransport.StreamEvent, _ sent: Sent) {
        let bytes = Data(event.data.utf8)
        let (word, reason): (String, String)
        switch decision {
        case .unverified:
            let flat = A2AWireFrame.shape(bytes) == "flat, no identity"
            (word, reason) = ("ignored", flat ? "no signature: the gateway's own status, kept as its claim"
                                              : "the gateway's relay, kept as its claim")
        case .attestation: (word, reason) = ("dropped", "the gateway's own attestation, which claims nothing")
        case .refused(let why, _, _): (word, reason) = ("refused", why)
        case .unsupportedScheme: (word, reason) = ("refused", PeerRejectReason.unsupportedScheme.rawValue)
        default: return
        }
        let kinds = ["status-update": "status", "artifact-update": "artifact", "message": "message"]
        let kind = event.event.map { kinds[$0] ?? "other" } ?? "none"
        A2ALog.unverifiedFrame(.init(taskId: sent.outstanding.taskId, eventId: event.seq.map(String.init) ?? "none",
                                     peer: sent.outstanding.addressee, kind: kind, shape: A2AWireFrame.shape(bytes),
                                     decision: word, reason: reason))
    }

    /// Whether the registry holds an `ed25519:` key for `peer` and no ML-DSA-65 one: a peer pinned before #1672 that
    /// hasn't been re-pinned (#1753). A lookup for the message only; an unreadable registry reads as no.
    static func holdsOnlyLegacyKey(_ registry: PeerKeyRegistry, for peer: String) -> Bool { registry.holdsOnlyLegacyKey(for: peer) }

    /// The log's deadline line for an ask that ended on its deadline: Iris's own bound, or the gateway's word (#1744).
    static func noteDeadline(_ error: A2AStreamError, _ sent: Sent, stats: A2AStats? = nil) {
        let when: String
        switch error {
        case .endedWithoutVerifiedResult(_, let claim) where claim?.reason == "TaskDeadlineExpired",
             .timedOut(_, let claim) where claim?.reason == "TaskDeadlineExpired":
            when = "at the gateway (TaskDeadlineExpired)"
        case .gatewayFailed(let reason) where reason == "TaskDeadlineExpired":
            when = "at the gateway (TaskDeadlineExpired, signed)"
        case .timedOut: when = "with no verified answer"
        default: return
        }
        A2ALog.deadlinePassed(.init(taskId: sent.outstanding.taskId, peer: sent.outstanding.addressee,
                                    deadline: rfc3339(sent.deadline), when: when), stats: stats)
    }

    private func followEvents(_ sent: Sent, yield: (A2AEnvelope) -> Void) async throws {
        let bound = clock.now() + max(0, sent.deadline.timeIntervalSince(now())) + limits.graceSeconds
        let seen = CallSeenSet()
        let verifier = PeerSignatureVerifier(registry: registry, seenSet: seen)
        let verify = verifyOverride ?? { try verifier.verifyAndAdmit($0, context: $1, decode: A2AEnvelope.decode) }
        // Read once per ask: a key pinned mid-ask counts from the next one.
        let gateway = gatewayKey().map { PeerSignatureVerifier(gatewayKey: $0, seenSet: seen) }
        let verifyGateway = gateway.map { g in { try g.verifyAndAdmit($0, context: $1, decode: A2AEnvelope.decode) } }
        var cursor: UInt64?
        var unverified = UnverifiedFrames()
        var reconnects = 0
        var undecided = 0
        // An unsigned final failure was seen since the last verified frame: a hint, not the end (#1761).
        var finalHint = false
        var hinted = false
        while true {
            guard clock.now() < bound else { throw A2AStreamError.timedOut(dropped: unverified.dropped, claim: unverified.claim) }
            var lastWasUnverifiedFinal = false
            var retry = false
            do {
                let events = transport.events(addressee: sent.outstanding.addressee, method: "tasks/resubscribe",
                                              params: TaskParams(id: sent.outstanding.taskId), lastEventId: cursor,
                                              idleSeconds: limits.idleSeconds, boundUptime: bound, clock: clock)
                frames: for try await event in events {
                    let decision = decide(event, outstanding: sent.outstanding, verify: verify, verifyGateway: verifyGateway)
                    Self.noteUnverified(decision, event, sent)
                    switch decision {
                    case .verified(let envelope):
                        cursor = event.seq ?? cursor
                        // Verified progress: the next drop starts a fresh count, so a long task survives periodic cuts (dev-2).
                        undecided = 0
                        reconnects = 0
                        finalHint = false
                        yield(envelope)
                        if Self.isTerminal(envelope) { return }
                        lastWasUnverifiedFinal = false
                    case .unverified(let claim):
                        cursor = event.seq ?? cursor
                        unverified.add(claim, frame: event.data)
                        lastWasUnverifiedFinal = claim?.isFinal == true
                    case .gatewayFailed(let reason):
                        throw A2AStreamError.gatewayFailed(reason: reason)
                    case .redelivered, .attestation:
                        cursor = event.seq ?? cursor
                    case .undecided(let reason):
                        // The cursor stays before this frame, so the reconnect fetches it again.
                        undecided += 1
                        guard undecided <= limits.undecidedRetries else { throw A2AStreamError.undecided(reason) }
                        retry = true
                        break frames
                    case .refused(let reason, let envelopeId, let claimsAddressee):
                        // Still refused either way; only the message differs (#1753). Only for a frame that names the
                        // addressee as its signer: another principal's unknown key isn't the addressee's to re-pin (dev-1).
                        if reason == PeerRejectReason.unknownKey.rawValue, claimsAddressee,
                           Self.holdsOnlyLegacyKey(registry, for: sent.outstanding.addressee) {
                            throw A2AStreamError.staleKey(peer: sent.outstanding.addressee, envelopeId: envelopeId)
                        }
                        throw A2AStreamError.verificationFailed(peer: sent.outstanding.addressee, reason: reason, envelopeId: envelopeId)
                    case .unsupportedScheme(let scheme, let claimsAddressee):
                        throw A2AStreamError.unsupportedScheme(peer: sent.outstanding.addressee, scheme: scheme,
                                                               claimsAddressee: claimsAddressee)
                    case .defect(let message):
                        throw A2AStreamError.implementationDefect(message)
                    }
                }
            } catch A2ATransport.StreamStop.bound {
                throw A2AStreamError.timedOut(dropped: unverified.dropped, claim: unverified.claim)
            } catch A2ATransport.StreamStop.idle {
                // A quiet connection is a dropped one: reconnect below.
            } catch let error as A2AStreamError {
                throw error
            } catch let error as A2AError {
                // A refusal that will be the same next time ends it; a transient one reconnects.
                if case .http(let status, _) = error, status >= 500 || status == 429 {} else { throw error }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // A network error mid-stream: reconnect below.
            }
            if !retry {
                // The server closed with no verified end. An unsigned final failure isn't the end: anyone who can get a
                // frame relayed can write one, so after it the ask keeps trying until its bound, and those closes don't
                // spend its reconnects (#1761).
                if lastWasUnverifiedFinal {
                    finalHint = true
                    if !hinted {
                        hinted = true
                        onHint(unverified.claim, sent.deadline.addingTimeInterval(limits.graceSeconds))
                    }
                }
                if !finalHint {
                    reconnects += 1
                    guard reconnects <= limits.reconnects else {
                        throw A2AStreamError.endedWithoutVerifiedResult(dropped: unverified.dropped, claim: unverified.claim)
                    }
                }
            }
            let waits = limits.backoffSeconds, attempt = max(reconnects + undecided, 1)
            let wait = finalHint && !retry ? limits.hintBackoffSeconds : (waits.isEmpty ? 0 : waits[min(attempt, waits.count) - 1])
            // Never past the bound: the check at the top ends it there.
            try await pause(min(wait, max(0, bound - clock.now())))
        }
    }

    /// What one streamed frame turned out to be.
    enum Decision: Equatable {
        case verified(A2AEnvelope)
        case unverified(A2AUnverifiedClaim?)
        case redelivered
        /// The gateway's own attested flat status: nothing to verify and nothing claimed.
        case attestation
        case undecided(String)
        /// `claimsAddressee`: the frame names the addressee as its signer. Only what it says, as for `unsupportedScheme`.
        case refused(reason: String, envelopeId: String?, claimsAddressee: Bool = false)
        /// Signed under a scheme Iris doesn't verify, named as `A2AWireFrame.schemeName` shows it, and whether the frame
        /// claims to be from the addressee. Nothing is verified yet, so it's only what the frame says (dev-1).
        case unsupportedScheme(scheme: String, claimsAddressee: Bool)
        case defect(String)
        /// A final failure the gateway signed, verified under its pinned key (#1761): the end of the ask. The reason is
        /// the gateway's text.
        case gatewayFailed(String)
    }

    func decide(_ event: A2ATransport.StreamEvent, outstanding: OutstandingRequest,
                verify: (SignedFrameParts, VerificationContext) throws -> A2AEnvelope,
                verifyGateway: ((SignedFrameParts, VerificationContext) throws -> A2AEnvelope)? = nil) -> Decision {
        let parts: SignedFrameParts
        do {
            parts = try A2AWireFrame.parts(from: Data(event.data.utf8))
        } catch FrameDecodeError.missingRequiredField("identity") {
            // A flat envelope with no signature block at all: the gateway's own status. Its claim is kept, labelled
            // unverified. A frame that has an identity but lacks its envelope bytes is refused instead (dev-1).
            return .unverified(A2AUnverifiedClaim(flatFrame: event.data))
        } catch FrameDecodeError.missingRequiredField("envelopeBytes") where A2AWireFrame.isFlatAttestation(Data(event.data.utf8)) {
            // The gateway's attested flat status (its `submitted` echo, and its re-wrap of an unsigned post, which can be
            // final; #1739): dropped with no claim, so a frame that copies the gateway's `verifiedBy` can't end or colour
            // the task. Keep it that way: as a claim it would be the downgrade the no-bytes refusal guards. Any other
            // scheme without bytes is refused.
            return .attestation
        } catch {
            return .refused(reason: A2AError.shown("\(error)"), envelopeId: nil)
        }
        if parts.verifiedBy == PeerSignatureDomain.gatewayVerifiedBy {
            // The gateway's relay of a status (a supervisor's failure, say) is kept as its unverified claim: refusing it
            // would end a good ask on a relayed status, and a claim can never become the result. romar's verifier
            // rejects it (`gateway_attested_rejected`); this stream deliberately doesn't (planner's #1672 ruling).
            return .unverified(A2AUnverifiedClaim(envelopeBytes: parts.envelopeBytes))
        }
        if parts.principal == A2AGatewayKeyStore.principal {
            return decideGateway(parts, outstanding: outstanding, verify: verifyGateway)
        }
        if parts.verifiedBy != PeerSignatureDomain.directVerifiedBy {
            // A peer still on Ed25519, or any scheme Iris doesn't verify: refused by name, so the ask ends saying why
            // rather than as unverifiable frames ignored (romar#563's `unsupported_scheme`).
            return .unsupportedScheme(scheme: A2AWireFrame.schemeName(parts.verifiedBy),
                                      claimsAddressee: parts.principal == outstanding.addressee)
        }
        let context = VerificationContext(selfProfile: principal, channel: .events, outstanding: outstanding, now: now())
        do {
            return .verified(try verify(parts, context))
        } catch let error as PeerVerificationError {
            switch error.reason {
            case .duplicateEnvelopeId: return .redelivered
            case .seenSetUnavailable, .seenSetFull: return .undecided(error.reason.rawValue)
            default: return .refused(reason: error.reason.rawValue, envelopeId: error.envelopeId,
                                     claimsAddressee: parts.principal == outstanding.addressee)
            }
        } catch RegistryError.unavailable {
            return .undecided("the peer key registry couldn't be read")
        } catch let error as VerifierUsageError {
            return .defect(error.message)
        } catch {
            return .refused(reason: A2AError.shown("\(error)"), envelopeId: nil)
        }
    }

    static let terminalStates: Set<String> = ["completed", "failed", "canceled", "rejected"]

    /// A verified status update that ends the task: `final`, or a terminal state even without it (a peer that leaves
    /// `final` out can't hold the stream open past its task).
    /// #1761: a frame that names the gateway as its signer. It ends the ask only as a final failure verified under the
    /// pinned gateway key (romar peer-signature-spec §5.1): `from.profile` the gateway, this ask's task id, and no
    /// correlation id, since the gateway mints its own for a failure nobody asked for. Everything else, a bad signature,
    /// another profile or task, no key pinned, or a frame more than 24 h old or over 60 s in the future (the verifier's
    /// freshness and skew), is only the hint an unsigned failure is. §5.1 offers `tasks/get` as a fallback for a stale
    /// one; it isn't used: an ask's bound is at most 24 h and 30 s, so a stale signed failure on a live ask is a replay,
    /// and `tasks/get`'s answer is unsigned, so the bound decides as it does for any hint.
    func decideGateway(_ parts: SignedFrameParts, outstanding: OutstandingRequest,
                       verify: ((SignedFrameParts, VerificationContext) throws -> A2AEnvelope)?) -> Decision {
        let claim = A2AUnverifiedClaim(envelopeBytes: parts.envelopeBytes)
        guard parts.verifiedBy == PeerSignatureDomain.directVerifiedBy, let verify else { return .unverified(claim) }
        let bound = OutstandingRequest(addressee: A2AGatewayKeyStore.principal, taskId: outstanding.taskId, correlationId: nil)
        let context = VerificationContext(selfProfile: principal, channel: .events, outstanding: bound, now: now())
        do {
            let envelope = try verify(parts, context)
            guard case .statusUpdate(let update) = envelope.payload, update.isFinal, update.status.state == "failed" else {
                return .unverified(claim)
            }
            return .gatewayFailed(claim?.reason ?? "no reason given")
        } catch let error as PeerVerificationError where error.reason == .duplicateEnvelopeId {
            return .redelivered
        } catch {
            return .unverified(claim)
        }
    }

    static func isTerminal(_ envelope: A2AEnvelope) -> Bool {
        guard case .statusUpdate(let update) = envelope.payload else { return false }
        return update.isFinal || terminalStates.contains(update.status.state)
    }

    // MARK: Get, cancel

    /// The gateway's record of a task Iris started (unsigned).
    func get(_ taskId: String, at addressee: String) async throws -> A2ATask {
        guard isOwnTaskId(taskId) else { throw A2AError.malformedResponse("\"\(A2AError.shown(taskId))\" isn't a task Iris started") }
        return try await transport.rpc(addressee: addressee, method: "tasks/get", params: TaskParams(id: taskId))
    }

    /// Asks the gateway to cancel a task Iris started; the answer is its record (unsigned).
    func cancel(_ taskId: String, at addressee: String) async throws -> A2ATask {
        guard isOwnTaskId(taskId) else { throw A2AError.malformedResponse("\"\(A2AError.shown(taskId))\" isn't a task Iris started") }
        return try await transport.rpc(addressee: addressee, method: "tasks/cancel", params: TaskParams(id: taskId))
    }

    // MARK: Pieces

    private struct SendParams: Encodable, Sendable { let frame: JSONValue }
    private struct TaskParams: Encodable, Sendable { let id: String }

    private struct UnverifiedFrames {
        var dropped = A2ADroppedFrames()
        var claim: A2AUnverifiedClaim?
        /// `frame` as it came, for its kind (#1751): the gateway's own unsigned status, or its relay of one.
        mutating func add(_ claim: A2AUnverifiedClaim?, frame: String) {
            let bytes = Data(frame.utf8)
            if A2AWireFrame.shape(bytes) == "flat, no identity" {
                dropped.unsigned += 1
            } else if (try? A2AWireFrame.parts(from: bytes))?.verifiedBy == PeerSignatureDomain.gatewayVerifiedBy {
                dropped.relayed += 1
            } else {
                // #1761: signed in the gateway's name but not its verified failure for this ask (`decideGateway`).
                dropped.named += 1
            }
            if let claim { self.claim = claim }
        }
    }

    static func rfc3339(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: date)
    }

    /// A wait on a dispatch timer rather than `Task.sleep` (Invariant 4), ended early by cancellation.
    @Sendable static func dispatchPause(_ seconds: Double) async throws {
        guard seconds > 0 else { try Task.checkCancellation(); return }
        let gate = PauseGate()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (resume: CheckedContinuation<Void, Error>) in
                gate.arm(resume)
                DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { gate.fire(nil) }
            }
        } onCancel: {
            gate.fire(CancellationError())
        }
    }

    private final class PauseGate: @unchecked Sendable {
        private let lock = NSLock()
        private var resume: CheckedContinuation<Void, Error>?
        private var early: Error??

        func arm(_ resume: CheckedContinuation<Void, Error>) {
            let fired: Error?? = lock.withLock {
                if let early { return early }
                self.resume = resume
                return nil
            }
            if let fired { if let error = fired { resume.resume(throwing: error) } else { resume.resume() } }
        }

        func fire(_ error: Error?) {
            let pending: CheckedContinuation<Void, Error>? = lock.withLock {
                guard let resume else { if early == nil { early = .some(error) }; return nil }
                self.resume = nil
                return resume
            }
            guard let pending else { return }
            if let error { pending.resume(throwing: error) } else { pending.resume() }
        }
    }
}

/// This call's own replay record: every envelope id the stream has admitted, per peer. A frame replayed from another
/// call is already refused by the binding (`events_request_mismatch`: another task), so a set per call is enough.
final class CallSeenSet: SeenSetStore, @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [String: Set<String>] = [:]

    func admit(peer: String, envelopeId: String, retainUntil: Date, maxPerPeer: Int, now: Date) throws -> AdmitResult {
        try lock.withLock {
            var ids = seen[peer, default: []]
            if ids.contains(envelopeId) { return .duplicate }
            guard ids.count < maxPerPeer else { throw SeenSetStoreError.full }
            ids.insert(envelopeId)
            seen[peer] = ids
            return .fresh
        }
    }
}

/// What a frame Iris couldn't verify said about the task: the gateway's own state and reason (e.g. `failed`,
/// `TaskDeadlineExpired`). Never the task's result: whoever relays frames can write this.
struct A2AUnverifiedClaim: Sendable, Equatable {
    let state: String
    let reason: String?
    let isFinal: Bool

    init(state: String, reason: String?, isFinal: Bool) {
        self.state = state
        self.reason = reason
        self.isFinal = isFinal
    }

    /// From a flat (unsigned) frame's text, or nil when it says nothing about a status.
    init?(flatFrame text: String) { self.init(envelopeBytes: Data(text.utf8)) }

    init?(envelopeBytes: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: envelopeBytes) as? [String: Any],
              let payload = object["payload"] as? [String: Any],
              let status = payload["status"] as? [String: Any],
              let state = status["state"] as? String else { return nil }
        let parts = (status["message"] as? [String: Any])?["parts"] as? [[String: Any]]
        let text = parts?.compactMap { $0["text"] as? String }.first
        self.init(state: A2AError.shown(state), reason: text.map(A2AError.shown), isFinal: payload["final"] as? Bool ?? false)
    }

    /// How it's shown: always marked as the gateway's unverified word.
    var shown: String { "\(state)\(reason.map { ": \($0)" } ?? "") (the gateway's claim, unverified)" }
}

/// The frames an ask ignored because none of them could be verified, by kind (#1751), so its error says what they were
/// rather than "N unverifiable frames". Every kind is the gateway's, or claims to be: a frame signed under a scheme this Iris doesn't
/// verify is refused by name (`unsupportedScheme`), never counted here.
struct A2ADroppedFrames: Sendable, Equatable {
    /// The gateway's own status, with no signature block.
    var unsigned = 0
    /// The gateway's relay of a status (`verifiedBy: a2a-gateway`, with envelope bytes).
    var relayed = 0
    /// A frame signed as `a2a-gateway` that isn't its verified failure for this ask (#1761).
    var named = 0

    init(unsigned: Int = 0, relayed: Int = 0, named: Int = 0) {
        self.unsigned = unsigned
        self.relayed = relayed
        self.named = named
    }

    var count: Int { unsigned + relayed + named }

    /// "1 status signed as the gateway, 1 gateway relay and 2 unsigned gateway statuses", nil when there were none. The
    /// unusual kinds lead: a frame signed as the gateway, then a relay, then the gateway's own unsigned status, whose
    /// claim the error already shows as its last status (#1797).
    var shown: String? {
        let parts = [(named, "status signed as the gateway", "statuses signed as the gateway"), (relayed, "gateway relay", "gateway relays"),
                     (unsigned, "unsigned gateway status", "unsigned gateway statuses")]
            .filter { $0.0 > 0 }.map { "\($0.0) \($0.0 == 1 ? $0.1 : $0.2)" }
        guard let last = parts.last else { return nil }
        return parts.count == 1 ? last : parts.dropLast().joined(separator: ", ") + " and " + last
    }
}

/// A peer's agent card as the gateway serves it: unsigned, so its fields are the gateway's word for the peer.
struct A2AAgentCard: Codable, Sendable, Equatable {
    struct Capabilities: Codable, Sendable, Equatable {
        let streaming: Bool?
        let pushNotifications: Bool?
    }
    let name: String
    let description: String?
    let url: String?
    let version: String?
    let protocolVersion: String?
    let defaultInputModes: [String]?
    let defaultOutputModes: [String]?
    let capabilities: Capabilities?
}

enum A2AClientError: Error, Equatable, LocalizedError {
    /// No message was sent: Iris couldn't sign it.
    case cannotSign(String)

    var errorDescription: String? {
        switch self {
        case .cannotSign(let why): "Iris didn't send the A2A message: it couldn't sign it (\(why))."
        }
    }
}

/// How a streamed answer ended, when it didn't end with a verified terminal event.
enum A2AStreamError: Error, Equatable, LocalizedError {
    /// A frame signed for this call failed verification; nothing after it is read.
    case verificationFailed(peer: String, reason: String, envelopeId: String?)
    /// `unknown_key` from a peer whose only key here is its old Ed25519 one: refused like any other (#1753).
    case staleKey(peer: String, envelopeId: String?)
    /// A frame signed under a scheme this Iris doesn't verify (`unsupported_scheme`): a peer still on Ed25519 (#1672).
    /// `claimsAddressee` false: the frame names another signer, so it isn't blamed on the peer.
    case unsupportedScheme(peer: String, scheme: String, claimsAddressee: Bool)
    /// The stream closed with no verified end. `claim` is the last unverified status the gateway relayed.
    case endedWithoutVerifiedResult(dropped: A2ADroppedFrames, claim: A2AUnverifiedClaim?)
    /// The task's deadline (and its grace) passed with no verified end.
    case timedOut(dropped: A2ADroppedFrames, claim: A2AUnverifiedClaim?)
    /// A final failure the gateway signed, verified under the pinned gateway key (#1761).
    case gatewayFailed(reason: String)
    /// A frame's verification couldn't be decided after every retry (an unreadable key registry, a full seen set).
    case undecided(String)
    /// A bug in Iris's own call to the verifier: reported as that, never as something the peer did.
    case implementationDefect(String)

    var errorDescription: String? {
        switch self {
        case .verificationFailed(let peer, let reason, _):
            "\(peer)'s answer failed verification (\(reason)), so Iris stopped reading it; none of it is trusted."
        case .staleKey(let peer, _):
            "\(peer)'s answer is signed with a key this Iris doesn't have: the key you have for \(peer) is its old Ed25519 one. Use Add New Key… on \(peer)'s row in Settings → Integrations → A2A peers to replace it with \(peer)'s new key. Iris stopped reading the answer; none of it is trusted."
        case .unsupportedScheme(let peer, let scheme, true):
            "\(peer) signs with \(scheme); this Iris verifies only ML-DSA-65 (the peer needs to upgrade). Iris stopped reading its answer; none of it is trusted."
        case .unsupportedScheme(let peer, let scheme, false):
            "A frame on \(peer)'s answer is signed with \(scheme), which this Iris doesn't verify (only ML-DSA-65). Iris stopped reading the answer; none of it is trusted."
        case .endedWithoutVerifiedResult(let dropped, let claim):
            "The answer ended without a verified result" + Self.note(dropped, claim)
        case .timedOut(let dropped, let claim):
            "No verified answer arrived before the task's deadline" + Self.note(dropped, claim)
        case .gatewayFailed(let reason):
            "The gateway ended the task: \(A2AError.shown(reason)) (signed by the gateway)."
        case .undecided(let why): "Iris couldn't check the answer's signature (\(why)), so it stopped reading."
        case .implementationDefect(let message): "An Iris bug stopped the A2A stream: \(message)"
        }
    }

    private static func note(_ dropped: A2ADroppedFrames, _ claim: A2AUnverifiedClaim?) -> String {
        var text = "."
        if let kinds = dropped.shown { text = "; \(kinds) ignored." }
        if let claim { text += " Last status: \(claim.shown)." }
        return text
    }
}
