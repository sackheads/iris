import Foundation
import Testing
@testable import IrisKit

/// #1856: the role a session on a profile gets when the profile's role is taken. Pure, over conversations of its own.
@Suite("A profile's role is numbered when it's taken (#1856)")
struct SessionRolesNumberingTests {
    private static func holding(_ roles: [String]) -> [Conversation] {
        roles.map { role in
            var c = Conversation(title: role)
            c.role = role
            return c
        }
    }

    @Test("the bare role while it's free, else the lowest free number; the asker's own role counts as free")
    func numbering() {
        let me = UUID()
        #expect(SessionRoles.firstFree("developer", for: me, in: []) == "developer")
        #expect(SessionRoles.firstFree("developer", for: me, in: Self.holding(["developer"])) == "developer-2")
        #expect(SessionRoles.firstFree("developer", for: me, in: Self.holding(["developer", "developer-3"])) == "developer-2")
        #expect(SessionRoles.firstFree("developer", for: me, in: Self.holding(["developer", "developer-2"])) == "developer-3")
        var mine = Self.holding(["developer"])
        #expect(SessionRoles.firstFree("developer", for: mine[0].id, in: mine) == "developer", "its own holder")
        mine[0].isArchived = true
        #expect(SessionRoles.firstFree("developer", for: me, in: mine) == "developer", "an archived holder holds nothing")
    }

    @Test("a base too long for its suffix is cut to fit 32 characters, never ending in -, and stays in the grammar")
    func longBase() throws {
        let long = String(repeating: "a", count: 31) + "b"   // 32, the maximum
        let second = try #require(SessionRoles.firstFree(long, for: UUID(), in: Self.holding([long])))
        #expect(second == String(repeating: "a", count: 30) + "-2" && second.count == 32)
        #expect(SessionRoles.normalizedName(second) == second)
        let dashed = String(repeating: "a", count: 29) + "-xy"   // cutting to 30 leaves a trailing -
        #expect(SessionRoles.firstFree(dashed, for: UUID(), in: Self.holding([dashed])) == String(repeating: "a", count: 29) + "-2")
        let tenth = SessionRoles.firstFree(long, for: UUID(), in: Self.holding([long] + (2...9).map { String(repeating: "a", count: 30) + "-\($0)" }))
        #expect(tenth == String(repeating: "a", count: 29) + "-10" && tenth?.count == 32)
    }

    @Test("none free up to -99: nil, and the caller says so")
    func exhausted() {
        let all = Self.holding(["dev"] + (2...99).map { "dev-\($0)" })
        #expect(SessionRoles.firstFree("dev", for: UUID(), in: all) == nil)
    }
}
