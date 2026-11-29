import Foundation

/// #931 A2b: the owner's typed `/a2a` commands, the only way into the A2A client in Milestone A (F1: no model tool).
/// `/a2a card <peer>` shows a peer's card as the gateway serves it; `/a2a ask <peer> <text>` sends a signed message
/// and shows the peer's verified answer as it streams. Their output is display-only (`emitCommandOutput`), so no
/// model reads a peer's words through this conversation's history.
enum A2ACommand: Equatable {
    case help
    case card(peer: String)
    case ask(peer: String, text: String)
    case invalid(String)

    static let usage = "Usage: `/a2a card <peer>` or `/a2a ask <peer> <message>`."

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
            let message = words.count == 3 ? words[2].trimmingCharacters(in: .whitespacesAndNewlines) : ""
            return message.isEmpty ? .invalid("What should Iris ask \(peer)? \(usage)") : .ask(peer: peer, text: message)
        default: return .invalid(usage)
        }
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

    /// A status word from the peer, as the header may show it: the A2A states' own spelling, else "an unknown state".
    static func state(_ raw: String) -> String {
        raw.wholeMatch(of: /[a-z][a-z-]{0,31}/) != nil ? raw : "an unknown state"
    }

    /// One verified event: Iris's header, and what the peer said quoted under it.
    static func event(_ envelope: A2AEnvelope, peer: String) -> String {
        let task = envelope.taskId.flatMap { A2AClient.isIrisTaskId($0) ? "task \($0)" : nil } ?? "task ?"
        switch envelope.payload {
        case .statusUpdate(let update):
            let head = header(peer: peer, ["signed, verified", task, state(update.status.state)])
            let said = update.status.message.map { text(of: $0.parts) } ?? ""
            return said.isEmpty ? head : head + "\n" + quoted(said)
        case .artifactUpdate(let update):
            return header(peer: peer, ["signed, verified", task, "result"]) + "\n" + quoted(text(of: update.artifact.parts))
        default:
            return header(peer: peer, ["signed, verified", task, "an event Iris doesn't show"])
        }
    }

    static func card(_ card: A2AAgentCard, peer: String) -> String {
        var lines = ["name: \(card.name)"]
        if let description = card.description { lines.append("description: \(description)") }
        if let version = card.version { lines.append("version: \(version)") }
        if let streaming = card.capabilities?.streaming { lines.append("streaming: \(streaming ? "yes" : "no")") }
        return header(peer: peer, ["card", "as the gateway serves it, unsigned"]) + "\n" + quoted(lines.joined(separator: "\n"))
    }

    /// Quoted too: the reason can carry the gateway's unverified claim, which whoever relays frames can write (dev-1).
    static func failure(_ error: Error, peer: String) -> String {
        let why = (error as? LocalizedError)?.errorDescription ?? A2AError.shown("\(error)")
        return header(peer: peer, ["stopped"]) + "\n" + quoted(why)
    }

    private static func text(of parts: [A2APart]) -> String {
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
        return A2AClient(transport: transport, principal: config.a2aPrincipal, signingKey: { try store.loadOrCreate() },
                         registry: PeerKeyRegistry(paths: paths))
    }
}
