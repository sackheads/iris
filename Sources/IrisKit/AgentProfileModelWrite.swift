import Foundation

/// #1429 slice 5 (P2): Settings' model picker writes one line of a profile's frontmatter, `model:`, and nothing else. Only
/// `AgentProfileModelsSection` calls it: no tool or agent path reaches it (`AgentProfileModelWriteTests` pins that), since
/// the file also holds the profile's `vibecop:` guidance and tool list.
extension AgentProfileStore {
    enum ModelWriteError: Error, Equatable {
        case changedOnDisk
        case notWritable(String)

        var message: String {
            switch self {
            case .changedOnDisk: return "the profile changed on disk since Settings read it; nothing was written. Look again and pick once more."
            case .notWritable(let why): return "the picker can't change this profile: \(why). Edit `model:` in the file instead."
            }
        }
    }

    /// Sets (or, with nil, removes) the profile's `model:` line, refusing when the file's bytes no longer hash to
    /// `expectingHash` (the `contentHash` Settings read), so an edit made on disk meanwhile is never overwritten. Atomic.
    func writeProfileModel(_ ref: ModelRef?, forProfile name: String, expectingHash: String) -> Result<Void, ModelWriteError> {
        guard Self.isValidName(name) else { return .failure(.notWritable("\(name) is not a profile name")) }
        let url = directory.appendingPathComponent(name + ".md")
        guard let data = FileManager.default.contents(atPath: url.path) else { return .failure(.notWritable("the file can't be read")) }
        guard AgentProfile.hash(of: data) == expectingHash else { return .failure(.changedOnDisk) }
        guard let text = String(data: data, encoding: .utf8) else { return .failure(.notWritable("the file is not UTF-8 text")) }
        let rewritten: String
        switch Self.rewritingModelLine(text, to: ref) {
        case .success(let t): rewritten = t
        case .failure(let e): return .failure(e)
        }
        let out = Data(rewritten.utf8)
        // What's written must read back as the same profile with only its model changed: every other parsed field,
        // tools and `vibecop:` included, equal to before, so a rewriter bug that touched another key fails closed
        // (dev-2's #1486 review).
        guard case .success(let before) = Self.parse(name: name, data: data),
              case .success(let after) = Self.parse(name: name, data: out) else {
            return .failure(.notWritable("the result wouldn't read back as this profile"))
        }
        guard Self.readsBackAsOnlyModelChanged(before: before, after: after, ref: ref) else {
            return .failure(.notWritable("the result would change more than its `model:` line"))
        }
        do { try out.write(to: url, options: .atomic) } catch { return .failure(.notWritable(error.localizedDescription)) }
        return .success(())
    }

    /// Whether `after` is `before` with only its model set to `ref`: every other parsed field equal, the hash aside.
    static func readsBackAsOnlyModelChanged(before: AgentProfile, after: AgentProfile, ref: ModelRef?) -> Bool {
        var expected = before
        expected.model = ref
        expected.modelProblem = nil
        expected.contentHash = after.contentHash
        return after == expected
    }

    /// `text` with only its frontmatter's top-level `model:` line replaced, added just before the closing `---`, or removed
    /// (nil). Every other byte is kept, line endings included. A file the parser reads differently from a plain scalar
    /// `model:` (no frontmatter, two `model:` keys, a value continued on indented lines) is refused, not guessed at.
    static func rewritingModelLine(_ text: String, to ref: ModelRef?) -> Result<String, ModelWriteError> {
        // Split on "\n" only, so a CRLF line keeps its "\r" and is written back as it was.
        var lines = text.components(separatedBy: "\n")
        func trimmed(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard lines.first.map(trimmed) == "---",
              let close = lines.indices.dropFirst().first(where: { trimmed(lines[$0]) == "---" }) else {
            return .failure(.notWritable("it has no frontmatter"))
        }
        // A key line as `SkillFrontmatter.parse` reads one: unindented, with a colon.
        func key(_ line: String) -> String? {
            guard !line.hasPrefix(" "), !line.hasPrefix("\t"), !line.hasPrefix("-"), let colon = line.firstIndex(of: ":") else { return nil }
            let k = line[..<colon].trimmingCharacters(in: .whitespaces)
            return k.isEmpty ? nil : k
        }
        let modelLines = (1..<close).filter { key(lines[$0]) == "model" }
        guard modelLines.count <= 1 else { return .failure(.notWritable("it has more than one `model:` line")) }
        if let at = modelLines.first {
            let continued = ((at + 1)..<close).prefix { key(lines[$0]) == nil }
            guard continued.allSatisfy({ trimmed(lines[$0]).isEmpty }) else {
                return .failure(.notWritable("its `model:` value runs over several lines"))
            }
        }
        let cr = { (line: String) in line.hasSuffix("\r") ? "\r" : "" }
        switch (modelLines.first, ref) {
        case (let at?, let ref?): lines[at] = "model: \(ref.text)" + cr(lines[at])
        case (let at?, nil): lines.remove(at: at)
        case (nil, let ref?): lines.insert("model: \(ref.text)" + cr(lines[close]), at: close)
        case (nil, nil): break
        }
        return .success(lines.joined(separator: "\n"))
    }
}

/// #1429 slice 5 (P3): what Settings and the profile menus say about a profile's `model:`.
enum ProfileModelStatus: Equatable {
    /// No `model:`: the primary at the profile's tier.
    case byDefault
    /// Usable, with its cost note when no rate is known for it.
    case usable(estimatedNote: String?)
    case unavailable(String)
    /// A `model:` line that doesn't read; the profile runs on the default.
    case unreadable(String)

    var isUnavailable: Bool { if case .unavailable = self { true } else { false } }

    /// Added to the profile's name in the New Conversation and Apply menus. The profile stays selectable: its turn
    /// refuses with the reason, and a key can come back (Fork P3).
    var menuSuffix: String { isUnavailable ? " (model unavailable)" : "" }

    /// The caption under the profile's row in Settings; nil when there's nothing to say.
    var caption: String? {
        switch self {
        case .byDefault, .usable(nil): nil
        case .usable(let note?): "estimated cost: \(note)"
        case .unavailable(let why): "unavailable: \(why)"
        case .unreadable(let why): why
        }
    }
}

extension ConfigManager {
    func profileModelStatus(_ profile: AgentProfile, priceBook: PriceBook = .shared, keychain: KeychainManager? = nil) -> ProfileModelStatus {
        if let problem = profile.modelProblem { return .unreadable(problem) }
        guard let ref = profile.model else { return .byDefault }
        switch route(for: ref, tier: profile.tier ?? .medium, keychain: keychain) {
        case .failure(let why): return .unavailable(why.message)
        case .success(let route):
            let rate = priceBook.routedRate(DelegatedPricing(route: route, endpoints: subagentEndpoints, openAIBaseURL: openAIBaseURL))
            return .usable(estimatedNote: rate.estimated ? (rate.note ?? "no rate is known for it") : nil)
        }
    }
}
