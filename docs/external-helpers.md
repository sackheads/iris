# External helpers

Iris can hand one self-contained task to a coding agent CLI installed on this Mac, `claude` (Claude Code) or `agy`, and
use its answer (#1851). The model does it with the `delegate_external` tool, in one of your own conversations, on a turn
you typed. The CLI works in the conversation's workspace with its own tools, its own approvals and your own login, on this
Mac and outside Iris's sandbox. Iris doesn't judge or sandbox what it does there: that's the CLI's own approval model,
under the ceiling you set.

**Above Plan, the CLI can write anything its own tools allow in the workspace, including files Iris's own tools always
ask about, even under `/yolo`:** `.git/config` (whose `core.fsmonitor` or `core.hooksPath` runs a program on the next git
command, Iris's own included), git hooks, `.envrc`, `.vscode/tasks.json` and the workspace's `.claude/`. A change to a file
in the workspace's `.iris/` makes Iris treat that file as untrusted until you review it again (#625). The ceiling you pick
is your consent to that; Settings says so beside each picker.

## Turning one on

Settings → Integrations → **External helpers** has a row for each CLI:

- **The switch**, off by default. Iris offers the tool only when at least one CLI is switched on and found on this Mac
  (the row shows the path it found, or "Not found on this Mac").
- **Highest mode**: Plan (read only), Accept edits (the default) or Auto, the CLI's own auto mode. A call asking for more
  runs at your ceiling, and its result says so.

Both are guarded settings, so a command run on the host can't change them (#678); an unreadable settings item reads as
off, with Plan as the ceiling.

## When it runs

- **Only on a turn you type**: never on one another of your sessions, a guest, an Inbox answer, an alarm or an event
  started, even in your own conversation, and never from a background job, a `/loop` tick, a subagent, an MCP guest or
  an A2A peer. Not in a role session either, or in a conversation that runs its commands in the container sandbox: the CLI runs
  on this Mac, so it would step outside a boundary you chose.
- **In the conversation's workspace**, with its extra folders passed as `--add-dir`. With no workspace bound it isn't run.
- **One at a time per conversation, in the foreground, for up to 15 minutes.** Stop (or Esc, or `/stop`) ends it and
  everything it started.
- **The model asks for a mode.** Plan is the default; it passes `accept_edits` when the task needs files changed.

## What it asks, and what comes back

- **Iris asks you before it starts once the conversation, or the one it was delegated from, has read content from outside
  this Mac or another session's message**: a model that read someone else's text shouldn't start an agent on your Mac unasked. What counts is every
  tool's output except the ones below, so: a web search, an MCP tool, a Google tool, `vcs` reading someone else's pull
  request, issue or comments, `ask_peer`'s answer, a shared `iris-artifact://` file, a subagent that read any of these, a
  guest's message, and an Inbox item whose sender had itself read outside content. **A message from another of your
  sessions makes it ask too**, whatever that session read: its words are still in the context on your next turn and
  could steer it. The card's **Allow in This Conversation** stops it asking there again.
- **What doesn't count: a command's output and your own files.** Anything `run_command` prints is treated as this Mac's
  own, including a host `gh` read such as `gh pr view --comments` or `gh issue view`, `curl`, and a cloned repository's
  history, so a stranger's words that arrive that way don't make it ask. Nor does a file you read (outside the parts of
  Iris's folder that hold others' text), or what Iris's own tools return. This is the same line the sandbox's
  outside-text ask draws ([vibecop.md](vibecop.md), #925).
- **`/yolo` skips that ask**, as it does a send after outside content.
- **Its answer is outside text.** It goes through the injection guard like any tool output, and the conversation counts
  as having read outside content from then on, since the CLI may have browsed and Iris can't tell. So after a delegation,
  a second delegation, a public `vcs` write or a send in that conversation asks you once (unless `/yolo` is on).
- **A failure** shows the exit status and the end of the CLI's error output. A login problem looks like any other failure:
  the result says to run `claude auth login` or `agy login` in Terminal if that's the cause.

## What the CLI is given

- **Your login, never an API key.** Anything named like a secret in Iris's environment (`ANTHROPIC_API_KEY`,
  `GEMINI_API_KEY` and the like) is removed from the child's, so it uses your subscription, and a URL in what's kept
  loses its credentials, as for a role command ([Loops](loops.md), #1844).
- **No prompts it could wait on.** Its input is closed; `claude` runs with permission prompts denied automatically, and
  `agy`'s print mode does the same.
- **claude loads only your own settings** (`--setting-sources user`). Its print mode skips the workspace trust dialog, so
  without this a cloned repository's own `.claude/settings.json` and hooks would run unasked. The cost: your own
  repositories' project-level `.claude/` settings don't load either. Your `~/.claude` settings, hooks and MCP servers do,
  and the repository's `CLAUDE.md` is still read as context, which is part of why outside input asks first.
- **agy reads the workspace's own `.gemini/` config, which can allow its tools without asking**, and has no flag to skip
  it. Above Plan, only point it at repositories you trust; Settings says so beside agy's ceiling.
- **Never** `--bare` (which swaps your login for an API key) or `--dangerously-skip-permissions`.
