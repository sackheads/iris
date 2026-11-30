import Foundation

/// #931 B1: which task a delivery is, read the way the gateway read it. The gateway keys its pending ack by the task id
/// its own Go parse found (`routingEnvelopeFromRaw`, then `CheckSubjectAgreement` against the NATS subject,
/// `iris_relay.go`), and Iris has to ack that id inside 5 s or be signed off. Go's `encoding/json` fills a struct field
/// from every key equal to its name under Go's case folding, the last one winning; `JSONSerialization` takes the exact
/// key and the first duplicate. One frame read both ways could name two tasks, so Iris acks the wrong one and is signed
/// off (dev-2's review). This reader is Go's rule, for the few fields the route needs and nothing else.
enum A2AGatewayRoute {
    /// The routing fields of a delivered frame, as the gateway decoded them: a detached frame's (`envelopeBytes`) inner
    /// envelope, or a flat one's own top level. Nil when there's no task id or envelope id the gateway could have
    /// routed (it drops such a frame before delivering it).
    static func fields(ofDelivery bytes: Data) -> (taskId: String, envelopeId: String, correlationId: String?, contextId: String?)? {
        guard let outer = members(of: bytes) else { return nil }
        var envelope = outer
        // `isDetachedFrame`: a non-empty `envelopeBytes`, matched as Go matches it.
        if let encoded = last("envelopeBytes", in: outer), !encoded.isEmpty {
            guard let inner = Data(base64Encoded: encoded), let decoded = members(of: inner) else { return nil }
            envelope = decoded
        }
        guard let taskId = last("taskId", in: envelope), let envelopeId = last("envelopeId", in: envelope) else { return nil }
        return (taskId, envelopeId, last("correlationId", in: envelope), last("contextId", in: envelope))
    }

    /// The value Go's `encoding/json` would put in a string field `name`: the last top-level key equal to it under
    /// Go's folding with a string value. A matching `null` leaves Go's field as the earlier string was (dev-1), which is
    /// what skipping it does. A matching key with any other value makes Go's `Unmarshal` fail outright, and the relay
    /// acks and drops that frame at NATS (`routingEnvelopeFromRaw`), so it never reaches Iris (dev-2).
    static func last(_ name: String, in members: [(key: String, value: String?)]) -> String? {
        // Scalar for scalar, as Go compares bytes: `String ==` would also count canonical equivalents as equal (the Kelvin
        // sign is canonically `K`), which is Go's answer here only by accident.
        let folded = Array(fold(name).unicodeScalars)
        return members.last { Array(fold($0.key).unicodeScalars) == folded && $0.value != nil }?.value ?? nil
    }

    /// Go's `foldName` (romar builds with Go 1.27; this is the 1.21+ code): ASCII letters uppercased, any other scalar
    /// mapped to the smallest member of its simple case-fold orbit. The only non-ASCII scalars whose orbit reaches an ASCII letter are the Kelvin sign (K) and the long s (S);
    /// every other scalar is left as it is, which can't equal an ASCII name either way.
    static func fold(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map { scalar -> Unicode.Scalar in
            switch scalar.value {
            case 0x61...0x7A: Unicode.Scalar(scalar.value - 0x20)!
            case 0x212A: "K"
            case 0x17F: "S"
            default: scalar
            }
        }))
    }

    /// An object's top-level members in document order, duplicates kept, each key unescaped and a string value
    /// unescaped (nil for any other value). Nil when the bytes aren't one JSON object.
    static func members(of bytes: Data) -> [(key: String, value: String?)]? {
        var scanner = Scanner(bytes: [UInt8](bytes))
        return scanner.object()
    }

    private struct Scanner {
        let bytes: [UInt8]
        var at = 0

        mutating func object() -> [(key: String, value: String?)]? {
            space()
            guard take(UInt8(ascii: "{")) else { return nil }
            var members: [(key: String, value: String?)] = []
            space()
            if take(UInt8(ascii: "}")) { return end() ? members : nil }
            while true {
                space()
                guard let key = string() else { return nil }
                space()
                guard take(UInt8(ascii: ":")) else { return nil }
                space()
                if peek == UInt8(ascii: "\"") {
                    guard let value = string() else { return nil }
                    members.append((key, value))
                } else {
                    guard skipValue(depth: 0) else { return nil }
                    members.append((key, nil))
                }
                space()
                if take(UInt8(ascii: ",")) { continue }
                guard take(UInt8(ascii: "}")) else { return nil }
                return end() ? members : nil
            }
        }

        private var peek: UInt8? { at < bytes.count ? bytes[at] : nil }

        private mutating func take(_ byte: UInt8) -> Bool {
            guard peek == byte else { return false }
            at += 1
            return true
        }

        private mutating func space() {
            while let b = peek, b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { at += 1 }
        }

        private mutating func end() -> Bool { space(); return at == bytes.count }

        /// One JSON string, unescaped by `JSONSerialization` from its exact token.
        private mutating func string() -> String? {
            let start = at
            guard take(UInt8(ascii: "\"")) else { return nil }
            while let b = peek {
                at += 1
                if b == UInt8(ascii: "\\") { at += 1; continue }
                if b == UInt8(ascii: "\"") {
                    let token = Data([UInt8(ascii: "[")] + bytes[start..<at] + [UInt8(ascii: "]")])
                    return (try? JSONSerialization.jsonObject(with: token) as? [String])?.first
                }
            }
            return nil
        }

        private mutating func skipValue(depth: Int) -> Bool {
            guard depth < 64, let b = peek else { return false }
            switch b {
            case UInt8(ascii: "\""): return string() != nil
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                let close = b == UInt8(ascii: "{") ? UInt8(ascii: "}") : UInt8(ascii: "]")
                at += 1
                space()
                if take(close) { return true }
                while true {
                    space()
                    if close == UInt8(ascii: "}") {
                        guard string() != nil else { return false }
                        space()
                        guard take(UInt8(ascii: ":")) else { return false }
                        space()
                    }
                    guard skipValue(depth: depth + 1) else { return false }
                    space()
                    if take(UInt8(ascii: ",")) { continue }
                    return take(close)
                }
            default:
                // A number, true, false or null: up to the next delimiter.
                let start = at
                while let c = peek, !(c == UInt8(ascii: ",") || c == UInt8(ascii: "}") || c == UInt8(ascii: "]")
                                      || c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D) { at += 1 }
                return at > start
            }
        }
    }
}
