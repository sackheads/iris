# Agent Profiles

An agent profile is a named starting point for a conversation: a role, some text added to its system prompt, a narrower set of tools, the skills it sees, and a model tier. You start a conversation on one from the profile button beside **New Conversation**, at the foot of the sidebar; **New Conversation** itself still starts an ordinary one. The menu shows each profile's role when it differs from its name. A conversation that already exists can take one later, from its right-click menu (see [Applying a profile later](#applying-a-profile-later)).

## The files

Each profile is one Markdown file in Iris's settings folder, `~/.iris/config/agent-profiles/<name>.md` (`~/.iris-dev/...` for a dev build). **Open Agent Profiles Folder** in that menu reveals it in Finder. Iris writes three examples (reviewer, researcher, writer) the first time the folder is created, and never again: one you delete stays deleted.

```markdown
---
role: reviewer            # optional; becomes the conversation's session role
tier: hard                # optional; easy | medium | hard
skills: [code-review]     # optional; omitted = your usual skills
tools: [read_file, run_command]   # optional; omitted = the usual tools
vibecop: allow swift build and swift test   # optional; guidance for Vibecop in this profile's conversations
---
You review pull requests for this repository. Read the whole diff first, ...
```

- **The name** is the file name, with lowercase letters, digits and dashes. A `name:` line, if present, must match it.
- **The body** below the frontmatter is added to the system prompt, under `# Agent Profile: <name>`.
- **`model:`** names one specific model, as `provider/model` (`anthropic/claude-sonnet-5-5`, `deepseek/deepseek-v4-pro`), split at the first `/`, so the model id may hold one. The conversation's turns run on it, by the same checks a [subagent's provider](delegation.md) gets: a provider that's unknown, switched off, keyless or moved is refused, never swapped for another model. A refused turn says why in the chat; a `/loop` tick also pauses the loop and leaves one Inbox notice for it. The conversation's own `/model` wins over `model:`, as it does over `tier:`. One that doesn't read (Claude Code's `model: sonnet`, say) is ignored with a note in the profile's notice. Settings → Models → **Agent profiles** shows each profile's model and sets it with a picker: Default (the primary at the profile's `tier`) or any model of a usable [provider](features.md#providers). Picking rewrites only the file's `model:` line, and refuses a file edited on disk since Settings read it; a `model:` that doesn't read is shown, not rewritten. A new conversation, or Apply Agent Profile, takes the change; a running conversation keeps its model. A model that can't be used reads "unavailable" there with the reason, the profile menus add "(model unavailable)" to its name, and the model lights' detail says why; one with no known rate reads "estimated cost". Its turns are priced at that model's own rate, as a subagent on it would be ([token usage](token-usage.md)). Vibecop, the prompt-injection guard, compaction's summary and a goal's grader stay on your primary model (#1429).
- **`vibecop:`** is guidance for Vibecop, the guardian that pre-screens this conversation's commands (#1005): one line, or a `|` block of indented lines (a folded `>` block or a list does not read, and the profile shows as unusable). It is added to the prompt Vibecop judges with, after the global and workspace rules and before anything the conversation's own `/vibecop tweak` added, 4 KB at most. It only adds allowances inside Vibecop's built-in rules: the host read-only gate still decides what an approval may run, a guest-origin turn is not given it and still asks you, except for a sandboxed command in the role's own worktree with nothing else mounted and no internet (#1088 S4), and a subagent of the conversation does not inherit it. It applies only while the file reads; if the file is missing or broken the guidance is dropped, not kept from the last good read. See [Vibecop](vibecop.md).
- **`network: on`** is the network switch, and **`github: on`** the GitHub switch, both off when absent (#1837): its role
  sessions' commands get the internet on your own turns, and with `github: on` Iris's GitHub token too (`github: on`
  turns the network on whatever `network:` says). Read [Network and GitHub](#network-and-github) before turning either on.
- **Lists** can be written inline (`[a, b]`) or one `- a` per line.
- **Errors:** a file that doesn't parse shows in the menu as unusable, with the reason.
- **Names that match nothing:** a name in `tools:` or `skills:` that isn't one of Iris's tools, one of your MCP servers (`mcp:<name>`) or tools, or one of your skills is ignored. The menu marks such a profile "(unknown names)" and lists them on hover, and a conversation started on it, or given it later, says so once, so a typo doesn't quietly leave a conversation with fewer tools than you meant.

**Editing in Settings (#961).** Settings → Models → **Agent profiles** → **Edit…** opens a profile's prompt, role, tier, `tools:`, `skills:`, `vibecop:` and its **Network** and **GitHub** switches (its model has the picker above; ticking GitHub shows Network on with it). Tools and skills are each **All (default)**, which writes no list, or **Limit to a list…**, a checklist of what this launch knows plus any name the file already has, kept even when it's unknown now (#1854). They're focus, what the profile's conversations are offered: narrowing lowers prompt cost and tool eagerness. It isn't a permission: approvals don't change, and a command can still do what a left-out tool would, though a call to a left-out tool itself is refused, since it isn't declared. Saving rewrites only the keys you changed and the body, keeping every other line, comments and unknown keys included, and line endings. It refuses a file edited on disk since Settings read it, a key written in a form it can't safely replace (two lines of it, a value continued on indented lines), and any result that wouldn't read back as exactly your edit: nothing is written then. A prompt over 32 KB or guidance over 4 KB is saved with a warning. The editor says when open conversations or running loops use the profile, since they take the change on their next turn or tick. A file that doesn't read isn't editable there; fix it in the file. **New Agent Profile…** makes one from a short template (a tier and a prompt to replace); **Duplicate…** copies a profile byte for byte under a new name, rewriting only its `name:` line if it has one; neither ever replaces an existing file. A conversation remembers its profile by name, so one still naming a profile you deleted takes up a new profile of that name on its next turn; New says so when any does. A copy keeps the source's `role:`, as two conversations on one profile already share it; the session role stays unique among open sessions either way, numbered when it's taken. **Delete…** moves the file to the Trash, so it can be put back, after a confirm that says which open conversations or running loops use it: they keep running on the copy they last read.

The folder is one Iris protects. The agent can't write a profile without asking you, and no background job can write one at all. Settings' editor is your own edit, not the agent's: no tool reaches it.

**What applies:** all of it: the system-prompt text, the role, `tools`, `skills` and `tier`.

## Skills and tier

- **`skills:`** replaces your usual skill list (and any `/bundle`) for that conversation: the model is shown only those skills. A name that isn't one of your skills is simply not listed. Without `skills:`, the conversation sees your usual skills.
- **`tier:`** is the model tier the conversation runs on (easy, medium or hard, each the model Settings → Models names for it).
- **`/model easy|medium|hard`** in a conversation sets that conversation's own tier, which wins over the profile's; `/model default` clears it again, back to the profile's tier or the usual default. `/model` alone says which tier the conversation is on and why. A subagent keeps the tier its delegation asked for.
- **The PRI light's details** name the model the current conversation runs on, and where its tier came from.

## Tools

With a `tools:` list, a conversation is offered only those tools, and a call to any other is refused with a line naming the profile. Without one, it gets the usual tools.
- **MCP and plugin tools** are named as the model sees them. `mcp:<server>` stands for every tool that server offers.
- **Always kept:** the tools `/goal` and `/rename` work through (`goal_complete`, `propose_goal_contract`, `rename_conversation`, `reach_checkpoint`, `amend_goal_contract`, `delegate_milestone`, `waive_criterion`), and `schedule_next_tick`, which paces a self-paced `/loop`. They're offered only during their own flow anyway.
- **Messaging other sessions** (`send_to_session`, `list_sessions` and the rest) isn't kept: list those tools if the profile should talk to peers.
- **Memory reflection still works.** On the turn where Iris consolidates memory, the tools that turn uses (`update_soul`, `update_user_profile`, `update_memory`, `create_skill`, `update_skill`) stay offered. They write the same memory any conversation does.
- **Subagents** a profiled conversation starts get the same narrowing, at any depth, so delegating can't go around it. The goal grader keeps its own tools.

## A profile only adds and narrows

A profile adds prompt text, picks a role, narrows the tools and skills offered, and picks a tier. **It never approves, allowlists, grants or unlocks anything** itself; the one thing it can add is `vibecop:` guidance, which Vibecop reads when it judges a call, and Vibecop's own rules and the host read-only gate still bound what an approval may run. A profile's tool list is for focus and token cost, not security. What runs without asking is decided only by your allowlist, Vibecop, your approvals, and a job's profile.

Profiles don't apply to the pinned Iris conversation, to a subagent's own conversation, or to a job run.

## A conversation follows its file

A conversation remembers its profile by name, and **the file is the source**. Edit the file and the conversation uses the new version on its next turn, with a system line in the chat saying so, including for an edit made while Iris was closed.
- **The cost:** an edit changes that conversation's system prompt, so its next turn starts a fresh provider prompt cache. That's expected.

**A missing or broken file:** each time the file reads cleanly, Iris keeps a copy of it with the conversation. If the file is deleted, renamed or stops parsing, the conversation keeps using that last good copy, so a narrowed conversation never quietly widens. A system line in the chat says so once and names the parse error, and the sidebar shows the profile as "(last known)".

**Clear Agent Profile** in the conversation's right-click menu removes the profile and its copy. The conversation then runs as an ordinary one. It's the only way to drop a profile.

## Applying a profile later

**Apply Agent Profile** in a conversation's right-click menu puts a profile on a conversation that already exists, or replaces the one it has; the current one is checked.
- **From the next turn:** the history stays as it is, and a turn already running finishes on the profile it started with. A line in the chat says the profile was applied, and names the one it replaced.
- **A file that can't be read** is refused with a line saying why, and nothing changes.
- **Only you can apply one,** from that menu: no tool, command, system event or job can. Swapping to a profile with more tools widens the conversation, and that's yours to do.
- **Not offered** for the pinned Iris conversation, a subagent's conversation or a job run, as at creation.

## Network and GitHub

A role session's host commands run in [the role sandbox](loops.md), which has no network. Two switches open it for one
profile (#1837), each a line in the file or a tick in Settings' profile editor:
- **Network** (`network: on`) gives the internet alone: `curl`, a public clone, a package download. No token.
- **GitHub** (`github: on`) gives the internet and Iris's GitHub token, so its sessions can clone, fetch, push, read and
  review pull requests and use `gh` on any repository Iris's GitHub account can reach. It turns Network on with it.

A role session whose switches are both off is told so before it runs anything (#1885): one sentence at the end of
`run_command`'s description says its commands have no network access and git has no ssh, so fetches, clones and installs
will fail. It follows the profile, not the turn, so it reads the same on every turn of the session. A session with a
switch on gets no such sentence, even on a turn the switch doesn't open (one that isn't yours, or a guest steered).

A profile that only searches the web needs neither: `search_web` runs outside the sandbox, and so does an MCP fetch
server. Network is for a command that reaches out itself. On a turn of yours, every host command in that profile's role
sessions gets (the token only with GitHub):
- **The internet:** outbound connections to any address, and the one system socket macOS resolves names through.
  Inbound stays this Mac's loopback only, and every other Unix socket stays shut (an ssh or gpg agent's, Docker's).
- **Iris's GitHub token:** as `GH_TOKEN`, so `gh` works, and as git's https credential for `github.com` only, so `git
  clone`, `fetch` and `push` work. `gh` keeps its settings, cache and state in the run's own temporary folder. With no
  token set in Settings → GitHub, the GitHub switch gives the internet alone, as Network does, and the editor says so.
- **A checkout folder:** `$IRIS_CHECKOUTS`, one per session, for clones of other repositories. The workspace itself
  can't hold one (its `.git` and instruction files stay unwritable, switch or no switch), so a session clones there
  and works on it across commands. It lives in macOS's temporary folder, which the system clears after about three days
  untouched: it's scratch, not storage, a long-running review loop should expect to clone again, and a large clone
  counts against your disk. Only this session's own turns with a switch open can write it, never another session or a guest-steered turn.
  The session's git runs there with the role's overrides (no hooks, no fsmonitor), but the
  clone's own `.git` is the session's to change, so don't run git there yourself without checking its `.git/hooks` and
  `.git/config` first. A role command otherwise gets
  the environment Iris itself was started with, less anything named like a secret (`*_TOKEN`, `*_API_KEY`,
  `*_SECRET`, `*_PASSWORD`, `AWS_*` and the like; see [Loops](loops.md)) and the credentials in any URL it keeps
  (#1844), so a terminal's own `GH_TOKEN` never arrives, switch or no switch, but a secret under an ordinary name,
  outside a URL's userinfo, would. A secret its profile names arrives on
  purpose ([Secrets](#secrets)).

**Reviewing a pull request needs no clone.** `gh pr view`, `gh pr diff` and `gh pr checks` (with `-R owner/repo` for
another repository) and `gh api` read it all, and in the workspace's own repository `git fetch origin
pull/<n>/head:pr-<n>` then `git checkout pr-<n>` checks one out. Clone only to build or run another repository's code,
which runs that code with the token (below).

What doesn't change: the credential stores stay unreadable (your own `gh` login, `~/.ssh`, the Keychain), the writes
stay limited to the workspace, Vibecop still judges, and protected writes still ask you.

**Only your own turns.** A turn a guest steered gets neither, and nor does a session bound to an access profile; the
sandbox VM's network follows the same rule. A turn another of your own sessions steered with `send_to_session` counts as
yours, as it does for `vcs` and the VM's network. A job run never gets either: jobs have their own grant, not this
switch. A `/loop` in such a session is yours, so its unattended ticks get both. A switch applies from the session's
next turn. To turn one off, set `network: off` or `github: off` (or untick it in the editor): a session keeps the last
copy of its profile it read while the file is missing or unreadable, so deleting or breaking the file doesn't turn it
off.

**The risk, accepted on purpose.** With Network, anything the session can read can be sent anywhere. With GitHub, the
session also holds Iris's GitHub token with everything that token can do. Any process the session runs gets them, a cloned repository's own build and install
scripts included (an npm `postinstall`, a Makefile, a SwiftPM plugin): reviewing a pull request by building it runs its
code with the token. Text from an outside repository or page can carry instructions, too. So:
- **Give Iris a fine-grained token limited to the repositories these sessions need** (read, plus pull requests and
  issues where they comment or review; [GitHub identity](github-identity.md)). The token's own scope is the boundary:
  `gh` and git with it reach any repository the token reaches, whatever Iris's own list of allowed repositories says.
- **A command that prints the token puts it in the conversation**, and from there in what the model is sent. Iris
  replaces the token in a command's output where it appears as it is, which catches an accidental `env`, but that's a
  convenience, not a boundary: an encoded or split print, or one the command sends somewhere, gets past it.
- **Iris's own environment reaches the session's commands, less anything named like a secret and the credentials in
  its URLs.** A secret kept under an ordinary name in the environment Iris was started with, outside a URL's userinfo,
  has the internet too. With either switch on, the command's own
  shell reads none of your startup files (it runs as `zsh -f`, with no `ZDOTDIR`, and no `BASH_ENV` or `ENV` for a bash or sh it starts), so an export in `~/.zshenv` doesn't
  reach the command itself, and a command that needs a `PATH` entry from there won't find it either. A shell or script
  the command starts in turn still reads its own startup files, `~/.zshenv` included.
- **Any file the session can read can be sent out.** That's everything outside the credential stores above: your
  documents, your other projects, anything in your home folder the sandbox doesn't deny.
- **A turn a guest steered can leave files behind.** In the session's workspace it can leave a build file or script
  that a later turn of yours, with a switch on, would run with the network (and the token, with GitHub); review what changed before
  building after a guest has steered. The checkout folder is safe from that: only a turn a switch is open to can write
  it, and no other session can.
- **Your local network is reachable too.** macOS's sandbox can only allow every address or none, so a printer, a router's
  page or a service on the LAN is as reachable as the internet while either switch is on.

## Secrets

A role session's commands get nothing named like a secret from Iris's own environment ([the role sandbox](loops.md)).
One that needs one, such as an `NPM_TOKEN` for a private registry, gets it by name from its profile (#1847):

```
env: [NPM_TOKEN, PYPI_TOKEN]
```

or **Secrets passed** in the profile's editor, beside the Network and GitHub switches. The values live in Iris's
Keychain, set under Settings → Models → **Secrets for agent profiles**, one value per name, shared by every profile that
names it. Settings writes or clears a value and never shows one back. A dev build keeps its own values.
- **Every session using the profile gets them**, on your own turns only, as with the switches: a turn a guest steered,
  directly or through another session, gets none, nor does a session bound to an access profile. A turn another of
  your own sessions steered with `send_to_session` counts as yours, and so does a `/loop` there: its unattended ticks
  get them, with nobody watching. A subagent gets its delegating conversation's names too. A read Vibecop approved on
  its own never gets them: it keeps its fixed environment.
- **Names are strict:** capital letters, digits and `_`, at most 16 a profile. A name the role sandbox sets or removes
  itself is refused, and the profile doesn't read until it's gone: `PATH`, `HOME`, `TMPDIR`, `SHELL`, `ZDOTDIR`,
  `BASH_ENV`, `ENV`, `SSH_ASKPASS`, and anything starting `GIT_`, `GH_`, `IRIS_`, `XDG_`, `DYLD_` or `LD_`. The GitHub token is the
  GitHub switch's, never a pass-through.
- **A name with no value set** is left out, and a command that fails names it in one line. On a turn they aren't
  passed on, a failed command says only that the profile's secrets weren't passed, naming none. A command that
  succeeds says nothing.
- **A value printed back is replaced with `[secret NAME]`**, for values of 8 characters or more: as it is, and in its
  base64, hex, percent-encoded and JSON-escaped spellings. That's a convenience, not a boundary: anything the command
  runs can use the value, transform it another way or send it out,
  with Network on, a cloned repository's build scripts included. Pass only what the profile's sessions need, and usually
  Network with it, since a registry token is no use without the network.
- **Profiles only:** a job has no `env:` of its own, and nothing passes a secret by pattern.

## Roles

A profile's `role` is the conversation's session role (see [Sessions](sessions.md)), given when the conversation starts, or when a profile is applied to a conversation with no role yet. A conversation that already has a role, from `/role` or an earlier profile, keeps it when another profile is applied, and the chat says so. If another active session already holds that role, the conversation gets the next free numbered one, `developer-2`, `developer-3` and so on, and the chat says which (#1856). So two to four sessions on one profile are all role sessions, sandboxed alike, and each is its own address and has its own `agent/<role>/` branches. The first keeps the bare role; a number frees up when its session is deleted or gives it up (`/role clear`); a role holder can't be archived. A session given a role this way is also named after it, in the sidebar and to its peers (`name:`), unless it already has a title or a session card of its own (#1829). It keeps that name: the automatic rename after its third message skips it, and `/rename` still renames it. A role too long for the suffix is cut to fit 32 characters. Roles are addresses, so they're never taken from another session automatically. `/role` still works afterwards and changes only the role.

The sidebar shows the profile under the conversation's title, and the role too when it differs from the profile's name.
