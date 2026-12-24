import Foundation

/// #931 A2b: the owner's typed `/a2a` commands.
/// `/a2a card <peer>` shows a peer's card as the gateway serves it; `/a2a ask <peer> <text>` sends a signed message
/// and shows the peer's verified answer as it streams. Their output is display-only (`emitCommandOutput`), so no
/// model reads a peer's words through this conversation's history. The model's own way to ask a peer is `ask_peer`
/// (`AskPeerTool`, #1888), whose answer is guarded tool output.
enum A2ACommand: Equatable {
    case help
    case card(peer: String)
    /// `file` is the owner's path as typed (#931 A3), checked when the command runs.
    case ask(peer: String, text: String, file: String? = nil)
    case invalid(String)

    static let usage = "Usage: `/a2a card <peer>` or `/a2a ask <peer> [--file <path>] <message>`; quote a path with spaces."

    /// `text` is the whole command, starting `/a2a`.
    static func parse(_ text: String) -> A2ACommand {
        let rest = text.dropFirst("/a2a".count).trimmingCharacters(in: .whitespaces)
        guard !rest.isEmpty else { return .help }
        let words = rest.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true).map(String.init)
        guard words.count >= 2 else { return words.first == "help" ? .help : .invalid(usage) }
        let peer = words[1]
        guard A2ATransport.isValidAddressee(peer) else {
            return .invalid("\"\(A2AError.shown(peer))\" isn't a peer name: lowercase letters, digits and dashes.")
        }
        switch words[0] {
        case "card": return words.count == 2 ? .card(peer: peer) : .invalid(usage)
        case "ask":
            var message = words.count == 3 ? words[2].trimmingCharacters(in: .whitespacesAndNewlines) : ""
            var file: String?
            if message == "--file" || message.hasPrefix("--file ") {
                guard let (path, rest) = Self.path(after: message.dropFirst("--file".count)) else {
                    return .invalid("Which file? \(usage)")
                }
                file = path
                message = rest
            }
            return message.isEmpty ? .invalid("What should Iris ask \(peer)? \(usage)") : .ask(peer: peer, text: message, file: file)
        default: return .invalid(usage)
        }
    }

    /// The path at the start of `text` (a word, or a double-quoted run) and what follows it, trimmed.
    private static func path(after text: Substring) -> (String, String)? {
        let text = text.drop { $0 == " " }
        if text.first == "\"" {
            let body = text.dropFirst()
            guard let close = body.firstIndex(of: "\"") else { return nil }
            let path = String(body[..<close])
            return path.isEmpty ? nil : (path, body[body.index(after: close)...].trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let path = text.prefix { $0 != " " }
        return path.isEmpty ? nil : (String(path), text.dropFirst(path.count).trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

/// How `/a2a` output reads. Every header line is Iris's own (the peer's name as typed, what was verified, the task Iris
/// minted); a peer's words only ever appear quoted below one, each line behind `│`, so no peer text can pass for a
/// header (planner, A2b).
enum A2ARender {
    static let quoteMark = "  │ "
    /// What a peer's text shows at most, per event.
    static let shownLimit = 32 * 1024
    /// How many of an answer's events are shown before the rest are summarized; its end always is.
    static let eventLimit = 100

    static func header(peer: String, _ parts: [String]) -> String {
        (["A2A", peer] + parts).joined(separator: " · ")
    }

    /// `text` as a quote: control characters but tab removed, each line behind the mark, cut at `shownLimit`.
    static func quoted(_ text: String) -> String {
        var cleaned = String(String.UnicodeScalarView(text.unicodeScalars.filter {
            $0 == "\n" || $0 == "\t" || !CharacterSet.controlCharacters.contains($0)
        }))
        var cut = false
        if cleaned.utf8.count > shownLimit {
            cleaned = String(decoding: Data(cleaned.utf8).prefix(shownLimit), as: UTF8.self)
            cut = true
        }
        // Every line break counts, U+2028 and U+2029 included, or a peer line could start at the margin (dev-1).
        let lines = cleaned.components(separatedBy: .newlines).map { quoteMark + $0 }
        return lines.joined(separator: "\n") + (cut ? "\n" + quoteMark + "… (cut at \(shownLimit / 1024) KiB)" : "")
    }

    /// #1804: how an ask ended, with what was said quoted under Iris's header: the peer's verified terminal status
    /// (`completed`, `failed`, `canceled`, `rejected`) or result, a file it sent, or the ask stopped with its reason (the
    /// gateway's signed `IrisOffline`, a token mismatch). So is an `input-required` with a message, final or not: a peer's
    /// question, or Iris's notice that the task waits on its owner's approval (#1807). The transcript gives one a group
    /// of its own, so it shows whole instead of as one cut line of a collapsed run. A `working` update, whatever it says,
    /// stays in the run.
    static func isOutcome(_ text: String) -> Bool {
        let lines = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        guard lines.count == 2, lines[1].hasPrefix(quoteMark) else { return false }
        // Iris's header: "A2A", the peer, then its parts.
        let parts = lines[0].components(separatedBy: " · ")
        guard parts.count >= 3, parts[0] == "A2A" else { return false }
        if parts.dropFirst(2).elementsEqual(["stopped"]) { return true }
        guard parts.count >= 5, parts[2] == "signed, verified" else { return false }
        return A2AClient.terminalStates.contains(parts[4]) || ["input-required", "result", "file stored"].contains(parts[4])
    }

    /// A status word from the peer, as the header may show it: the A2A states' own spelling, else "an unknown state".
    static func state(_ raw: String) -> String {
        raw.wholeMatch(of: /[a-z][a-z-]{0,31}/) != nil ? raw : "an unknown state"
    }

    /// One verified event: Iris's header, and what the peer said quoted under it.
    static func event(_ envelope: A2AEnvelope, peer: String, principal: String) -> String {
        let task = envelope.taskId.flatMap { A2AClient.isOwnTaskId($0, principal: principal) ? "task \($0)" : nil } ?? "task ?"
        switch envelope.payload {
        case .statusUpdate(let update):
            let head = header(peer: peer, ["signed, verified", task, state(update.status.state)])
            let said = update.status.message.map { text(of: $0.parts) } ?? ""
            return said.isEmpty ? head : head + "\n" + quoted(said)
        case .artifactUpdate(let update):
            // A result's files are stored and shown on their own line (`fileStored`), not here.
            let said = update.artifact.parts.filter { if case .file = $0 { false } else { true } }
            return header(peer: peer, ["signed, verified", task, "result"]) + "\n" + quoted(text(of: said))
        default:
            return header(peer: peer, ["signed, verified", task, "an event Iris doesn't show"])
        }
    }

    /// An artifact frame of file parts only: a file (or one chunk of one), shown once it's whole and stored, not per frame.
    static func isFileOnly(_ envelope: A2AEnvelope) -> Bool {
        guard case .artifactUpdate(let update) = envelope.payload, !update.artifact.parts.isEmpty else { return false }
        return update.artifact.parts.allSatisfy { if case .file = $0 { true } else { false } }
    }

    /// What Iris sent with the ask: the owner's own file, by its name and size.
    static func fileSent(peer: String, name: String, bytes: Int, inline: Bool) -> String {
        header(peer: peer, ["sending file", name, ArtifactError.size(Int64(bytes)), inline ? "inline" : "via the gateway's object store"])
    }

    /// A peer's file, whole, checked and stored: Iris's line with its link and size, and the peer's name for it quoted.
    /// Never its bytes.
    static func fileStored(_ side: ArtifactSidecar, peer: String, taskId: String) -> String {
        header(peer: peer, ["signed, verified", "task \(taskId)", "file stored", ArtifactURI.string(side.sha256), ArtifactError.size(Int64(side.size))])
            + "\n" + quoted(side.name)
    }

    static func card(_ card: A2AAgentCard, peer: String) -> String {
        var lines = ["name: \(card.name)"]
        if let description = card.description { lines.append("description: \(description)") }
        if let version = card.version { lines.append("version: \(version)") }
        if let streaming = card.capabilities?.streaming { lines.append("streaming: \(streaming ? "yes" : "no")") }
        return header(peer: peer, ["card", "as the gateway serves it, unsigned"]) + "\n" + quoted(lines.joined(separator: "\n"))
    }

    /// #1761 (the minder's review): the ask's one progress line after an unsigned failure, which no longer ends it. The
    /// claim is shown as the gateway's word, unverified, with when the ask gives up; Stop ends it sooner.
    static func hint(_ claim: A2AUnverifiedClaim?, peer: String, until: String) -> String {
        let said = claim.map { "\($0.state)\($0.reason.map { ": \($0)" } ?? "")" } ?? "the task failed"
        return header(peer: peer, ["waiting"]) + "\n" + quoted("The gateway says \(said) (unverified). Waiting until \(until) for a verified answer; Stop gives up now.")
    }

    /// Quoted too: the reason can carry the gateway's unverified claim, which whoever relays frames can write (dev-1).
    static func failure(_ error: Error, peer: String, principal: String? = nil) -> String {
        var why = (error as? LocalizedError)?.errorDescription ?? A2AError.shown("\(error)")
        if let principal, let hint = tokenMismatch(error, principal: principal) { why += "\n" + hint }
        return header(peer: peer, ["stopped"]) + "\n" + quoted(why)
    }

    /// #1664 (dev-1's review): the gateway's ownership 403 means its token is for another principal than the one this
    /// Iris signs as. Says which, when the gateway's name is one a principal can be; nil otherwise.
    static func tokenMismatch(_ error: Error, principal: String) -> String? {
        let lead = "taskId does not belong to principal "
        guard case A2AError.http(403, let message) = error, message.hasPrefix(lead) else { return nil }
        let owner = String(message.dropFirst(lead.count))
        guard owner != principal, A2AIdentity.isValidPrincipal(owner) else { return nil }
        return "The gateway token is for \(owner), but this Iris signs as \(principal) (Settings → Integrations → A2A peer key). "
            + "Use a token for \(principal), or set the principal to \(owner)."
    }

    /// Also `ask_peer`'s envelope-to-text step (#1888).
    static func text(of parts: [A2APart]) -> String {
        parts.map { part in
            switch part {
            case .text(let text): return text
            case .data(let value): return (try? String(decoding: JSONEncoder().encode(value), as: UTF8.self)) ?? "(data)"
            case .file(let file): return "[file \(file.name ?? "unnamed")\(file.mimeType.map { ", \($0)" } ?? ""), not downloaded]"
            }
        }.joined(separator: "\n")
    }
}

extension A2AClient {
    /// The client as Settings configured it: the guarded gateway URL and its token, this build's principal and key,
    /// and the peers pinned in Settings.
    static func live(config: ConfigManager = .shared, keychain: KeychainManager = .shared, paths: IrisPaths = .default) throws -> A2AClient {
        let transport = try A2AConfig.transport(config: config, keychain: keychain)
        let store = IrisSigningKeyStore.app(config: config, paths: paths)
        var client = A2AClient(transport: transport, principal: config.a2aPrincipal, signingKey: { try store.loadOrCreate() },
                               registry: PeerKeyRegistry(paths: paths))
        let gateway = A2AGatewayKeyStore(keychain: keychain)
        client.gatewayKey = { gateway.publicKey() }
        return client
    }
}
