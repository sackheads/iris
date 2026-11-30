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
            guard let inner = goBase64(encoded), let decoded = members(of: inner) else { return nil }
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

    /// Go's `encoding/json` limits, for the three places a strict reader would fail where Go doesn't (#1529 round 3, the
    /// planner's ruling; any further divergence is #1531's, romar naming the task outside the frame).
    static let maxDepth = 10_000

    /// `base64.StdEncoding.DecodeString` skips `\r` and `\n` (`envelopeBytes` is a Go `string`); nothing else is
    /// tolerated, as in Go.
    static func goBase64(_ text: String) -> Data? {
        // By scalar: `"\r\n"` is one `Character` (a grapheme cluster), which a character filter wouldn't drop.
        Data(base64Encoded: String(String.UnicodeScalarView(text.unicodeScalars.filter { $0 != "\r" && $0 != "\n" })))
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
                guard let key = string(decode: true) else { return nil }
                space()
                guard take(UInt8(ascii: ":")) else { return nil }
                space()
                if peek == UInt8(ascii: "\"") {
                    guard let value = string(decode: true) else { return nil }
                    members.append((key, value))
                } else {
                    guard skipValue() else { return nil }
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

        /// One JSON string. Decoded as Go decodes one: escapes applied, a lone surrogate (`\ud800`) and invalid UTF-8
        /// each become U+FFFD rather than failing the frame. With `decode` false it's only skipped.
        private mutating func string(decode: Bool) -> String? {
            guard take(UInt8(ascii: "\"")) else { return nil }
            var raw: [UInt8] = []
            var scalars: [Unicode.Scalar] = []
            func flush() { if !raw.isEmpty { scalars += String(decoding: raw, as: UTF8.self).unicodeScalars; raw = [] } }
            while let b = peek {
                at += 1
                switch b {
                case UInt8(ascii: "\""):
                    guard decode else { return "" }
                    flush()
                    return String(String.UnicodeScalarView(scalars))
                case UInt8(ascii: "\\"):
                    guard let e = peek else { return nil }
                    at += 1
                    guard decode else { if e == UInt8(ascii: "u") { at += 4 }; continue }
                    switch e {
                    case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): raw.append(e)
                    case UInt8(ascii: "b"): raw.append(0x08)
                    case UInt8(ascii: "f"): raw.append(0x0C)
                    case UInt8(ascii: "n"): raw.append(0x0A)
                    case UInt8(ascii: "r"): raw.append(0x0D)
                    case UInt8(ascii: "t"): raw.append(0x09)
                    case UInt8(ascii: "u"):
                        guard let unit = hex4() else { return nil }
                        flush()
                        if (0xD800..<0xDC00).contains(unit), bytes.count >= at + 6, bytes[at] == UInt8(ascii: "\\"),
                           bytes[at + 1] == UInt8(ascii: "u") {
                            let save = at
                            at += 2
                            if let low = hex4(), (0xDC00..<0xE000).contains(low),
                               let pair = Unicode.Scalar(0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00)) {
                                scalars.append(pair)
                                continue
                            }
                            at = save
                        }
                        scalars.append(Unicode.Scalar(unit) ?? "\u{FFFD}")
                    default: return nil
                    }
                default:
                    guard b >= 0x20 else { return nil }
                    if decode { raw.append(b) }
                }
            }
            return nil
        }

        private mutating func hex4() -> UInt32? {
            guard at + 4 <= bytes.count, let value = UInt32(String(decoding: bytes[at..<(at + 4)], as: UTF8.self), radix: 16)
            else { return nil }
            at += 4
            return value
        }

        /// One value of any kind, skipped without recursion, to Go's nesting limit: a recursive skip that deep would
        /// overflow a pool thread's stack.
        private mutating func skipValue() -> Bool {
            var closers: [UInt8] = []
            while true {
                space()
                guard let b = peek else { return false }
                switch b {
                case UInt8(ascii: "\""):
                    guard string(decode: false) != nil else { return false }
                case UInt8(ascii: "{"), UInt8(ascii: "["):
                    at += 1
                    closers.append(b == UInt8(ascii: "{") ? UInt8(ascii: "}") : UInt8(ascii: "]"))
                    guard closers.count <= A2AGatewayRoute.maxDepth else { return false }
                    space()
                    if take(closers.last!) { closers.removeLast(); break }
                    if closers.last == UInt8(ascii: "}") { guard key() else { return false } }
                    continue
                default:
                    // A number, true, false or null: up to the next delimiter.
                    let start = at
                    while let c = peek, !(c == UInt8(ascii: ",") || c == UInt8(ascii: "}") || c == UInt8(ascii: "]")
                                          || c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D) { at += 1 }
                    guard at > start else { return false }
                }
                // After a value: close what it ends, or move to the next element.
                while true {
                    guard let close = closers.last else { return true }
                    space()
                    if take(close) { closers.removeLast(); continue }
                    guard take(UInt8(ascii: ",")) else { return false }
                    if close == UInt8(ascii: "}") { guard key() else { return false } }
                    break
                }
            }
        }

        /// An object member's key and colon, inside a skipped value.
        private mutating func key() -> Bool {
            space()
            guard string(decode: false) != nil else { return false }
            space()
            return take(UInt8(ascii: ":"))
        }
    }
}
