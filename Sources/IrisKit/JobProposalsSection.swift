import SwiftUI

/// #1921 part 2: the proposals an Inbox item stands for, one row each, with Decline on each still pending while the item
/// is open, and each one's result once run. Nothing for an item that isn't a job's proposals.
struct JobProposalsSection: View {
    let state: AppState
    let itemId: String
    let open: Bool

    var body: some View {
        // Read so a decline, an approval's results or a new answer redraws the rows.
        let _ = state.inboxRevision
        let proposals = Self.proposals(state: state, itemId: itemId)
        if !proposals.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(proposals, id: \.id) { proposal in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("\(proposal.seq). \(OutboundTools.shownName(proposal.call.toolName))").font(.callout.monospaced())
                        Text(Self.stateText(proposal)).font(.caption).foregroundColor(.secondary).lineLimit(2)
                        Spacer()
                        if open, proposal.state == .pending {
                            Button("Decline") { state.declineProposal(id: proposal.id) }
                                .controlSize(.small)
                        }
                    }
                }
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.08)))
        }
    }

    static func proposals(state: AppState, itemId: String) -> [JobProposal] {
        guard let binding = (try? state.store.proposals.binding(itemId: itemId)) ?? nil else { return [] }
        return (try? state.store.proposals.proposals(runId: binding.runId)) ?? []
    }

    static func stateText(_ p: JobProposal) -> String {
        switch p.state {
        case .pending: return "waiting for you"
        case .declined: return "declined"
        case .running: return "running"
        case .ran: return "ran: " + (p.outcome ?? "")
        case .failed: return p.outcome ?? "not run"
        }
    }
}
