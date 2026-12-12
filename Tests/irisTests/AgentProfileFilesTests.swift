import Testing
import Foundation
@testable import IrisKit

/// #961 S2: Settings makes, copies and removes agent profile files: a new one reads as a profile, none is ever
/// overwritten, a copy keeps every byte but its `name:` line, a delete goes to the Trash, and only
/// `AgentProfileModelsSection` reaches any of it.
@Suite("Settings makes, copies and removes agent profiles (#961 S2)", .timeLimit(.minutes(1)))
struct AgentProfileFilesTests {
    static let reviewer = "---\nname: reviewer\nrole: reviewer\nvibecop: |\n  may run swift test\n---\nReview it.\n"

    private func store() throws -> (AgentProfileStore, () -> Void) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("iris-961s2-\(UUID().uuidString)")
        let store = AgentProfileStore(paths: IrisPaths(root: root))
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        try Data(Self.reviewer.utf8).write(to: store.directory.appendingPathComponent("reviewer.md"))
        return (store, { try? FileManager.default.removeItem(at: root) })
    }

    private func text(_ store: AgentProfileStore, _ name: String) throws -> String {
        try String(contentsOf: store.directory.appendingPathComponent(name + ".md"), encoding: .utf8)
    }

    @Test("a new profile reads as one at once; a taken or bad name is refused and nothing is overwritten")
    func create() throws {
        let (store, done) = try store(); defer { done() }
        try store.createProfile("helper").get()
        guard case .loaded(let made) = store.load("helper") else { Issue.record("the new profile reads"); return }
        #expect(made.tier == .medium && !made.prompt.isEmpty)
        guard case .failure(.invalid) = store.createProfile("reviewer") else { Issue.record("a taken name"); return }
        #expect(try text(store, "reviewer") == Self.reviewer, "the existing file is untouched")
        guard case .failure(.invalid) = store.createProfile("Bad Name") else { Issue.record("a bad name"); return }
        guard case .failure(.invalid) = store.createProfile("../escape") else { Issue.record("a path"); return }
    }

    @Test("a copy keeps every byte but its name: line, and reads as the new profile")
    func duplicate() throws {
        let (store, done) = try store(); defer { done() }
        guard case .loaded(let source) = store.load("reviewer") else { Issue.record("precondition"); return }
        try store.duplicateProfile("reviewer", as: "critic", expectingHash: source.contentHash).get()
        #expect(try text(store, "critic") == Self.reviewer.replacingOccurrences(of: "name: reviewer", with: "name: critic"))
        guard case .loaded(let copy) = store.load("critic") else { Issue.record("the copy reads"); return }
        #expect(copy.vibecop == source.vibecop && copy.role == source.role && copy.prompt == source.prompt)
        guard case .failure(.invalid) = store.duplicateProfile("reviewer", as: "critic", expectingHash: source.contentHash) else {
            Issue.record("a copy over an existing profile"); return
        }
    }

    @Test("a copy or a delete of a file changed on disk since Settings read it is refused")
    func changedOnDisk() throws {
        let (store, done) = try store(); defer { done() }
        guard case .loaded(let read) = store.load("reviewer") else { Issue.record("precondition"); return }
        try Data((Self.reviewer + "More.\n").utf8).write(to: store.directory.appendingPathComponent("reviewer.md"))
        guard case .failure(.changedOnDisk) = store.duplicateProfile("reviewer", as: "critic", expectingHash: read.contentHash) else {
            Issue.record("copy"); return
        }
        var trashed: [URL] = []
        guard case .failure(.changedOnDisk) = store.deleteProfile("reviewer", expectingHash: read.contentHash, trash: { trashed.append($0) }) else {
            Issue.record("delete"); return
        }
        #expect(trashed.isEmpty)
    }

    @Test("a delete moves the profile's own file to the Trash, and nothing else")
    func delete() throws {
        let (store, done) = try store(); defer { done() }
        guard case .loaded(let read) = store.load("reviewer") else { Issue.record("precondition"); return }
        var trashed: [URL] = []
        try store.deleteProfile("reviewer", expectingHash: read.contentHash, trash: { trashed.append($0) }).get()
        #expect(trashed == [store.directory.appendingPathComponent("reviewer.md")])
        guard case .failure = store.deleteProfile("../reviewer", expectingHash: read.contentHash, trash: { trashed.append($0) }) else {
            Issue.record("a path"); return
        }
        #expect(trashed.count == 1)
    }

    @Test("Delete's confirm says the file goes to the Trash, and who keeps running on their last copy")
    @MainActor func deleteNote() {
        #expect(AgentProfileModelsSection.deleteNote(ProfileUsage()) == "The file moves to the Trash, so it can be put back.")
        #expect(AgentProfileModelsSection.deleteNote(ProfileUsage(conversations: 1, loops: 2))
            == "The file moves to the Trash, so it can be put back. Used by 2 running loops and 1 open conversation: they keep running on the copy they last read.")
    }

    @Test("New says when conversations still name the profile it would make, since they'd take it up (dev-3)")
    @MainActor func nameNote() {
        #expect(!AgentProfileModelsSection.nameNote(ProfileUsage()).contains("still name"))
        #expect(AgentProfileModelsSection.nameNote(ProfileUsage(conversations: 1, loops: 1)).hasSuffix("2 conversations still name this profile and will take this one on its next turn."))
    }

    /// The owner's UI alone, as `writeProfile` is: each of the three has one caller file in the sources.
    @Test("only AgentProfileModelsSection creates, copies or deletes a profile")
    func onlyTheSectionCalls() throws {
        let dir = PerfPaths.repoRoot().appendingPathComponent("Sources/IrisKit")
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".swift") }
        for call in ["createProfile(", "duplicateProfile(", "deleteProfile("] {
            var callers: [String] = []
            for file in files {
                let source = try String(contentsOf: dir.appendingPathComponent(file), encoding: .utf8)
                if source.components(separatedBy: call).count - 1 > source.components(separatedBy: "func " + call).count - 1 {
                    callers.append(file)
                }
            }
            #expect(callers == ["AgentProfileModelsSection.swift"], "\(call) \(callers)")
        }
    }
}
