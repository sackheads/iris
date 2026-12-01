import CryptoKit
import Foundation

/// #1550: the Swift package pins `vcs resolve` fetches, read from a `Package.resolved`, and where SwiftPM looks for each
/// one's mirror under `.build/repositories`. A role's commands run in the judged sandbox with no network (#1534 S4), so
/// Iris fetches the pins itself and the sandbox's swift shim builds from them with `--force-resolved-versions`.
enum SwiftPMPins {
    struct Pin: Equatable, Sendable {
        /// As written in the file; Iris contacts main's spelling of it, never this one (`VCSMirror.resolve`).
        let url: String
        let revision: String
    }

    static let maxFileBytes = 256 * 1024
    static let maxPins = 200

    enum Parsed: Equatable {
        case pins([Pin])
        case refused(String)
    }

    /// The remote source-control pins of a `Package.resolved`, version 1, 2 or 3. Anything else in it (a local or
    /// registry pin, a URL that isn't plain https, a revision that isn't a full commit id) refuses the whole file by
    /// name: `resolve` fetches exactly what it can check, or nothing.
    static func parse(_ data: Data) -> Parsed {
        guard data.count <= maxFileBytes else { return .refused("Package.resolved is larger than \(maxFileBytes / 1024) KB.") }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = root["version"] as? Int else { return .refused("Package.resolved isn't a version 1, 2 or 3 file.") }
        let entries: [Any]?
        switch version {
        case 1: entries = (root["object"] as? [String: Any])?["pins"] as? [Any]
        case 2, 3: entries = root["pins"] as? [Any]
        default: return .refused("Package.resolved is version \(version), which vcs resolve doesn't read.")
        }
        guard let entries else { return .refused("Package.resolved has no pins list.") }
        guard entries.count <= maxPins else { return .refused("Package.resolved has more than \(maxPins) pins.") }
        var pins: [Pin] = []
        for case let entry as [String: Any] in entries {
            let url = (version == 1 ? entry["repositoryURL"] : entry["location"]) as? String ?? ""
            if version > 1, let kind = entry["kind"] as? String, kind != "remoteSourceControl" {
                return .refused("the pin for \(VCSTool.shown(url)) is \(VCSTool.shown(kind)); vcs resolve fetches only remote git pins.")
            }
            guard isFetchableURL(url) else {
                return .refused("the pin URL \(VCSTool.shown(url)) isn't a plain https://host/owner/name URL.")
            }
            guard let revision = (entry["state"] as? [String: Any])?["revision"] as? String, isCommitID(revision) else {
                return .refused("the pin for \(VCSTool.shown(url)) has no full commit id.")
            }
            pins.append(Pin(url: url, revision: revision))
        }
        guard pins.count == entries.count else { return .refused("Package.resolved has a pin that isn't an object.") }
        return .pins(pins)
    }

    /// `https://host/segment/…/name[.git]` and nothing else: no user, port, query, fragment, percent-encoding or empty
    /// segment, ASCII only. For these, SwiftPM's canonical form (below) is just the lowercased host and path.
    static func isFetchableURL(_ url: String) -> Bool {
        guard url.hasPrefix("https://"), url.utf8.count <= 300 else { return false }
        let parts = url.dropFirst("https://".count).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 3, let host = parts.first, !host.isEmpty, !host.hasPrefix("."), !host.hasPrefix("-"),
              host.unicodeScalars.allSatisfy({ isLowerAlnum($0) || isUpper($0) || $0 == "." || $0 == "-" }) else { return false }
        return parts.dropFirst().allSatisfy { segment in
            !segment.isEmpty && segment != "." && segment != ".."
                && segment.unicodeScalars.allSatisfy { isLowerAlnum($0) || isUpper($0) || "._-".unicodeScalars.contains($0) }
        }
    }

    static func isCommitID(_ revision: String) -> Bool {
        revision.utf8.count == 40 && revision.unicodeScalars.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    /// SwiftPM's identity for a URL, `CanonicalPackageURL(url).description`, for the URLs `isFetchableURL` accepts:
    /// lowercased, scheme dropped, a trailing `.git` dropped (swift-package-manager 7e52434fdd14,
    /// Sources/PackageModel/PackageIdentity.swift, `computeCanonicalLocation`). Two pins with the same one are the
    /// same package to SwiftPM.
    static func canonicalLocation(_ url: String) -> String {
        var location = String(url.lowercased().dropFirst("https://".count))
        if location.hasSuffix(".git") { location.removeLast(4) }
        return location
    }

    /// The folder SwiftPM keeps a package's bare mirror in under `.build/repositories`: the URL's last component without
    /// `.git`, case kept, then the first 8 hex of sha256 of the canonical location plus `_` and the scheme
    /// (swift-package-manager 7e52434fdd14, Sources/SourceControl/RepositoryManager.swift `fileSystemIdentifier`, and
    /// Repository.swift `basename`). `https://github.com/apple/swift-collections.git` is `swift-collections-9a58d5cf`,
    /// measured against SwiftPM's own.
    static func mirrorFolderName(_ url: String) -> String {
        var basename = (url as NSString).lastPathComponent
        if basename.hasSuffix(".git") { basename.removeLast(4) }
        let digest = SHA256.hash(data: Data((canonicalLocation(url) + "_https").utf8))
        return basename + "-" + digest.map { String(format: "%02x", $0) }.joined().prefix(8)
    }

    private static func isLowerAlnum(_ s: Unicode.Scalar) -> Bool { ("a"..."z").contains(s) || ("0"..."9").contains(s) }
    private static func isUpper(_ s: Unicode.Scalar) -> Bool { ("A"..."Z").contains(s) }
}
