import Foundation

struct SlashCommandItem: Identifiable, Sendable, Equatable {
    let id: String
    let command: String
    let usage: String
    let description: String
    
    /// This build's commands: `allCommands`, plus the dev-only ones on a dev build (#1949).
    static func commands(for identity: BuildIdentity = .current) -> [SlashCommandItem] {
        identity == .dev ? allCommands + devCommands : allCommands
    }

    /// Only a dev build lists or runs these; a release build answers them as unknown commands.
    static let devCommands: [SlashCommandItem] = [
        SlashCommandItem(id: "fake-thinking", command: FakeThinking.command, usage: FakeThinking.command, description: "Dev build: play a scripted thinking stream into the bubble, with no model call")
    ]

    static let allCommands: [SlashCommandItem] = [
        SlashCommandItem(id: "a2a", command: "/a2a", usage: "/a2a card <peer> | ask <peer> [--file <path>] <message>", description: "Show an A2A peer's card, or ask it something (with a file), signed and verified"),
        SlashCommandItem(id: "goal", command: "/goal", usage: "/goal <description>", description: "Start an autonomous goal-driven loop"),
        SlashCommandItem(id: "loop", command: "/loop", usage: "/loop <interval> <prompt>", description: "Re-run a prompt in this conversation every interval (stop, pause, resume)"),
        SlashCommandItem(id: "stop", command: "/stop", usage: "/stop", description: "Cancel active goal mode or subagent tasks"),
        SlashCommandItem(id: "skills", command: "/skills", usage: "/skills [reload|show <name>|curate [--apply]|restore <name>]", description: "List, reload, view, curate (dry run; --apply quarantines) or restore skills"),
        SlashCommandItem(id: "bundle", command: "/bundle", usage: "/bundle [save <name> s1,s2|<name>]", description: "List, save, or activate skill bundles"),
        SlashCommandItem(id: "jobs", command: "/jobs", usage: "/jobs [ack <run id>|pause|resume|enable|disable|run|delete <name>|reschedule <name> <cron> [timezone]|url <name> [on|off]]", description: "List background jobs, acknowledge a failed run, pause, resume, enable, disable, run, reschedule, or delete a job, or turn a job's link on or off"),
        SlashCommandItem(id: "journey", command: "/journey", usage: "/journey", description: "View chronological learning journey timeline"),
        SlashCommandItem(id: "rules", command: "/rules", usage: "/rules [reload]", description: "View loaded system rules or force reload"),
        SlashCommandItem(id: "model", command: "/model", usage: "/model [easy|medium|hard|default]", description: "Show or set this conversation's model tier"),
        SlashCommandItem(id: "mcp", command: "/mcp", usage: "/mcp [reload]", description: "List connected MCP tools or reload transport"),
        SlashCommandItem(id: "facts", command: "/facts", usage: "/facts [all|search <q>|probe <e>]", description: "Inspect or search SQLite FactStore memories"),
        SlashCommandItem(id: "search", command: "/search", usage: "/search <query>", description: "Full-text search across saved conversations"),
        SlashCommandItem(id: "tokens", command: "/tokens", usage: "/tokens", description: "Show token usage breakdown for active conversation"),
        SlashCommandItem(id: "new", command: "/new", usage: "/new", description: "Start a fresh conversation; in Iris, summarize and archive it"),
        SlashCommandItem(id: "clear", command: "/clear", usage: "/clear", description: "Clear current conversation messages"),
        SlashCommandItem(id: "archive", command: "/archive", usage: "/archive", description: "Move this conversation to the archive"),
        SlashCommandItem(id: "unarchive", command: "/unarchive", usage: "/unarchive", description: "Return this conversation to the active list"),
        SlashCommandItem(id: "role", command: "/role", usage: "/role [<name>|clear]", description: "Show, assign or release this session's role"),
        SlashCommandItem(id: "reflect", command: "/reflect", usage: "/reflect", description: "Trigger manual memory reflection and grooming"),
        SlashCommandItem(id: "guard", command: "/guard clear", usage: "/guard clear", description: "Forget this conversation's injection-guard blocks after a false positive; the next read is judged again"),
        SlashCommandItem(id: "vibecop", command: "/vibecop init", usage: "/vibecop [init|refine|tweak [here|global] <guidance>|show|clear]", description: "Initialize, refine from your approvals, tweak, or view Vibecop Guardian rules"),
        SlashCommandItem(id: "yolo", command: "/yolo", usage: "/yolo [on|off]", description: "Show or toggle YOLO mode (auto-approve ordinary tools in this session of yours; a critical approval Brian reserved for himself, or a write that grants permission, still asks)"),
        SlashCommandItem(id: "rename", command: "/rename", usage: "/rename", description: "Automatically rename current conversation"),
        SlashCommandItem(id: "update", command: "/update", usage: "/update", description: "Check for a new version of Iris"),
        SlashCommandItem(id: "sandbox", command: "/sandbox", usage: "/sandbox", description: "Check or configure subagent VM container runtime")
    ]
    
    /// The command words `AppState.sendMessage` runs: each item's first word, plus `/tokens`'s alias.
    static func knownWords(for identity: BuildIdentity = .current) -> [String] {
        commands(for: identity).map { String($0.command.split(separator: " ")[0]) } + ["/stats"]
    }

    /// The local reply to a message whose first word looks like a command and isn't one (#1808),
    /// or nil to send it as typed. Only a single lowercase word counts as a command attempt, so a
    /// path (`/usr/bin`) or a capitalised word goes to the model as before.
    static func unknownCommandReply(for text: String, identity: BuildIdentity = .current) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = String(trimmed.prefix { !$0.isWhitespace })
        guard token.count > 1, token.first == "/",
              token.dropFirst().first.map({ $0.isASCII && $0.isLowercase }) == true,
              token.dropFirst().allSatisfy({ $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "-") }),
              !knownWords(for: identity).contains(token) else { return nil }
        if let near = nearestCommand(to: token, identity: identity) {
            // The same escape as the reply below: a message can really start with a word one edit from a command (#1820).
            return "Unknown command \(token). Did you mean \(near)? Or put a word before it to send it as a message."
        }
        return "Unknown command \(token). Type / to see the commands, or put a word before it to send it as a message."
    }

    /// The known word within a small edit distance of `token`: 1 for a word of up to 3 letters, else 2.
    static func nearestCommand(to token: String, identity: BuildIdentity = .current) -> String? {
        let word = Array(token.dropFirst())
        let limit = word.count <= 3 ? 1 : 2
        var best: (word: String, distance: Int)?
        for known in knownWords(for: identity) {
            let distance = editDistance(word, Array(known.dropFirst()))
            if distance <= limit, distance < (best?.distance ?? .max) { best = (known, distance) }
        }
        return best?.word
    }

    private static func editDistance(_ a: [Character], _ b: [Character]) -> Int {
        guard !a.isEmpty, !b.isEmpty else { return max(a.count, b.count) }
        var row = Array(0...b.count)
        for i in 1...a.count {
            var diagonal = row[0]
            row[0] = i
            for j in 1...b.count {
                let above = row[j]
                row[j] = min(above + 1, row[j - 1] + 1, diagonal + (a[i - 1] == b[j - 1] ? 0 : 1))
                diagonal = above
            }
        }
        return row[b.count]
    }

    /// Returns matching slash commands for `input`.
    static func matches(for input: String, identity: BuildIdentity = .current) -> [SlashCommandItem] {
        guard let slashIndex = input.firstIndex(of: "/"), input[..<slashIndex].allSatisfy(\.isWhitespace) else {
            return []
        }
        let commandPart = String(input[slashIndex...])
        guard !commandPart.contains(" ") else { return [] }
        if commandPart == "/" {
            return commands(for: identity)
        }
        let query = commandPart.lowercased()
        return commands(for: identity).filter { $0.command.lowercased().hasPrefix(query) }
    }
}
