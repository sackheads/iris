import Testing
import AppKit
import SwiftUI
@testable import IrisKit

/// #1825: the agent profile editor must fit the room a sheet gets in a small Settings window, so its title and its
/// Save and Cancel are never cut off. Measured with the real view, off screen, as `WorkspaceRulesReviewLayoutTests`.
/// This proves what the sheet asks for, not what Settings gives it: the presenter's clipping needs a GUI check.
@MainActor
@Suite("The agent profile editor fits a small Settings window (#1825)")
struct AgentProfileEditorLayoutTests {
    /// The fullest the sheet gets: both lists narrowed to many names, guidance at its editor's cap, a long prompt.
    private func sheet() throws -> AgentProfileEditorSheet {
        let state = AppState(store: try .inMemory(), tier2Provisioning: .provisioned, tier3Provisioning: .provisioned)
        let names = (1...30).map { "tool-\($0)" }
        let profile = AgentProfile(name: "builder", role: "builder", tier: .hard, skills: names, tools: names,
                                   prompt: String(repeating: "A line of the profile's prompt.\n", count: 200), contentHash: "h",
                                   vibecop: String(repeating: "allow swift build in the workspace\n", count: 20))
        return AgentProfileEditorSheet(profile: profile, appState: state) {}
    }

    @Test("at the room a 600 pt Settings window leaves, the sheet asks for no more than it's given")
    func fitsTheSmallestWindow() throws {
        let room: CGFloat = 480
        let size = NSHostingController(rootView: try sheet()).sizeThatFits(in: CGSize(width: 600, height: room))
        #expect(size.height <= room, "wants \(size.height) pt of \(room)")
    }

    /// The ideal size, which a sheet opens at when there's room. A large proposal can't show this: any flexible sheet
    /// takes all of it (dev-3).
    @Test("with room to spare it opens tall enough for a useful prompt editor")
    func usesRoomWhenThereIsSome() throws {
        let height = NSHostingController(rootView: try sheet()).view.fittingSize.height
        #expect(height >= 640, "\(height)")
    }
}
