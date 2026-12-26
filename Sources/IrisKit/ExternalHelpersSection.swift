import SwiftUI

/// #1851 slice 2: Settings → Integrations' switch and ceiling for each local agent CLI `delegate_external` may run. Off by
/// default; both values are guarded settings (`GuardedKey.externalClaudeEnabled` and the rest).
struct ExternalHelpersSection: View {
    @Bindable var config: ConfigManager
    var resolve: (String) -> String? = { BinaryResolver.resolve(command: $0) }

    static let intro = "Let a conversation of yours hand a task to a coding agent on this Mac. It runs in the conversation's workspace with its own tools, its own approvals and your own login, outside Iris's sandbox, and only when you're in the conversation. Iris asks first once the conversation has read content from outside this Mac, and treats what comes back as untrusted."

    static func pathLine(_ path: String?) -> String { path.map { "Found at \($0)" } ?? "Not found on this Mac" }

    static func modeLabel(_ mode: ExternalHarness.Mode) -> String {
        switch mode {
        case .plan: "Plan (read only)"
        case .acceptEdits: "Accept edits"
        case .auto: "Auto"
        }
    }

    var body: some View {
        Section(header: Text("External helpers").font(.headline)) {
            Text(Self.intro).font(.caption).foregroundColor(.secondary)
            ForEach(ExternalHarness.allCases, id: \.self) { harness in
                row(harness)
            }
        }
    }

    @ViewBuilder
    private func row(_ harness: ExternalHarness) -> some View {
        let path = resolve(harness.command)
        Toggle(isOn: enabled(harness)) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: harness.rawValue)
                Text(verbatim: Self.pathLine(path)).font(.caption).foregroundColor(path == nil ? .orange : .secondary)
            }
        }
        Picker("Highest mode", selection: ceiling(harness)) {
            ForEach(ExternalHarness.Mode.allCases, id: \.self) { Text(Self.modeLabel($0)).tag($0) }
        }
        .disabled(!config.externalHarnessEnabled(harness))
        if harness == .agy {
            Text(ExternalHarness.agyWorkspaceConfigWarning).font(.caption).foregroundColor(.secondary)
        }
    }

    private func enabled(_ harness: ExternalHarness) -> Binding<Bool> {
        switch harness {
        case .claude: $config.externalClaudeEnabled
        case .agy: $config.externalAgyEnabled
        }
    }

    private func ceiling(_ harness: ExternalHarness) -> Binding<ExternalHarness.Mode> {
        switch harness {
        case .claude: $config.externalClaudeCeiling
        case .agy: $config.externalAgyCeiling
        }
    }
}
