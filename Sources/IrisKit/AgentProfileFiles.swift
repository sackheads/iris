import Foundation

/// #961 S2: Settings makes, copies and removes agent profile files. Like `writeProfile`, these write guard config (a
/// profile's `vibecop:`), so they're the owner's UI alone: only `AgentProfileModelsSection` calls them
/// (`AgentProfileWriteTests` pins that), and no tool, guest, MCP, A2A or URL path reaches them. Each takes profile names,
/// never a path, so nothing outside `agent-profiles/` can be named.
extension AgentProfileStore {
    /// A new profile's text: a tier and a line to replace, which reads as a profile at once.
    static let newProfileTemplate = """
        ---
        tier: medium
        ---
        Describe what this profile's conversations are for: the role they play, what they should do first, and what \
        they should never do.

        """

    /// Why `name` can't be a new profile here, or nil.
    func newNameProblem(_ name: String) -> String? {
        guard Self.isValidName(name) else { return "a profile name is lowercase letters, digits and dashes, at most 32 characters" }
        let url = directory.appendingPathComponent(name + ".md")
        return FileManager.default.fileExists(atPath: url.path) ? "there's already a profile named \(name)" : nil
    }

    /// Makes `name` from the template. Never replaces a file: one that appears meanwhile is left as it is.
    func createProfile(_ name: String) -> Result<Void, WriteError> {
        writeNew(name, text: Self.newProfileTemplate)
    }

    /// Copies `source` as `name`, byte for byte but for its `name:` line, if it has one, which must name the new file.
    /// The source must read now (`expectingHash`), so a copy is never made of a version Settings didn't show.
    func duplicateProfile(_ source: String, as name: String, expectingHash: String) -> Result<Void, WriteError> {
        guard Self.isValidName(source) else { return .failure(.notWritable("\(source) is not a profile name")) }
        let url = directory.appendingPathComponent(source + ".md")
        guard let data = FileManager.default.contents(atPath: url.path) else { return .failure(.notWritable("the file can't be read")) }
        guard AgentProfile.hash(of: data) == expectingHash else { return .failure(.changedOnDisk) }
        guard let text = String(data: data, encoding: .utf8) else { return .failure(.notWritable("the file is not UTF-8 text")) }
        var lines = text.components(separatedBy: "\n")
        if let close = lines.indices.dropFirst().first(where: { lines[$0].trimmingCharacters(in: .whitespacesAndNewlines) == "---" }) {
            for i in 1..<close where lines[i].hasPrefix("name:") {
                lines[i] = "name: \(name)" + (lines[i].hasSuffix("\r") ? "\r" : "")
            }
        }
        return writeNew(name, text: lines.joined(separator: "\n"))
    }

    /// Moves `name` to the Trash, so it can be put back; refused when the file changed since Settings read it.
    /// `trash` is the move itself; a test passes one that doesn't reach the person's real Trash.
    func deleteProfile(_ name: String, expectingHash: String,
                       trash: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) -> Result<Void, WriteError> {
        guard Self.isValidName(name) else { return .failure(.notWritable("\(name) is not a profile name")) }
        let url = directory.appendingPathComponent(name + ".md")
        guard let data = FileManager.default.contents(atPath: url.path) else { return .failure(.notWritable("the file can't be read")) }
        guard AgentProfile.hash(of: data) == expectingHash else { return .failure(.changedOnDisk) }
        do { try trash(url) } catch {
            return .failure(.notWritable("it couldn't be moved to the Trash: \(error.localizedDescription)"))
        }
        return .success(())
    }

    /// Writes a profile that doesn't exist yet, after checking it reads as one. Never overwrites.
    private func writeNew(_ name: String, text: String) -> Result<Void, WriteError> {
        if let problem = newNameProblem(name) { return .failure(.invalid(problem)) }
        let data = Data(text.utf8)
        if case .failure(let why) = Self.parse(name: name, data: data) {
            return .failure(.notWritable("it wouldn't read as a profile: \(why.message)"))
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: directory.appendingPathComponent(name + ".md"), options: .withoutOverwriting)
        } catch {
            return .failure(.notWritable(error.localizedDescription))
        }
        return .success(())
    }
}
