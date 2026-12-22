import Foundation

/// #961 S1: the edit Settings' agent profile editor saves. Each field is nil when it isn't being changed; an inner nil
/// removes the key (`role`, `tier`, `vibecop`), or for a list means "no list", the usual tools or skills. `model:` isn't
/// here: the row's picker (`writeProfileModel`) sets it.
struct ProfileEdit: Equatable, Sendable {
    var role: String?? = nil
    var tier: ModelTier?? = nil
    var skills: [String]?? = nil
    var tools: [String]?? = nil
    var vibecop: String?? = nil
    /// #1837: the GitHub switch and the network switch; nil keeps each. On writes `github: on` or `network: on`; off
    /// removes the key.
    var github: Bool? = nil
    var network: Bool? = nil
    /// #1847: the secrets passed by name; nil keeps them, and an empty list removes the key.
    var env: [String]? = nil
    /// The new body; nil keeps it.
    var prompt: String? = nil

    var isEmpty: Bool { self == ProfileEdit() }
}

/// #961 S1: Settings' agent profile editor writes a profile's frontmatter keys and body through `writeProfile`, and nothing
/// else does. It writes guard config (`vibecop:`), so it's the owner's UI alone: only `AgentProfileEditorSheet` calls it
/// (`AgentProfileWriteTests` pins that), and no tool, guest, MCP, A2A or URL path reaches it. The agent's own
/// `write_file` into `config/` is a protected write, unchanged: this is the person's edit, not the agent's.
extension AgentProfileStore {
    /// What an edit can't be saved for.
    enum WriteError: Error, Equatable {
        case changedOnDisk
        case invalid(String)
        case notWritable(String)

        var message: String {
            switch self {
            case .changedOnDisk: return "the profile changed on disk since this editor read it; nothing was written. Your text is still here: copy what you need, then close and reopen Edit… to start from the new version."
            case .invalid(let why): return why
            case .notWritable(let why): return "the editor can't change this profile: \(why). Edit it in the file instead."
            }
        }
    }

    /// Above these, Settings warns and still saves (#961 F5): they're about what a prompt addition should be, not a bound.
    static let promptSoftCap = 32 * 1024
    static let vibecopSoftCap = 4 * 1024

    /// Applies `edit` to the profile `name`, refusing when the file's bytes no longer hash to `expectingHash` (the
    /// `contentHash` Settings read), so an edit made on disk meanwhile is never overwritten. Only the edited keys' lines
    /// and the body change; every other byte is kept. What's written must read back, through the parser every
    /// conversation uses, as exactly the profile with `edit` applied, or nothing is written. Atomic. A write landing between
    /// the hash check and the rename is overwritten: a window of microseconds against a hand edit, accepted (dev-1).
    func writeProfile(_ edit: ProfileEdit, forProfile name: String, expectingHash: String) -> Result<Void, WriteError> {
        guard Self.isValidName(name) else { return .failure(.notWritable("\(name) is not a profile name")) }
        if let problem = Self.validate(edit) { return .failure(.invalid(problem)) }
        let url = directory.appendingPathComponent(name + ".md")
        guard let data = FileManager.default.contents(atPath: url.path) else { return .failure(.notWritable("the file can't be read")) }
        guard AgentProfile.hash(of: data) == expectingHash else { return .failure(.changedOnDisk) }
        guard let text = String(data: data, encoding: .utf8) else { return .failure(.notWritable("the file is not UTF-8 text")) }
        guard case .success(let before) = Self.parse(name: name, data: data) else {
            return .failure(.notWritable("it doesn't read as a profile now"))
        }
        let out: Data
        switch Self.rewriting(text, with: edit) {
        case .success(let t): out = Data(t.utf8)
        case .failure(let e): return .failure(e)
        }
        guard case .success(let after) = Self.parse(name: name, data: out) else {
            return .failure(.notWritable("the result wouldn't read back as this profile"))
        }
        guard Self.readsBackAsExactly(before: before, edit: edit, after: after) else {
            return .failure(.notWritable("the result would change more than what was edited"))
        }
        do { try out.write(to: url, options: .atomic) } catch { return .failure(.notWritable(error.localizedDescription)) }
        return .success(())
    }

    /// Why `edit` can't be saved as it stands, or nil.
    static func validate(_ edit: ProfileEdit) -> String? {
        if case .some(.some(let role)) = edit.role, SessionRoles.normalizedName(role) != role {
            return "a role is lowercase letters, digits and dashes, at most 32 characters"
        }
        for list in [edit.tools, edit.skills] {
            guard case .some(.some(let names)) = list else { continue }
            if let bad = names.first(where: { !isListName($0) }) {
                return "\"\(bad)\" isn't a tool or skill name: letters, digits and _ . : - / only"
            }
        }
        if let env = edit.env {
            if let why = env.lazy.compactMap(RoleEnv.refusal).first { return why }
            if Set(env).count > RoleEnv.maxNames { return "a profile passes at most \(RoleEnv.maxNames) secrets" }
        }
        // A line of `---` would close the frontmatter there and spill the rest into the body.
        if case .some(.some(let text)) = edit.vibecop,
           text.components(separatedBy: "\n").contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines) == "---" }) {
            return "vibecop guidance can't have a line of ---"
        }
        if let prompt = edit.prompt, prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "the prompt can't be empty"
        }
        return nil
    }

    static func isListName(_ s: String) -> Bool {
        !s.isEmpty && s.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || "_.:-/".unicodeScalars.contains($0) }
    }

    /// Whether `after` is `before` with exactly `edit` applied: every other parsed field equal, the hash aside.
    static func readsBackAsExactly(before: AgentProfile, edit: ProfileEdit, after: AgentProfile) -> Bool {
        var expected = before
        if let role = edit.role { expected.role = role }
        if let tier = edit.tier { expected.tier = tier }
        if let skills = edit.skills { expected.skills = skills }
        if let tools = edit.tools { expected.tools = tools }
        if let vibecop = edit.vibecop {
            let trimmed = vibecop?.trimmingCharacters(in: .whitespacesAndNewlines)
            expected.vibecop = (trimmed?.isEmpty ?? true) ? nil : trimmed
        }
        if let github = edit.github { expected.github = github }
        if let network = edit.network { expected.network = network }
        if let env = edit.env { expected.env = env }
        if let prompt = edit.prompt { expected.prompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines) }
        expected.contentHash = after.contentHash
        return after == expected
    }

    /// `text` with only the edited keys' frontmatter lines replaced, added just before the closing `---`, or removed, and
    /// the body replaced when `edit.prompt` is set. Every other line is kept, line endings included. A key the parser would
    /// read differently from what's replaced (two lines of it, a scalar continued on indented lines) is refused.
    static func rewriting(_ text: String, with edit: ProfileEdit) -> Result<String, WriteError> {
        var lines = text.components(separatedBy: "\n")
        func trimmed(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard lines.first.map(trimmed) == "---",
              lines.indices.dropFirst().contains(where: { trimmed(lines[$0]) == "---" }) else {
            return .failure(.notWritable("it has no frontmatter"))
        }
        func close() -> Int { lines.indices.dropFirst().first { trimmed(lines[$0]) == "---" }! }
        let eol = lines[close()].hasSuffix("\r") ? "\r" : ""
        func key(_ line: String) -> String? {
            // A `-` line is a list item, never a key, as `SkillFrontmatter.parse` reads it (#1506).
            guard !line.hasPrefix(" "), !line.hasPrefix("\t"), !line.hasPrefix("-"), let colon = line.firstIndex(of: ":") else { return nil }
            let k = line[..<colon].trimmingCharacters(in: .whitespaces)
            return k.isEmpty ? nil : k
        }
        /// The edited keys, with the lines each is written as (empty removes it), and whether its old value may run over
        /// several lines (a block list, a `|` block), which are then replaced with it.
        var keys: [(name: String, lines: [String], block: Bool)] = []
        if let role = edit.role { keys.append(("role", role.map { ["role: \($0)"] } ?? [], false)) }
        if let tier = edit.tier { keys.append(("tier", tier.map { ["tier: \($0.rawValue)"] } ?? [], false)) }
        if let skills = edit.skills { keys.append(("skills", skills.map { ["skills: [\($0.joined(separator: ", "))]"] } ?? [], true)) }
        if let tools = edit.tools { keys.append(("tools", tools.map { ["tools: [\($0.joined(separator: ", "))]"] } ?? [], true)) }
        if let vibecop = edit.vibecop {
            let text = vibecop?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            keys.append(("vibecop", text.isEmpty ? [] : ["vibecop: |"] + text.components(separatedBy: "\n").map { $0.isEmpty ? "" : "  " + $0 }, true))
        }
        if let github = edit.github { keys.append(("github", github ? ["github: on"] : [], false)) }
        if let network = edit.network { keys.append(("network", network ? ["network: on"] : [], false)) }
        if let env = edit.env { keys.append(("env", env.isEmpty ? [] : ["env: [\(env.joined(separator: ", "))]"], true)) }
        for entry in keys {
            let at = (1..<close()).filter { key(lines[$0]) == entry.name }
            guard at.count <= 1 else { return .failure(.notWritable("it has more than one `\(entry.name):` line")) }
            let written = entry.lines.map { $0 + eol }
            guard let start = at.first else {
                lines.insert(contentsOf: written, at: close())
                continue
            }
            // The old value's own lines: indented, blank, or a `- item` (a block list may sit at column 0).
            var end = start + 1
            while end < close(), key(lines[end]) == nil,
                  lines[end].hasPrefix(" ") || lines[end].hasPrefix("\t") || trimmed(lines[end]).isEmpty || lines[end].hasPrefix("- ") {
                end += 1
            }
            if !entry.block, ((start + 1)..<end).contains(where: { !trimmed(lines[$0]).isEmpty }) {
                return .failure(.notWritable("its `\(entry.name):` value runs over several lines"))
            }
            lines.replaceSubrange(start..<end, with: written)
        }
        if let prompt = edit.prompt {
            let body = prompt.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n").map { $0 + eol }
            lines.replaceSubrange((close() + 1)..<lines.count, with: body + [""])
        }
        return .success(lines.joined(separator: "\n"))
    }
}

/// #961: who's using a profile now, for the editor's note before saving: an edit applies on their next turn or tick.
struct ProfileUsage: Equatable {
    var conversations = 0
    var loops = 0

    static func of(_ name: String, in conversations: [Conversation]) -> ProfileUsage {
        var usage = ProfileUsage()
        for c in conversations where c.agentProfile == name && !c.isArchived {
            if let loop = c.loop, !loop.paused { usage.loops += 1 } else { usage.conversations += 1 }
        }
        return usage
    }

    /// The note, or nil when nothing uses it.
    var note: String? {
        var parts: [String] = []
        if loops > 0 { parts.append("\(loops) running loop\(loops == 1 ? "" : "s")") }
        if conversations > 0 { parts.append("\(conversations) open conversation\(conversations == 1 ? "" : "s")") }
        guard !parts.isEmpty else { return nil }
        return "Used by " + parts.joined(separator: " and ") + ": a saved change applies on their next turn or tick."
    }
}
