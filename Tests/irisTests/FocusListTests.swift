import Testing
import SwiftUI
@testable import IrisKit

/// #1854: a profile's tools and skills are "All (default)" or "Limit to a list…", with the checklist only under the
/// second. The old "<Title>: only these" checkbox read, unchecked, as if nothing was offered.
@MainActor
@Suite("The profile editor's focus choice (#1854)", .timeLimit(.minutes(1)))
struct FocusListTests {
    @Observable final class Model {
        var narrowed = false
        var names: [String] = []
    }

    private func host(_ model: Model) -> ViewHost<some View> {
        ViewHost(size: CGSize(width: 360, height: 260)) {
            @Bindable var m = model
            FocusList(title: "Tools", narrowed: $m.narrowed, names: $m.names, known: ["read_file", "run_command"],
                      always: ["set_alarm"])
                .padding()
        }
    }

    @Test("the two choices read as all or a list, and the caption says narrowing approves or blocks nothing")
    func labels() {
        #expect(FocusList.allLabel == "All (default)")
        #expect(FocusList.listLabel == "Limit to a list…")
        #expect(FocusList.caption.contains("approves or blocks nothing") && FocusList.caption.contains("prompt cost"))
    }

    @Test("choosing a list shows the checklist")
    func listShowsChecklist() {
        let model = Model()
        let view = host(model)
        #expect(view.inkPixels() > 0, "the choice must paint")
        #expect(view.repaints { model.narrowed = true })
    }

    @Test("control: with all chosen, the list's names don't show, so changing them doesn't repaint")
    func allHidesTheList() {
        let model = Model()
        let view = host(model)
        #expect(!view.repaints(within: 0.5) { model.names = ["read_file"] })
    }

    @Test("with a list chosen, checking a name repaints the checklist")
    func checklistFollowsNames() {
        let model = Model()
        model.narrowed = true
        let view = host(model)
        #expect(view.repaints { model.names = ["read_file"] })
    }
}
