import Testing
import Foundation
@testable import IrisKit

/// #1550: reading a `Package.resolved` strictly, and naming each pin's mirror the way SwiftPM does.
@Suite("Swift package pins (#1550)")
struct SwiftPMPinsTests {
    static let rev = String(repeating: "a", count: 40)

    static func v2(_ pins: [(kind: String, url: String, revision: String)]) -> Data {
        let list = pins.map { ["identity": "x", "kind": $0.kind, "location": $0.url, "state": ["revision": $0.revision]] as [String: Any] }
        return try! JSONSerialization.data(withJSONObject: ["version": 2, "pins": list])
    }

    @Test("the mirror folder is SwiftPM's own: swift-collections-9a58d5cf, measured against a real resolve")
    func mirrorFolderMatchesSwiftPM() {
        #expect(SwiftPMPins.mirrorFolderName("https://github.com/apple/swift-collections.git") == "swift-collections-9a58d5cf")
        #expect(SwiftPMPins.mirrorFolderName("https://github.com/apple/swift-collections") == "swift-collections-9a58d5cf",
                "a trailing .git is the same package")
        #expect(SwiftPMPins.mirrorFolderName("https://GitHub.com/Apple/Swift-Collections.git") == "Swift-Collections-9a58d5cf",
                "the hash is of the lowercased location, but the name keeps the URL's case, as SwiftPM's basename does")
    }

    @Test("versions 1, 2 and 3 read the same pins")
    func readsEveryVersion() throws {
        let url = "https://github.com/apple/swift-collections.git"
        let v1 = try JSONSerialization.data(withJSONObject: ["version": 1, "object": ["pins": [
            ["package": "x", "repositoryURL": url, "state": ["revision": Self.rev, "version": "1.1.4"]]]]])
        let v3 = try JSONSerialization.data(withJSONObject: ["version": 3, "originHash": "h", "pins": [
            ["identity": "x", "kind": "remoteSourceControl", "location": url, "state": ["revision": Self.rev]]]])
        let expected = SwiftPMPins.Parsed.pins([.init(url: url, revision: Self.rev)])
        #expect(SwiftPMPins.parse(v1) == expected)
        #expect(SwiftPMPins.parse(Self.v2([("remoteSourceControl", url, Self.rev)])) == expected)
        #expect(SwiftPMPins.parse(v3) == expected)
    }

    @Test("anything resolve can't check refuses the whole file")
    func refusesWhatItCantCheck() {
        let good = "https://github.com/apple/swift-collections.git"
        for (kind, url, revision) in [
            ("localSourceControl", "/Users/x/pkg", Self.rev), ("registry", "acme.thing", Self.rev),
            ("remoteSourceControl", "git@github.com:apple/x.git", Self.rev), ("remoteSourceControl", "ssh://github.com/apple/x", Self.rev),
            ("remoteSourceControl", "http://github.com/apple/x", Self.rev), ("remoteSourceControl", "https://u@github.com/apple/x", Self.rev),
            ("remoteSourceControl", "https://github.com:8443/apple/x", Self.rev), ("remoteSourceControl", "https://github.com/apple/x?a=b", Self.rev),
            ("remoteSourceControl", "https://github.com/apple/x#f", Self.rev), ("remoteSourceControl", "https://github.com/apple/%78", Self.rev),
            ("remoteSourceControl", "https://github.com/apple//x", Self.rev), ("remoteSourceControl", "https://github.com/../x", Self.rev),
            ("remoteSourceControl", "https://github.com/x", Self.rev), ("remoteSourceControl", "https://gíthub.com/apple/x", Self.rev),
            ("remoteSourceControl", good, "abc123"), ("remoteSourceControl", good, String(repeating: "A", count: 40)),
        ] {
            guard case .refused = SwiftPMPins.parse(Self.v2([(kind, url, revision)])) else {
                Issue.record("accepted \(kind) \(url) \(revision)"); continue
            }
        }
        let v4 = try! JSONSerialization.data(withJSONObject: ["version": 4, "pins": []])
        guard case .refused = SwiftPMPins.parse(v4) else { Issue.record("accepted version 4"); return }
        guard case .refused = SwiftPMPins.parse(Data(count: SwiftPMPins.maxFileBytes + 1)) else { Issue.record("accepted an oversized file"); return }
    }
}
