# MCP provider (Iris as an MCP server)

The reverse direction from the [MCP client](features.md#model-context-protocol-mcp): instead of
Iris loading external tool servers, a developer's own MCP client (Claude Code, another editor
integration, a script) can talk *to* Iris over a small, local, token-gated surface. Off by
default. Phase 1 (#1067) is a plain client↔Iris channel, never client-to-client relay; Phase 2
(#1066) adds, behind a second off-by-default setting, [guest sessions](#guest-sessions): a confined
model turn that answers each client's messages.

## What it is

A loopback-only HTTP listener speaking the [Model Context Protocol](https://modelcontextprotocol.io/)
wire format, built fresh per request: every request gets its own `MCP.Server` and transport pair,
authenticated and admitted before either exists. The self-report door and the mailbox are a
standalone surface with their own storage: they never touch `Conversation.history`, the
peer-cascade budget, or the taint model. A guest session (below) is the one part that does: it is a
hidden, never-persisted `Conversation` whose messages count toward the peer-cascade depth.

## Enabling it

**Settings → Integrations → Guest access** (#1088 S0) is where you turn it on and manage the clients
("guests": your own agents). Both of its switches are off by default and guarded
(`GuardedKey.mcpProviderEnabled`, `mcpGuestSessionsEnabled`): only Settings changes them, and a
`"true"` written from outside the app doesn't count. They take effect at once:

- **Accept guests** binds a loopback listener on `mcpProviderPort` (a dev build and the release build
  default to different ports, so both can run at once on one machine; the port has no Settings field).
  Off stops the listener, so no token works, and ends every guest session.
- **Let guests start their own sessions** is the second switch, below. Off ends every live guest
  session. It does nothing while Accept guests is off, and the section says so.

Each client authenticates with its own bearer token (`ProviderTokenRegistry`). **Add guest** takes a
name (lowercase letters, digits, `.`, `_` and `-`, up to 64, not `iris`), which becomes the client id,
and shows its token once, with Copy: Iris keeps it only in the Keychain and never shows it again.
**Reissue token** replaces it (the old one stops working at once) and keeps the guest's grant.
**Revoke** removes the token and the grant Iris wrote, and ends the guest's session. Settings and the
running provider share one registry, so a token or grant changed there applies with no restart.

## The messaging surface

Six read-only self-report tools (window owner, responder class, composer state, turn state,
activation state, a diagnostic event ring), each a bounded field — a bool, a count, a bundle
identifier, a class name — never a window title, transcript text, memory, or file content. The
window-owner tool specifically discloses the *frontmost* app's bundle identifier, which is not
always Iris — a client asking it learns what else has the user's focus, not only facts about Iris.

And a messaging/file-exchange surface addressed to Iris itself — `iris_send`/`iris_poll`/
`iris_discover`/`iris_status`/`artifact_put`, no recipient argument, no tool or method here lets
one registered client reach another. By default the surface only stores: `iris_send` writes a
message into the mailbox (capped at 500 pending per sender, 16 KiB of text and 8 file references
per message, swept after a 7-day TTL) and `artifact_put` stores bytes in a content-addressed store
(8 MiB per object, 200 MiB per client per day, a 2 GiB total cap, also swept after 7 days), and
nothing on the Iris side drains a sent message, so `iris_poll`/`iris_status` stay empty and a client
never receives a reply. Turning on the guarded `MCP_GUEST_SESSIONS_ENABLED` setting (off by default,
the second switch in Guest access, a `"true"` written from outside the app does not count, #678) changes that:
`iris_send` also starts one model turn in that client's own guest session, on the cheapest model
tier with the guest's tool floor, and the final answer comes back through `iris_poll`. Only the message text reaches that session: file references are stored and granted as before, but are not shown to it. A client
gets at most 12 such turns an hour (one more every 5 minutes), one turn at a time, and a turn that
cannot start (every guest slot taken, or the hourly limit) is a tool error, not a queued message.
A turn that fails or runs out of time is answered with a short failure message rather than silence.

## Security posture

- **Default-deny dispatch.** Every JSON-RPC method is checked against an explicit allowlist before
  any `MCP.Server` exists; an unlisted method is refused. An id-less notification not on the
  allowlist is accepted and silently dropped (per the MCP spec, a notification gets no response
  either way), not refused — only a request (one with an `id`) gets an error back.
- **Auth before anything else.** A bearer token resolves to a client id before the request body is
  even parsed; a missing, malformed, or unknown token gets a flat 401.
- **Separately budgeted, and only rate — not concurrency.** The self-report door and the
  messaging/file tools each have their own token-bucket budget on requests per minute, and guest
  turns have a third (12 an hour per client); none of these gates caps how many requests from one
  client run at once (a guest session does run one turn at a time per client). The one concurrency cap in this surface
  is the loopback listener's own connection limit (16 at a time, shared by every client).
- **Fail-closed storage.** The mailbox and the content-addressed artifact store are their own
  actors, entirely separate from the conversation-scoped attachment exchange; a read requires the
  requester to already be in that object's authorized-reader set — a correct hash alone never
  grants access.

## Guest sessions

*(#1066, Phase 2.)* With `MCP_GUEST_SESSIONS_ENABLED` on, an `iris_send` starts a turn in a **guest
session** and the answer comes back through `iris_poll`. The reply direction above is the whole of
it: a guest never gets an address a role session could message first.

- **What a guest is.** One hidden conversation per client id (not per MCP session), with its own
  engine under the `mcpGuest` principal. It is never persisted (a restart starts with none), never
  listed by `list_sessions`, and its prompt is the guest prompt alone: no `SOUL.md`, `USER.md`,
  workspace `AGENTS.md`, skills, facts or memory. It runs on the cheapest model tier.
- **The tool floor.** A guest declares and can call exactly `list_sessions` and `send_to_session`, plus,
  since #1417, `inbox_item` and `resolve_inbox_item` (below). Every other tool, and any argument those do
  not take (no `attachments`, no `to` other than a role, no `route_back` or `notify`), is refused at dispatch.
- **Inbox items (#1417).** While guest sessions are on, a guest turn is offered `inbox_item` (about 550
  more tokens of declaration a turn, 2,190 bytes on a 1,139-byte floor, and about 700 with `resolve_inbox_item`), and `resolve_inbox_item` once the guest has an item of its own to close. An
  item a guest raises is its client's (owner chain `guest:<clientId>`, so its sessions share it), shows
  `guest:<clientId>` as its source, and counts as having read outside content: a guest's timed veto is held
  for Brian at its deadline and never applies its default on its own. Its rate limit is the client's. Brian's
  answer goes to that guest alone, as a message from Iris in its mailbox, read with `iris_poll`, so it
  arrives even if the guest has disconnected, and no turn or budget is spent. A guest can't route it to a role
  or notify anyone. It counts as delivered once a poll returns it; the mailbox is memory only, so an answer
  not yet returned is filed again after a restart. A revoked client's answer is noted on the item, naming the
  client, and sent nowhere else. The stale sweep never marks a guest's item stale, since its conversation
  is reaped with every session. Its YOLO mode is never on, and a role session's turn that a guest
  message started or steered asks for approvals as usual for that turn (#1119): no saved Always Allow rule, exact or prefix, answers for it either (#1141).
  Neither the `~/.iris` file carve-out nor a Vibecop approval answers for such a turn either: the call asks
  the person (#1150, #1151). The one exception (#1088 S4): a `run_command` in the sandbox, in the role session's own
  worktree (its working directory, links resolved, inside the workspace), with nothing else mounted (no added folders,
  grant mounts or home) and no internet, is judged as on the role's own turn, by its saved rules (global ones too) and
  Vibecop, whose DENY still refuses. "No internet" is #1088 S3's isolated network: a service on the Mac that listens on
  its network address (all interfaces, or `en0`) stays reachable from it, as measured for [jobs](jobs.md); one bound
  only to `127.0.0.1` wasn't measured. A guest's turn can't move that worktree, since `set_workspace` is owner-only.
  A guest-steered call outside that exception asks, and its approval card says which condition it missed: not a
  `run_command`, on this Mac rather than in the sandbox, outside the worktree, something else mounted, or networked (#1652).
  For the last two it also says where to change the cause: the conversation's **Manage Directories...**, **Stop Letting
  the Sandbox Write This Folder**, or, for a job's grant, `/jobs narrow` to take the mount or the network away in place,
  re-creating the job for anything wider, or `/jobs delete` (#1673, #1683). The model never sees the card's text, only the refusal.
  That turn is not offered, and a call that arrives anyway is refused at dispatch for, every tool the tool class
  table (`ToolClassTable`, #1015 gap A) calls owner-only: the Google tools (mail, Drive, Docs, Sheets, calendar,
  tasks), `github_approve`, `list_jobs` and `get_job_run` (#1195), the session roster (`list_sessions`,
  `describe_session`, #1293), job scheduling (`schedule_job`, `register_directory_watcher`, #1294), `set_alarm` (a later turn would run without the guest's stamp), `set_workspace`
  (it re-points which `AGENTS.md` reaches the prompt) and any tool the table has no row for, which is an MCP
  server's or a plugin's. None of them has an approval step, and a job it made would have run as the owner.
  `vcs` acts as Iris's own GitHub account (#1088 S1): a guest-steered turn holds that account only when the guest's
  grant ticks it (#1088 S2, below), and is refused `vcs` otherwise; a session bound to a profile has `vcs` only when the
  profile grants that account ([GitHub identity](github-identity.md)). The
  same rule applies to any turn whose binding is not the owner's, so a session bound to a role profile loses
  them too, and so do the subagents and graders it delegates to, which carry its binding (#1306). A new built-in tool fails `ToolClassTableTests` until it has a class. The memory tools (`search_memory`, `search_conversations`, `read_conversation` and the writers
  `save_fact`, `manage_fact`, `update_memory`, `update_user_profile`, `update_soul`, `create_skill`,
  `update_skill`, `delete_skill`) are offered but refused by the turn's own access binding (a guest's memory
  tier is below what they need, #1224); the memory writers are also held for the person's approval (#813).
  The role session's own prompt (`SOUL.md`, `USER.md`, `memory.md`, skills) still carries what it carries.
- **The per-client role allowlist.** A guest reaches only the roles its client was granted: the role
  checkboxes on its row in Guest access, which offer every role a session holds (and any the grant
  already names). The grant lives in the access-profile store (`profiles/`) and nowhere else: a guest is
  mapped, as `(mcp, iris-mcp-provider, <client id>)`, to a profile whose `peerRoles` are the roles it may
  address. A guest with no mapping has no roles, and a store that cannot be read gives it none. The
  Keychain roles item (`iris.mcp.provider.roles`) older builds read as a fallback is retired (#1088 S0):
  when the provider starts it copies any roles there into the store (a guest that already has a mapping
  is left alone) and then deletes the item. Roles held there for a client id with no token are not
  copied: no guest has that id, and a later registration of it starts with no roles. No build could write that item from the app, so in practice
  it is empty. If a guest's roles can't be copied (the store can't be read, or a profile file is in the
  way), that guest has no roles, Guest access names it, and the item is kept so the next start tries
  again. The same row has a tick for **Iris's own GitHub account** (#966), offered once its token is set
  up: it records that the roles this guest steers may spend that account for it
  (`AccessProfile.credentials`, #1088 F1). With it ticked, a role turn the guest steers may use `vcs` as that role (#1088 S2): the guest's send stamps the account on the turn, only when the role's own binding allows it too (a role bound to a profile the guest's isn't comparable with falls to the guest floor and gets none), and the guest's own session still holds nothing. That covers `vcs`'s reads, on every repository on the GitHub tools' allowed list (Settings → Integrations → GitHub), private ones included, and what the role reads can reach the guest (the section says so under the tick). It also covers a push to the role's own `agent/<role>/` branches (never a force push) and a draft pull request from one, while the guest's own message is the conversation's only untrusted text (a command run in the role's offline sandbox doesn't count; a networked or host command, or any file read, does) (#1088 S2b): a guest's message is outside text, so every other write (a comment, a ready) meets the taint rule, and a non-draft request is refused. `github_approve` is refused on any guest-steered turn. The gate reads the grant on every call, so a narrowed or removed grant reaches a live
  guest's next send; a guest's other limits (tools, credentials, memory writes) are fixed by the guest
  floor and cannot change for a live session. A mapping you wrote by hand is never changed or deleted
  by the provider, and survives a revoke (the token is still required); Guest access shows it as
  "managed elsewhere" and doesn't let you change it. One the provider wrote itself is removed on revoke. The default is empty: a guest with no role can message nobody. It cannot name `iris`, a session id, a name, a topic or another guest. A role session
  answers a guest only with `in_reply_to` (the guest is hidden and has no address); once the guest
  session is closed or reaped, that reply is refused as "no longer active".
- **What a role session sees.** A guest's message arrives framed as a request from an external MCP
  guest, naming the client id the harness stamped (never text the guest wrote), marked as not from
  the user and not from the system. It starts at hop depth 1 and each ping-pong round adds one, up
  to the usual `maxSessionCascade`.
- **Cost.** Guest traffic **spends the owner's tokens**: the guest's own turn and every turn it
  causes in a role session. The bounds are per turn and per client rate, not a budget: one live
  session per client, at most 4 live at once (a fifth client gets a busy error, nothing is queued),
  a session closed after 15 idle minutes (a turn in flight is never reaped; the clock restarts when
  it ends), 12 turns an hour per client (one more every 5 minutes), one turn at a time per client,
  a per-turn ceiling of 30,000 weighted tokens and 180 seconds, and **500,000 tokens per client per
  UTC day** (all `GuestSessionDriver`'s named constants). A client that has used its day's tokens is
  refused, and the message it sent is not queued; the count restarts at 00:00 UTC. The cap is
  checked when a turn would start, so one turn in flight at the limit can run it over: by up to
  the per-turn ceiling plus the model round that crosses it. A round a timed-out turn was in the
  middle of is not counted. A turn that fails or times out is answered with a short failure message.
  `GuestSpendLedger` tallies each client's tokens, and that tally is what the cap reads. The day's count
  is kept in the conversation store (`guest_spend`, one row per client: the UTC day and the tokens spent
  that day), so a restart does not refill a day's allowance (#1135); a row from an earlier day is replaced
  by the next add, never summed. A row that does not read counts that client as spent for the day (never as zero), and a row whose client cannot be read refuses every client until the day turns. A store that cannot be read refuses the send in the moment, with the reason in the provider's log ("guest spend ledger could not be read (...)"), re-reads on the next send, and clears as soon as it reads again; it is not a lock until midnight, and it never refills a cap (every client counts as spent while it is unreadable, and spend tallied in the meantime is added to what the store has once it reads). A client with no row has simply spent nothing. The lifetime total beside it is memory only. Revoking a client does not
  clear its day's count, so re-issuing an id does not reset its cap. A2A peers' tasks keep their own rows in the same
  table, keyed `a2a:<peer>` (a client id can't contain `:`), so a row whose client can't be read refuses them too (#1575).
- **The flag.** `MCP_GUEST_SESSIONS_ENABLED` is the second switch in Guest access, a guarded setting,
  off by default (off is its protective value): a `"true"` written from outside the app is not carried
  across an upgrade and an unreadable settings item loads it off. Off, `iris_send` is exactly the
  mailbox above. It is read on every `iris_send`, and turning it off ends the live guest sessions.
- **Revoking and stopping.** Revoking a client closes its session even if the token revoke fails
  and clears its turns bucket, so a re-issued id starts fresh. An idle reap deliberately keeps the
  bucket: clearing it there would let a client reset its hourly limit by waiting out the TTL.
  Stopping the provider closes every live guest session. A reply is never filed for a client that
  was revoked while its turn ran.

See [docs/superpowers/plans/2026-11-11-mcp-provider-phase1.md](superpowers/plans/2026-11-11-mcp-provider-phase1.md)
for the full design history and the invariants this surface is built against.
