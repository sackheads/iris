# Jobs

A job is a stored instruction that runs without a conversation open: a recurring prompt
(`schedule_job`), a recurring script with no model at all (`schedule_job` with `script`, see
"Script jobs"), or a directory watch (`register_directory_watcher`). Both tools create a `Job` row
in the `jobs` table of `~/.iris/conversations.sqlite` — the same database every conversation lives
in, not `UserDefaults`. Jobs survive an app restart.

The two pre-ledger `UserDefaults` keys (`iris_scheduled_jobs` and `WATCHER_RULES`) are deleted on
first launch of a build with migration v9, and whatever they held is dropped rather than imported:
no install outside development ever had a real job in them. How many records went is logged once,
and if there were any the app posts a one-time notice into the open conversation saying what was
dropped and to recreate it with `schedule_job` or `register_directory_watcher` — a console line is
not something anyone running a Mac app reads.

This document covers deliverables 1 to 4½ of `#187` (see `docs/agency/agency.md`,
`docs/specs/2026-09-21-agency-model-and-ledger.md`, `docs/specs/2026-09-21-agency-runtime.md`,
`docs/specs/2026-09-22-agency-watches.md` and `docs/specs/2026-09-23-agency-job-grants.md`): the
job model, the cron subset, the schedule aliases, what happens on sleep, what a fire actually does
— a run in a hidden conversation of its own, a row in the run ledger, and one event card (a
built-in job and a script job have no conversation and no model turn; see "Built-in jobs" and
"Script jobs" below) — the
gates, limits and retries around it, what a directory watch does with a burst of saves, what a
`mutating` job may be granted so that it can do its work unattended, and `iris --run-job`, which
fires one job from a terminal and prints the row it wrote.

## Creating a job

- `schedule_job` creates a job that fires on a schedule: a cron expression, a plain interval, or
  the older `minute`/`hour`/`day`/`month`/`weekday`/`weekdays` fields (below).
- `register_directory_watcher` creates a job that fires once files under a directory have changed
  and then gone quiet for a few seconds (see "Watches"). Watch jobs are named after the directory's
  last path component. A watch belongs to the conversation that registered it: watching the same
  directory again *from that conversation* updates its watch in place — only the arguments you
  give are changed, except the grant, which is stored exactly as the new call names it (naming
  neither `mounts` nor `network` removes the one it had; see "Grants") — and the watch is
  switched back on if it was paused — while watching it from
  another conversation creates a second watch with a suffixed name, and the tool says how many
  watches the folder now has. Two standing orders on one folder are two orders; each runs on every
  change.
- A `schedule_job` that also carries a gate (`gate_url`, `gate_path` or `gate_script`) is a
  **polled** job: the cadence decides how often the gate is checked, and the gate decides whether
  the job actually runs. See "Gates" below.

Every job needs a unique name. If the requested name (or a slug of the prompt) is already taken,
`-2`, `-3`, … is appended until it isn't — unless you gave the name explicitly and the job with
that name is a scheduled or polled job created in *this* conversation, in which case `schedule_job`
**replaces** it: schedule, prompt, profile, policy and grant are taken from the new call, and its
id, destination and run history are kept (the result says so). A watch is never replaced this way
— it keeps its folder-slug name, and a scheduled job asked for that name is suffixed like any
other collision — and neither is a job another conversation created. Omitting `mounts` and
`network` on a replacing call removes the grant (see "Grants").

Three of the job's policies can be set at creation, and each defaults to the quieter answer:

| `schedule_job` argument | Values | What it decides |
| --- | --- | --- |
| `overlap` | `skip` (default), `queue` | What a fire does when the previous run is still going: drop it and record the drop, or hold exactly one and take it when that run ends |
| `catch_up` | `coalesce` (default), `skip`, `replay`, `replay:N` | What a wake does with occurrences missed while the Mac slept (see "What happens on sleep"). A bare `replay` uses the cap of 5; a negative cap is read as the typo it is and takes that default. The object form the policy itself stores, `{"kind": "replay", "cap": N}`, is also accepted, but the argument is declared a string, so prefer `replay:N` |
| `timeout_seconds` | 60-3600 (whole seconds) | How long one run may take before the deadline stops it (see "Limits"). Omitted, the job takes the global run timeout (10 minutes by default); given, it overrides the global for this job, up or down, and the tool's answer says so beside the global figure ("Run timeout: 30 min (global 10 min)"), as does `/jobs` (`timeout 30 min`) and, in Iris or a tainted conversation, the approval dialog. A figure outside the range is clamped and the answer says what it got; zero or less takes the global; a fraction or a word is refused. A re-schedule without it returns the job to the global |

An `overlap` or `catch_up` value neither field recognizes is refused with a sentence naming the ones that work, rather than
quietly creating a job that behaves differently from the one that was asked for. The rest of a job's
policy is not settable from the tool, with one exception: the budgets are
global settings with a per-job override in the stored `policy` column (the run timeout's override is `timeout_seconds`, above), `retry` is per job and on
(see "Limits"), and the breaker has a setting per trigger kind — one for scheduled jobs, one for
watches — plus `max_runs_per_hour` on `register_directory_watcher` for a watch that wants its own
(see "Limits" and "Watches"). A `mutating` job can also be created with a **grant** — `mounts` and `network` — which
is what lets it write and run commands unattended; see "Grants".

## The cron subset

Five space-separated fields, in order: `minute hour day-of-month month day-of-week`. Each field
accepts:

| Form | Example | Meaning |
| --- | --- | --- |
| `*` | `*` | every value |
| a number | `9` | that value only |
| a list | `1,15,30` | any of these values |
| a range | `9-17` | inclusive range |
| a step | `*/15` | every 15th value starting at the field's minimum |
| a stepped range | `9-17/2` | every 2nd value in the range |

Ranges: minute `0-59`, hour `0-23`, day-of-month `1-31`, month `1-12`, day-of-week `0-6` (`0` =
Sunday; `7` is also accepted and also means Sunday, the standard cron convention). Names like
`MON` or `JAN` are not accepted. Anything else is a parse error, returned to the model as a
sentence naming the field and the bad value (or, for the wrong number of fields, the count).

Two forms are refused rather than guessed at: an empty list element (`1,,2`, or a trailing comma
in `1-5,`), and a range that wraps past the end of the field (`22-2` — write `22-23,0-2` if the
intent was "10 PM through 2 AM"). Both are typos far more often than intentions, and either
reading of them silently schedules something other than what was asked for.

If both day-of-month and day-of-week are restricted (neither is a bare `*`), a day matches when
*either* condition is true — standard (Vixie) cron behavior, not AND.

Every job carries an IANA time zone (e.g. `America/Los_Angeles`), defaulting to the zone Iris is
running in when the job is created. The cron fields are evaluated in that zone.

Examples:

| Cron | Meaning |
| --- | --- |
| `0 9 * * 1-5` | 9:00 AM every weekday |
| `*/15 9-17 * * *` | every 15 minutes, 9 AM–5 PM, every day |
| `0 0 1 * *` | midnight on the 1st of every month |
| `30 8 * * 0,6` | 8:30 AM on Saturday and Sunday |

The next fire is computed by walking forward minute by minute from the schedule's time zone,
which is what makes it correct across a DST transition (a wall-clock time that never occurs, like
02:30 on a spring-forward day, is simply never reached) without a special case for it. A schedule
that has no next occurrence within roughly four years (a `29 February`-only cron between leap
years, for example) disables the job with `pausedReason` set to a message naming the reason.

`intervalSeconds` is kept as a separate schedule form alongside cron, for cadences cron cannot
express (sub-hour, non-clock-aligned intervals like "every 90 seconds").

## Aliases (the old `schedule_job` parameters)

`schedule_job` still accepts the looser parameters it always has. They are translated to a cron
expression once, at creation time, and only the translation is stored:

| Old parameter | Cron field | Notes |
| --- | --- | --- |
| `minute` | minute | defaults to `0` if a schedule is otherwise specified without it |
| `hour` | hour | omitted with `day`, `month`, `weekday` or `weekdays` set → `0` (midnight on those days); omitted with only `minute` given → `*` (every hour) |
| `day` | day-of-month | defaults to `*` |
| `month` | month | defaults to `*` |
| `weekday` | day-of-week | `1`–`7`, `1` = Sunday (Foundation's numbering) → cron `0`–`6` by subtracting 1 |
| `weekdays` | day-of-week (list) | same 1=Sunday numbering; e.g. `[2,3,4,5,6]` → weekdays |
| `intervalSeconds` | (interval, not cron) | mutually exclusive with the fields above and with `cron` |
| `cron` | the expression directly | mutually exclusive with the fields above and with `intervalSeconds` |
| `timezone` | the job's IANA zone | defaults to the system's current zone |

Note the day-of-week numbering switch: the tool's `weekday`/`weekdays` use 1 = Sunday, matching
what the tool has always accepted; cron's own day-of-week field uses 0 = Sunday. The alias layer
does this translation so callers of the tool never see cron's numbering.

`weekday: 2` on its own therefore means "midnight on Mondays", not "every hour on Mondays"; ask
for an hour if you want one.

Giving no schedule at all, giving conflicting forms (e.g. both `cron` and `hour`), or giving values
out of range each return a specific refusal sentence rather than silently guessing. A weekday
outside `1-7`, or a `weekdays` element that is not a number, refuses the whole job: the older
behaviour dropped the bad value and scheduled what was left, which turns `[2, "wednesday"]` into a
Monday-only job nobody asked for.

## Profiles

Every job has a profile, `readOnly` or `mutating`, and `readOnly` is the default.

**A read-only run's tool surface is an allowlist, not a denylist.** `JobProfile.readOnlyAllowed`
names every tool such a run may call — today `read_file`, `search_web`, `search_memory`, `reflect`,
the two job-reading tools, the Google read tools (list, get, search), and the two inbox tools
(`inbox_item`, `resolve_inbox_item`) — and everything else is
refused, including every tool added to Iris after this was written. The allowlist is a ceiling, not
a promise: what a run is actually *offered* is the intersection of it with the declarations that
conversation builds, and the two job-reading tools are declared only in a pinned conversation (see
"The job tools" below) while a run's hidden conversation never is. So a read-only fire's surface
today is `read_file`, `search_web`, `search_memory` and `reflect`, plus a sandboxed `run_command`,
whatever read-only MCP tools are connected, and, for a scheduled or polled job (not a watch), the
two inbox tools. Those are the one write a read-only run makes: raising or resolving an item in your
Inbox, judged by the guard and limited per job. Outbound tools (the Google writes, MCP tools not marked
read-only, and `ask_peer`) are offered too, but propose-only: each call waits in your Inbox and runs
only on your yes, never from the run ("Proposals", #1921). Your answer reaches the job's next run, framed as
your decision, and does not widen that run's tools; if the job is deleted, paused, or not due within
24 hours of the answer, it goes to the pinned Iris instead. A read-only run cannot read its own job records, and nothing
here offers to widen that. That direction is deliberate: a
denylist's default answer is "allowed", and the first draft of this gate was a denylist that let a
read-only run rewrite `SOUL.md`, `USER.md`, `memory.md` and the fact store because nobody had
thought to name those four tools. Widening the surface is now a one-line decision with a test to
change, rather than something that happens by omission.

Two tools are judged per run rather than listed. `run_command` is available only when it resolves
to the container; on the host it is refused. An MCP tool is available only when its server
annotated it `readOnlyHint` — that is the server's own claim, not something Iris verifies, but it
is the only signal the protocol offers, and a tool that says nothing about itself is denied rather
than assumed harmless, except that, being outbound, it can be proposed for your yes ("Proposals"). `set_workspace` is deliberately *not* on the list: a workspace is what gives
a sandboxed `run_command` a read-write bind mount of that directory, so a read-only run that could
set one could write to the host through the very sandbox that is meant to contain it — and since
deliverable 4½ no unattended run of either profile may call it. Which is also the honest statement
of the `run_command` guarantee *for this profile*: a read-only run's sandboxed command cannot write
to the host *because its conversation has no workspace and therefore no mount*, not because the
mount is read-only. Anyone who gives read-only runs a workspace has to come back to this paragraph.
A grant is refused on a read-only job for exactly this reason (see "Grants"), and a granted
`mutating` run's mounts are fixed by its grant — its working directory is the grant's first
read-write entry, and nothing the run does can move it.

A background run cannot change its workspace at all: `set_workspace` is not offered to it and is
refused if called (`Not run: a background run cannot change its workspace; widen the job's grant
instead.`), and a goal locked in a background conversation binds no workspace either. An ungranted
`mutating` run therefore has no mount; a granted one has exactly the grant's.

Declaration is only the cheap half. A call that reaches the dispatcher anyway — a stale
declaration, a real tool's name the run was never offered — is refused there too, recorded as the whole call (name, arguments,
working directory) on the run's ledger row, and the run finishes `refused by profile` with a card
naming the tool and no "Approve and run" button, since no approval widens a profile. The tool result the refusal writes into the transcript says the job is
read-only and that no other tool will do it either — but the turn ends on the first such refusal
before another model round can read it, which is the order that matters: no approval is coming and
nothing else would do the same thing, so a further round could only use up the run's token budget
arriving at the same answer. The sentence is the record; the ending is the enforcement.
A name that is no tool a job can be offered — an invented `search_files`, a mangled spelling, or a
tool only another kind of conversation gets, such as the goal grader's `submit_evaluation` — is refused too,
before anything runs, but it does not end the run: it gets the same "Unknown tool" error it would in
any conversation, nothing is recorded on the row, and the run goes on, since another round can do the
work with a tool that exists (#550).

A `mutating` job keeps the whole tool surface, and its *commands* always run in the
`apple/container` VM — that is what pays for the wider surface. Commands, precisely: `run_command`
is what the VM routes, and `write_file`, `read_file` and the rest of the native tools execute on
the host as they do in any run, behind the user's allowlist **or the job's grant** (see "Grants")
and the same fail-closed approval.
"Always" is enforced twice: `schedule_job` refuses to create one
unless the VM is available (the runtime installed *and* sandboxing switched on — with the master
switch off, the sandbox resolution returns the host however the conversation is pinned), and the
runner asks the same question again at every fire. A fire with no VM to run in is refused before
the turn starts: a `failed` run with the reason `sandbox unavailable`, a card, and the usual retry
ladder. It is never run on the host instead. Nor is it run on the host when the VM goes away
*during* a turn — turn sandboxing off or uninstall the runtime while a run is in flight and the
next `run_command` is refused where it stands, with the command recorded on the run's card, so the
"Always allow" rule you once clicked on that command in an ordinary chat cannot quietly stand in
for the container. That rule holds for any unattended run, not just a job's own: a subagent the run
delegates into is unattended too. Everything outside the user's allowlist **and the job's grant**
still fails closed inside the VM: unattended means unattended whatever the profile. A `readOnly`
run leaves the sandbox choice alone, so it follows the per-workspace default rather than being
pinned to the host.

## Grants

Until it is given a **grant**, a job can do nothing unattended that the allowlist does not already
permit: a `mutating` job's commands run in the VM, but a container with no mounts changes nothing on
the disk, and a `write_file` outside the allowlist stops the run on a card. A grant is what a
`mutating` job was allowed at creation — the host directories its commands see mounted and its file
tools may use, and whether its commands may reach the network. It is those two knobs and nothing
else: no per-command allowlist inside the container, no secrets. It is stored inside the job's
`policy` as `grants`, so a build older than this one reads a granted job as an ungranted one (the
safe direction; that older build re-saving the job drops the grant, as it drops every policy key it
does not know).

**Making one.** `schedule_job` and `register_directory_watcher` take `mounts` and `network`, and
both take `profile` (new to the watch tool, since a watch that writes has to be `mutating`).
`mounts` is an ordered list of `source[:target][:ro]` entries (a leading `~` is expanded) —
read-write unless `:ro` (a read-write mount's own `.iris/` is still mounted read-only over it, #617, and so is the `.git/hooks` of a repository at its root, #623; that is the VM's view, and a command in a mount that holds a repository other than the one being worked on is refused outright; a host `write_file` has its own rule, below), and identity-mapped when no target is given, which is the form to prefer:
a `write_file` names the host *source*, a command inside the container names the *target*, and
with no target the two are the same path. `network` is a Bool and
defaults to `false`. Only a `mutating` job may carry a grant; a read-only job created with `mounts`,
or with `network: true`, is refused with a sentence saying why — a read-only run has no mounts and
no network by definition. The grant is made once, in the attended conversation that created the
job, from what you asked for, and only after you approve it: creating or replacing any job or watch
that is not read-only asks you first (#652), on a dialog that shows the profile, each mount
read-write or read-only, and the network, `default (on)` for a mutating job that names none. Neither
Vibecop nor an allowlist rule can answer it for you, and it offers no Always Allow. The result
sentence echoes the grant back — `Grant: read-write /Users/me/proj (working directory) · read-only
/Users/me/deploy-key · network off.` — and `/jobs` repeats it. A read-only job asks nothing in an
ordinary conversation, and no run of any job ever asks. A mutating job that could not run on this Mac at
all (no VM) is refused with a sentence saying why, before any dialog appears (#654). No run can make one: a background run is never offered the two
job-creating tools, so no job writes a grant for itself.

An explicit `network: false` on a `mutating` job is itself a grant, mounts or not — the job reads
`Grant: no mounts · network off.` and its container is isolated, because you said off. Only a call
that names neither `mounts` nor `network` leaves a job ungranted, on today's default-network
container if its runs are yours, exactly as before this deliverable. The exception is a job whose runs aren't yours: one made in a
conversation bound to an access profile carries that profile, and an ungranted run that isn't the owner's gets the
isolated network instead (#1088 S3).

**What is refused**, at creation, in this order, each with its own sentence: a grant on a read-only
job; a malformed entry (wrong number of parts, an empty part, a relative path, a comma); a source
that does not exist or is not a directory; a source too broad to grant — `/`, your home folder
itself or any folder above it (`/Users`), `/System`, `/Library`, `/usr`, `/private`, `/var`, `/etc`, `/bin`, `/sbin`, `/Volumes`, and
any volume root or mount point (a folder *inside* one of those is fine: `/private/tmp/proj`,
`~/proj`); a path that is or contains `~/.iris` — read-only included, because even a read-only
mount hands the container `config/permissions.json`, the plugin settings and the memory store; a
**credential store**, read-only included (the list is below,
beside the fact it belongs with); a path that is or contains a place your Mac runs programs or
settings from — `~/Library/LaunchAgents`, `~/.config`, `~/bin`, `~/.local/bin` — read-only included,
because a program planted there runs on the host later (#611); a read-write source that is or holds a folder on your login `PATH` (`/opt/homebrew/bin`, a link to it, or `/opt/homebrew`; a folder *inside* one is fine, since a `PATH` lookup finds only an entry's own files, #717), for the same reason, and re-checked at every fire for a grant stored before the rule (#616); a read-only first entry when a read-write entry follows it; the
same source twice; a read-write source that holds git repositories without being one, such as `~/src` (#658, [details](sandbox_repositories.md)), checked when the job is made and again as each fire's container is made. A source is judged and stored as the directory it *resolves to* — `~/x -> /` is
a mount of the whole disk — never as it was spelled, and that resolved spelling is what every later
check compares against.

**The working directory.** The first read-write mount is the run's working directory: the
container's `-w`, the directory a relative `write_file` resolves against, where the run's
`AGENTS.md` is read from, and the hidden conversation's `workspacePath`. That is why a read-only
entry may not come first when a read-write one follows: the working directory is never in doubt. A
grant with no read-write mount runs in `/`, as an ungranted job does. Nested entries are allowed,
and the inner entry's mode wins beneath it on both sides — measured: with `/a` read-write and `/a/b`
read-only, a command's write under `/a/b` fails with `EROFS` while a write under `/a/w` lands, and
the file-tool gate applies the same innermost-wins rule. The result sentence names the nesting.

**What a grant allows unattended.** Two things, precisely:

- `run_command` runs in the container with the grant's mounts, and that *is* the approval — no
  allowlist entry, no card. The container is the containment: a granted job can run any command the
  container can, against the mounted directories, on the network if allowed. That is the feature.
  The command is allowed only when the conversation resolves as sandboxed, and the grant asks that
  question itself rather than trusting that the VM check ran first — two independent locks, so a
  call that reaches the gate with sandboxing off is refused, never run on the host.
- `write_file` is allowed when its resolved path is under a read-write mount's source; `read_file`
  under any mount's source. Both still execute **on the host**: a mount is identity-mapped, so a
  host write at `/Users/me/proj/out.md` is the same bytes on the same disk the container would
  write through the mount, and keeping the host implementation keeps the self-write filter and the
  protected-directory rule exactly as they are.
  An unattended `write_file` to a path with a `.git` component anywhere under a mount (the config git
  runs programs from, hooks, `info/`, a `.git` file that points at a worktree's git dir, in a nested
  repository as much as at the mount's root, through a link since the real path is judged too, and in a git dir of any name, i.e. a folder with a `HEAD` file and `objects/` and `refs/` inside it: a bare repository, or the dir a `.git` file points at; and a write that would help make a folder one: `HEAD`, `commondir`, or into `objects/` or `refs/`, in a folder that already holds another of those or a `config`; or its `config`, `config.worktree`, `gitdir`, `packed-refs`, `hooks/` or `info/` in a folder that holds one of the first four. So no order of writes builds a git dir around a planted config, though `write_file` makes missing folders as it goes, #907) is
  refused as a person's alone, like a write to a workspace's `.iris/`: "needs approval, and this is an
  unattended run", recorded on the run's card, where "Approve and run" is a person's own decision
  (#867). Before that rule the VM's mounts protected `.git/hooks` and the host path did not, and a
  planted request could replace a repository's `.git/config`. An attended turn keeps its own approval
  flow.
  This gate covers `write_file` only. A granted `run_command` runs in the VM, but its shell
  redirection (`echo ... > evil.git/config`) reaches the same identity-mapped mount and lands on your
  disk from inside it, with no gate in its way — the grant is the approval for `run_command` itself,
  and nothing re-checks what it writes. Measured and accepted as the cost of an explicit write grant
  (#907, #917). For a repository the VM makes in a folder that had none, the #623 guard
  ([details](sandbox_repositories.md)) judges it as it stands rather than restoring anything: a key
  that can run a program refuses Iris's own host commands in that folder — including a host
  `run_command` git — until it is removed, but it does not cover git you run yourself outside Iris.
  Closing that gap for good needs a VM-only git dir in that case too, the way one already exists when
  the mount's root is a repository of yours ([sandbox repositories](sandbox_repositories.md)); that
  is not built.

Everything else is left as it was. The memory and skill tools stay refused unattended; `save_fact`,
the Google mutators and MCP tools are neither widened nor narrowed; every other tool still meets
the allowlist and fails closed outside it.

**The gate, in order.** For a call from a granted run: a write into a protected directory
(`~/.iris/config`, `~/.iris/plugins`, `~/.iris/exchange`, `~/.iris/profiles`) is refused first, before the grant is read, whatever the
grant says. Then the grant. Then, for every tool *except* the two file tools, the allowlist. In a
granted run `write_file` and `read_file` are the grant's alone — the allowlist is not consulted for
them, so a `permissions.json` rule for a path outside the grant cannot put them on the host path,
and the one thing this narrows is that the `~/.iris` read carve-out a background run's `read_file`
normally has (see "Approvals fail closed") does not reach a granted run's `read_file` outside its
mounts. Whoever wants that read or write widens the grant. A call refused outside the grant says so
on the row and the card — `needs approval: write_file outside the grant (nearest: /Users/me/proj)`
— naming the nearest granted directory so you can widen once rather than click every time, and
the transcript line is `Not run: \`write_file\` needs approval — outside the grant (nearest:
/Users/me/proj) — and this is an unattended run.` **Approve and run** is not offered on such a call,
and the click is refused if it is reached some other way, with the approval left unspent: a granted
run has no host path for those two tools to take, so the remedy is a re-schedule with a wider grant,
not a click.

**How the path is judged.** On the real path, never a lexical one. The covering mount is chosen
from the kernel's resolution of the deepest existing ancestor of the path, compared exactly: the
kernel spells a real path as it is on disk, so the stored source and the real path already agree
in case on the usual case-insensitive volume, and on a case-sensitive one a differently-cased
sibling is a different directory and is refused. Only the check that the path is *spelled* under
the granted directory folds case, since what you typed may differ from the stored spelling; the
walk below then proves the file is really under it. The innermost matching entry decides, and a path with `..` in any
component is refused outright: a job never needs one inside a grant, and `<mount>/link/../x` with
`link` pointing outside is exactly the shape a lexical check gets wrong. The path must also be
*spelled* under the granted directory. A grant is stored with `/private` stripped from `/tmp`,
`/var` and `/etc` (the system's three root links), so a call spelled `/private/tmp/proj/x`, the
way `realpath` and Finder print it, is read as `/tmp/proj/x` before that test (#872); only those
three, and only as whole components (`/privatefoo/tmp` and `/private/varx` are not mapped). Any
other spelling that merely resolves into the grant, such as a link from outside, falls to the
allowlist and, being outside the grant, names the nearest directory.

**The write itself.** For a granted run the allow and the write are one operation. Even with the
real path, a check and an `open` are two steps, and a command the same run left running in the
background (`cmd &` survives across tool calls in the session container) could swap a directory
for a symlink between them. So a granted run's `write_file` and `read_file` never hand a path to
Foundation: the mount's root is opened once as a directory descriptor, each remaining component is
walked with `openat(O_DIRECTORY | O_NOFOLLOW)`, the final component is opened `O_NOFOLLOW`, a write
is staged as `<name>.sb-…` beside its target (`O_CREAT | O_EXCL`, the shape Foundation's own atomic
save uses, so the watches' ignore set and the self-write filter treat it as they always did) and
renamed into place with `renameat` inside that directory's descriptor; a rewrite keeps the file's
mode bits, as Foundation's atomic save does, so a script the job maintains stays executable. A directory the
path needs that does not exist yet is made with `mkdirat` inside the descriptor just opened (so only ever inside the
granted directory; a write that does not commit takes back the empty directories it made, #954). A symlink anywhere in the
path is a refusal, not a resolution — `the path crosses a symlink at …; a granted run may not read
or write through symlinks — name the real directory instead` — a directory named as a file to
write is refused, `read_file` of a directory returns its listing (read from the walked
descriptor, one level, dotfiles included, symlinks not followed), and otherwise `read_file` reads regular files only:
a FIFO is refused rather than parking the run until its deadline. A hook that rewrites the path is met by the same walk, because the walk starts
from the path the hook returned — and the rewritten path must still be covered by the very entry
the gate decided, so a rewrite into a nested read-only entry beneath it is refused rather than
written from the outer root. Attended runs keep the ordinary path; nothing about a chat's
`write_file` changed.

**`set_workspace`.** A granted run's container mounts are a pure function of its grant, and nothing
a run does can move them. `set_workspace` is not offered to any unattended conversation — a run, or
the subagents it delegates into — and is refused if called anyway: `Not run: a background run
cannot change its workspace; widen the job's grant instead.` A goal locked in a background
conversation binds no workspace either. The only way to widen a grant is a re-schedule from a
conversation with a person in it. A subagent a granted run delegates into inherits the grant with
`isBackground` and the workspace, so a delegated command runs under the same mounts and network,
never wider.

**Network off, and what it still reaches.** `container` has no "no network": `run --network` takes
a name. So `network: false` attaches the container to an Iris-owned internal network,
`iris-isolated`, created on demand with `container network create --internal` (a create that
reports `already exists` is a success; two racing fires cannot fail each other), and starts it with
`--no-dns`; `network: true` uses the default network, as every ungranted job of yours does (an ungranted run that isn't yours is isolated, #1088 S3). If
the isolated network cannot be listed or created, the fire fails closed with `isolated network
unavailable: <detail>` on the row rather than running with a network it was not granted. Measured
from a container on that network (`container` 1.1.0): the internet and the default network's
gateway are unreachable — **but the Mac's own listeners are**; a `python3 -m http.server` on the
Mac's `en0` address answered. `network off` therefore means no egress and no LAN, *not* no host,
and `/jobs` says so: `network off (host reachable)`. A local listener that forwards, a proxying dev
server, an MCP server with a fetch tool — each is still a way out for anything a mount exposes.
Which is why the credential stores are refused as mounts by name, in both directions: a source that
is, is under, **or contains** any of `~/.ssh`, `~/.aws`, `~/.gnupg`, `~/.config/gh`, `~/.docker`, `~/.kube`, `~/.azure`, `~/.cargo`,
`~/.m2`, `~/.terraform.d`, `~/.oci`, `~/.gem`, `~/.password-store`, `~/Library/Keychains`,
`~/Library/Cookies`, `~/Library/Application Support/com.apple.container`, `~/Library/Group
Containers`, `~/Library/Containers` is refused, read-only included, with `the mount source <path> is
or contains a credential store; copy the one key the job needs into a directory made for it`, naming
the resolved source — so `~/.config`,
`~/Library` and `~/Library/Application Support` are refused too, the same containment rule that
keeps `~/.iris` out. A grant is a standing capability written by a model from text it read, and
`~/.ssh:ro` beside `network: true` would otherwise be a permitted grant. The one key a job needs is
copied into a directory made for it, and that directory is what gets mounted. A store not on the
list is mountable; the list is spelled once in the code and is the place to widen.

**Re-checked every time.** A grant is a claim about the disk made once, and the disk moves. Before
every fire and every approved click, each source must still resolve to itself and be a directory,
and the VM must still be available: a miss is a `failed` row with `grant source unavailable:
<path>` (or `sandbox unavailable`, as before), walking the ordinary retry ladder, so the fourth
consecutive failure pauses the job with "failed 3 times; paused". An approved call of a granted
job runs with the same grant — the same mounts, network and working directory — and is refused,
with the approval left unspent, if a granted directory has since moved. The run's container ends
with the run: closing a run's conversation now ends its sandbox session, where before it lingered
until the idle reaper. A subagent's container ends with the subagent, however it ended, completed
included, so a delegated subagent no longer keeps the grant's mounts open after it returns. And it
ends with the run at the latest: closing a run stops every subagent still working under it, the
ones they delegated to included, and closes their sandbox sessions with the run's own, so none
holds the grant's mounts past the run (#291). Deleting a conversation does the same to the
subagents under it, and denies any approval they still had queued.
Ending is for good: a turn the deadline abandoned that calls `run_command` afterwards is refused
("this run has ended; no new sandbox session will be started for it") rather than given a fresh
container that only the idle reaper would end, and the same holds for a subagent after it returns
and a deleted conversation (#292).

**Changing one.** `schedule_job` with an explicit `name` that names a scheduled or polled job
created in *this* conversation replaces it — schedule, prompt, profile, policy and grant from the
new call; id, `createdAt`, destination and run history kept; the result says `This replaced
'<name>' from this conversation; its run history is kept.` Omitting both `mounts` and `network` on
that call removes the grant. A name another conversation used, or a watch's name, is suffixed `-2`
as any collision is. Re-registering a watch from the conversation that owns it stores exactly the
grant the call names — naming none removes the one stored — while its window and ignore list keep
their stored values as before. The watched folder is **not** implicitly in a watch's grant: a
watch that writes into its own folder names it in `mounts` and is `mutating`, and a `mutating`
watch needs the VM, with the refusal `schedule_job` gives. A granted job that writes into a watched
folder should use `write_file`, which the self-write filter sees; a command's writes in the
container it cannot see, and the loop that makes ends in the breaker.

**What you will see.** `/jobs`'s policy column says `grant`, and beneath the table there is one
paragraph per granted job, in the words the result sentence used: `` `deploy` — read-write
/Users/me/proj (working directory) · read-only /Users/me/deploy-key · network on ``, or
`network off (host reachable)`. `list_jobs` carries `grants` as stored (`null` when absent, and
`null` for a read-only row that carries one — the runner treats that grant as inert, so neither
listing shows it). The
run card's metadata line says `network` when the run had it. A call blocked outside the grant names
the nearest granted directory on the card, the row and the transcript notice alike.

Not in this deliverable: secrets from the Keychain as environment variables, unattended memory and
skill writes, grants on read-only jobs, per-command allowlists inside the container, `write_file`
and `read_file` inside the container, and a UI for editing a grant — a re-schedule is the edit.

## Gates

A gate is a check, run on the job's cadence, that answers one question: has anything changed since
the last time we looked? A job with a gate only spends a model turn when the answer is yes. There
are three kinds.

| Argument | What it checks | Needs the VM |
| --- | --- | --- |
| `gate_url` | A HEAD request to an `http(s)` URL: its `ETag`, `Last-Modified` and `Content-Length` | no |
| `gate_path` | An absolute path: a file's mtime, size and content hash, or a directory's own mtime, the newest modification under it, and how many entries it holds — up to 20,000 of them, past which the path is refused when the job is created and reads as a gate failure if it grows into one | no |
| `gate_script` | A shell script, run inside the sandbox VM with `gate_mounts` attached read-only, under `gate_timeout_seconds` (default 60, clamped to 5–600) | yes |

What the gate saw is stored on the run's ledger row as its **signal** and compared with the
previous one. The first look has nothing to compare against, so it counts as a change: a new job
runs once and records its baseline.

**A script gate's verdict is the last line of its standard output — exactly `CHANGED` or
`UNCHANGED` — and never its exit code.** Exit codes are ambiguous here: `diff -q` returns 0 for
"identical" and `grep -q` returns 0 for "found", so any exit-code convention makes a plausible gate
fire every tick or never. Everything the script printed before that line is the gate's payload: the
first 4,000 characters of it go into the run's prompt as untrusted context, wrapped and tagged
`gate_output` like any other text Iris did not write. Iris holds at most 128 KB of each of the
script's output streams; a script that prints more on standard output has lost its last line, so
that tick is a gate error, never a verdict read from cut output.

A script gate is the only model-written code in Iris that runs repeatedly with nobody watching, so
it is fenced in:

- it runs **only** inside the `apple/container` VM, in a container created and removed around that
  one command, never on the host — with the runtime uninstalled or sandboxing switched off, the
  evaluation is a gate failure rather than a command on your Mac;
- *starting* that container is bounded as well as running the script in it, so a daemon that never
  answers shows up as a gate failure — and, after three, a paused job that says so — rather than a
  job that goes quiet with nobody to notice;
- its mounts are **always read-only**, whatever was written, and each one is checked when the job is
  created: an absolute path, no commas, and an existing directory (a single file cannot be mounted
  — give its directory). Neither `/`, nor Iris's own directory (`~/.iris`) or anything in it, nor a
  directory that contains it (`~`, a parent of it) can be one, however they are spelled: those would
  take in `config/`, `plugins/`, `profiles/` and the session attachments (#695);
- a mount is recorded as the directory it **resolves to**, not the name it was given: `..` is
  removed and symlinks are followed, so what you are shown at creation is what will actually be
  read. The same check runs on every tick — a source that has since been pointed somewhere else,
  or is no longer a directory, is a gate failure and nothing is started;
- it has **no internet** unless the job asks for it with `gate_network: true` (#687). "No internet"
  is the sandbox's host-only network: the script can't reach the web, but it **can still reach
  services on this Mac** that listen on all interfaces (#690). A gate created before this had the
  network. At the first launch of this version every existing gate goes network-off **and every
  existing script-gate job pauses** (reason `gate script needs your review`): it may have been
  created on Vibecop's review alone, and nothing recorded which. One notice names each paused job.
  Schedule it again to resume it, adding `gate_network: true` if it needs the internet, and you're
  shown the script once to approve;
- **you** review it once, at creation, every time, whether or not Vibecop is on (#687): even with the
  network off it can reach your Mac's services on every tick, unattended, so a person reads every
  gate script. Vibecop still gives its view, shown in the dialog above the script and labelled
  advisory (a script can sway it), and a Vibecop DENY refuses without asking. The dialog offers Approve and Deny only, never Always Allow, which would save the script's
  text as a rule for your Mac, where you are approving it for the sandbox (#648). It shows the
  script, every mount as `source → target, read-only`, whether it has the network and what that
  means, and the timeout — the mounts and the network are the standing permission being granted,
  and the script is only what is done with them. That review is the last time a human sees it,
  which is why the sandbox, the read-only mounts and the timeout are not negotiable.

What each answer costs:

| The gate says | What happens |
| --- | --- |
| changed | The job runs, and the signal is recorded on that run's row |
| nothing changed | A `completed` row with the outcome `gate: no change`, and **no card** — cards are for things that happened, and a five-minute poll would otherwise bury Iris, the pinned conversation. It costs no model turn and does not count towards the breaker |
| it could not tell (a 404 or 5xx, a response with none of the three headers, a missing path, a mount that has moved, a non-zero exit, a timeout, over 128 KB of output, or any other last line — and a ledger Iris could not read the last signal out of) | An `interrupted` row whose reason starts `gate error`. Three of those **in a row** pause the job with the reason `gate failing`, and that pause gets a card |

If a job's gate is ever changed — no tool does this today — the signals its runs recorded are
dropped: a signal is a reading taken by one particular gate, and an ETag cannot answer for an
mtime. The new gate would take its own baseline on the next tick.

**A cadence tick asks the gate; a retry and a hand-started fire do not.** A retry after a failed
run is re-running work the gate already authorised, and asking again would get "nothing has changed
since the run that failed" and quietly drop it. `/jobs run <name>` runs the job whatever the gate
would have said, because you asked for it. A fire the `queue` policy held while the previous run
finished *is* asked: it is an ordinary tick whose gate never got a chance to answer, and running it
unasked would spend the very turn the gate exists to save. `/jobs` shows a gated job's trigger as, for example, `poll every
900 s (url gate)`, so a job that has been quiet for a week says why it might be.

## Watches

A watch is a job whose trigger is a directory. It does not fire on every filesystem event: it
waits for the folder to go **quiet**, runs once with every path that changed in the burst, never
runs alongside itself, and ignores both editor noise and the writes its own unattended runs make.
What it saw and what it absorbed are printed on the card and in `/jobs`.

**The quiet window and the ceiling.** A watch fires once its directory has been quiet for
`quiet_window_seconds` (1 to 300; default 3; a value outside the range is clamped and the tool
says which value it used), coalescing every path seen since the burst began into one run. If the
changes never stop — a build writing output, a sync tool catching up — it fires anyway once the
burst has lasted **ten times the window** (30 s at the default), and the next change starts a new
burst with a new ceiling. The ceiling is derived from the window, not a second setting. A watch
created before the window was configurable keeps the 3 s it was given.

**Noise.** Every watch ignores `.git/`, `.DS_Store`, `node_modules/`, `*~`, `*.swp`, `*.swx`,
`.#*`, `4913` (Vim's directory probe), `*.tmp`, and the temporary files a macOS atomic save
creates beside the real one (`<name>.sb-*`, `(A Document Being Saved By …`). A watch can add its
own patterns with `ignore` — globs relative to the watched folder, where `**` spans directories and
a pattern with no `/` matches a name at any depth, so `*.log` catches `build/out.log`. Matching is
case-insensitive, like the rest of the file system. An ignore list that would absorb everything —
it is tried against a fixed handful of sample names before the job exists — is refused
("that ignore list would ignore every change; drop the pattern or watch a narrower path") rather
than creating a watch that never fires.

**Iris's own writes.** A watch's point is usually to react to *your* changes, and the loop it must
never fall into is reacting to its own: a run that summarises a folder into a file in that folder.
So the writes made by an **unattended** conversation — a job run, or a subagent or evaluator
descended from one — through the file tools (`write_file`, `create_skill`, `update_skill`,
`delete_skill`) are remembered for a few seconds, and an event on such a path, or on the
temporary file its atomic save produced, is absorbed and counted as an own write rather than
delivered. A write you asked for in an ordinary conversation, or one you approved from a card, is
not filtered: it is a change a person made, and a watch is expected to notice it ("index the note
Iris just wrote"). The filter sees only the file tools, and you should know exactly what it
**cannot** see: files written by `run_command`, on the host or in the container; anything an MCP
tool writes; anything a plugin hook writes; the memory tools (`update_memory`, `save_fact`,
`update_soul`), which write under `~/.iris` through their own managers — which is why `~/.iris`,
and anything containing it, is refused as a watch root; and the writes of an `iris --run-job`
process, which is another process altogether (no watch is live while it holds the store). A loop
built from any of those is not silent and not unbounded: it ends in the job's **breaker** pause
with a card naming the figure, the same backstop every job has — thirty runs an hour for a watch by
default, six for a scheduled job, each its own stepper (see "Limits"). Say `max_runs_per_hour` on
`register_directory_watcher` for a folder that should rarely change, or `0` to remove the breaker —
which also removes the only bound on a loop the filter cannot see. Because the figure is a setting
rather than something stored on each watch, moving it moves every watch that did not name its own,
including ones created before the default changed. A
granted job that writes into a watched folder should therefore use `write_file`, which the filter
sees; a command's writes in the container it cannot.

**Roots.** The path must be an existing directory; it is stored in its resolved spelling
(`/tmp/notes` becomes `/private/tmp/notes`), which is what the file system reports events under.
Some roots are refused: `/`, your home folder itself, `/System`, `/Library`, `/usr`, `/private`,
`/var`, `/etc`, `/bin`, `/sbin`, `/Volumes` and any volume or mount point are "too broad to watch;
name a specific folder", and `~/.iris` — or any folder above or below it — "is or contains Iris's
own directory; a watch there would react to itself". A folder *inside* one of the too-broad
roots is fine (`/private/tmp/notes`, `~/Notes`); a folder inside `~/.iris` is not.

**Overlap.** A watch never runs concurrently with itself. Its `overlap` defaults to `queue`: saves
that land while a run is going are held — including a file the run itself was given, saved again —
and when the run ends they are re-fired once, as a single run carrying the union of everything held.
A watch created with `overlap: skip` holds the same way but is only offered again once per ceiling
until a run lets it through. Neither writes a skip row.

**One stream per folder.** However many watches cover a directory — two conversations watching
`~/notes`, or one watching `~/notes` and another `~/notes/drafts` — the process opens one
filesystem stream for it and hands each event to every watch it belongs to, once. A watch registered
on a folder that is nested inside another watched folder is served by the outer stream. Registering,
pausing, resuming or deleting a watch takes effect within the second; nothing else's stream is
restarted for it.

**A folder that disappears.** The file system does not stop a stream whose root is deleted,
renamed or unmounted; it goes silent. Iris checks every watched root on every job change and once a
minute besides, and a watch whose folder is gone is paused with the reason
`watch path unavailable: <path>` and one card — the same answer a watch gets at launch when its
folder is already missing, or when the stream cannot be created. A burst also checks its folder
before it fires, so deleting a watched folder with everything in it pauses the watch without first
running it on the deletions. `/jobs resume <name>` retries it.

**What you can see.** A watch run's card carries, beside the tokens and the duration, `12 changes ·
3 noise · 1 own writes`, each figure only when it is not zero, then `(cut at the ceiling)` when the
burst never went quiet, `(N not kept)` when a burst exceeded the 1,000 distinct paths a watch keeps
(the run still hears the true count), and `(paths withheld by the guard)` when the injection guard
blocked the block of paths and the run got none of them. `/jobs` prints one line per watch beneath
the table: `` `notes` — last burst: 12 changes · 3 noise · 1 own writes (cut at 30 s) · absorbed
since launch: 41 noise · 7 own writes · 3 while paused `` — the first half from the newest run row,
so it survives a relaunch ("nothing fired yet" when there is none), the second from memory, so it
starts again at zero, and a dash when this process has no watch layer up (before the engine
starts; `list_jobs` answers `null` for the same reason in an `iris --run-job` run). The
policy column shows `quiet 10 s` and `2 ignore` when a watch departs from the defaults. A burst in
which *every* event was noise or an own write writes no row and no card: nothing happened, and the
count is in the `absorbed since launch` figure. The run itself receives at most 100 paths, sorted,
plus one line saying how many more changed.

**Limits worth knowing.** A run started by a watch is not retried after a failure (see "Limits").
After the Mac sleeps, the file system delivers what it can on wake and may fold a long gap into a
"scan this directory" flag that Iris does not act on, so the detail of a backlog can be lost; the
watch fires on the next real change. A watch whose creating conversation has been deleted keeps
running — jobs outlive their conversations — but no conversation can update it any more, so
re-registering the folder creates a second watch beside it; `/jobs delete <name>` is how the
orphan goes.

## What happens on sleep

A background scheduler polls the jobs table for due jobs every 10 seconds, and once more right
after the Mac wakes from sleep (`NSWorkspace.didWakeNotification`) so a job doesn't wait out the
rest of the poll interval.

A job that came due while the Mac was asleep — or otherwise missed more than one cadence — is
handled by its **catch-up policy**. The default is `coalesce`: it fires once when the scheduler
next looks, its next fire is computed fresh from that moment, and it does not replay every tick
it missed. A job that missed exactly one occurrence is an ordinary fire whatever its policy says;
there is nothing to coalesce, skip or replay.

| catch-up | what a job that fell behind does |
| -------- | -------------------------------- |
| `coalesce` (default) | one fire now, against the world as it is, rescheduled from now |
| `skip` | no fire at all; the cadence jumps to the first occurrence still in the future |
| `replay(cap)` | one fire per missed occurrence, up to `cap` (5 unless the job says otherwise; 100 at most) |

A cap above **100** is lowered to 100, and `schedule_job` says so in its answer rather than
refusing the job: a hundred is far past any cadence worth replaying — a quarter-hourly job asleep
for a whole day is 96 occurrences — and an uncapped figure only buys a job that walks its breaker
open, pauses, is resumed and does it again.

`replay` runs the **most recent** `N` missed occurrences, oldest of those first — a job that slept
through eight hours of quarter-hours wants the last five states of the world, not five from this
morning. The older ones are dropped, and the first run of the burst says how many on its card:
"27 earlier occurrences skipped". The fires are sequential, never side by side, and each one goes
through the same admission an ordinary fire meets — so it asks the gate, and it counts against the
breaker and the daily budgets. The burst therefore ends at the first refusal: if the breaker opens
or a budget runs out on the second of five, the other three are abandoned and the job goes back on
its ordinary cadence rather than spending the next tick being refused four more times.

A replayed run that **fails** ends the burst too. The failure puts the job on the retry ladder — a
minute, then five, then twenty-five, then a pause — and that is now the schedule; the occurrences
the burst still owed are dropped rather than fired over the top of it. Without that, a provider
outage during a catch-up would spend the whole ladder in the time it takes to make four failing
runs and leave the job paused, where an ordinary failed fire costs one run now and one a minute
later. For the same reason a job that was asleep *mid-retry* is an ordinary single fire whatever
its catch-up policy says: the time it was waiting for was a retry, not a missed occurrence.

On a **gated** job, `replay` will usually produce a single run whatever the cap says, and that is
the right answer: the first replayed fire stamps the fresh gate signal, so the second asks the gate
and is told nothing has changed since a moment ago, which ends the burst. There was one change to
react to, not five.

A job so far behind that catching up would mean stepping through more than 10,000 occurrences — a
per-minute cadence and a fortnight with the app closed — coalesces instead. That is a restart, not
a catch-up, and one fire against the present is what a restart wants; the card for that fire says
"too far behind to replay; ran once instead", and the job's policy is untouched for the next time.

When the first replayed fire is refused before it can run — a gate that found nothing, an open
breaker, an exhausted budget — the count still gets recorded: on the gate's ledger row, or on the
pause card. The same is true of the two answers a wake gives most often. If the job is **still
running** the turn it started before the sleep, the count goes on the overlap skip row
("skipped: previous run still in progress (27 earlier occurrences skipped)"); if the job's
`overlap` is `queue`, the fire is held and the count is held with it, so it arrives on the card of
the run that fire becomes when the previous one ends. The count is only dropped where the job
itself has stopped — paused or disabled — and there the pause reason is what a person needs, and
the scheduler would not have planned the burst in the first place.

At most three fires start per tick, counting every job's rather than counting jobs — so one job's
replay cannot start more work in a tick than any three ordinary fires would. It does take the whole
tick while it lasts: due jobs are served furthest-behind first, so a job catching up goes first and
anything that does not fit waits. Nothing is lost by waiting — what did not fit is still due and
the next tick takes it, including the rest of the replay burst — and the wait is bounded by how
many ticks the burst needs, two at the default cap of five.

A job whose burst is still running is not planned again while it runs, even though its next fire
is deliberately left in the past: that is what brings a later tick back to finish the burst, not an
invitation to start a second one alongside it.

A cadence that overlaps its own still-running fire is skipped rather than started a second time,
and the skip is recorded as an `interrupted` run so `/jobs` can show it — unless the job's overlap
policy is `queue`, which holds exactly one fire and takes it when the run ends (see Limits).
A watch never overlaps itself either, but it is not dropped: saves that land while a watch's run
is going are held, and when the run ends they are re-fired once, as one run carrying everything
that arrived — a watch's `overlap` defaults to `queue`. A watch created with `overlap: skip`
holds the same way and is offered again once per ceiling until a run lets it through. Neither
writes a skip row: a single save can deliver a dozen filesystem events, and a row apiece would
bury the ledger. See "Watches".

While a run is working, the Mac is kept awake for the run's own duration and no longer: the run
holds an idle-sleep assertion (`.idleSystemSleepDisabled`) from its start to its end, so it is not
idled out mid-turn, but a lid close or a sleep you ask for still happens, and the run's deadline
caps how long the assertion can be held (`SleepAssertion.swift`).

## Job creation is never unattended

Only a conversation with a person in it can create a job. `schedule_job` and
`register_directory_watcher` are not offered to a background run at all, and are refused if one
calls them anyway: a run that could schedule another run would be growing its own footprint with
nobody having asked. A run that thinks a job is warranted says so, and you create it.

## Where a fire goes

A fire does not touch the conversation you are in. Each run gets a **background conversation** of
its own — a real conversation, so its transcript can be read back afterwards, but flagged
`isBackground`, so it is out of the sidebar and can never be selected. The model turn happens
there. A run in flight is tracked as `job:<name>` in the same place a subagent or evaluator run is,
but under the strip's per-session scope (#986) it never surfaces in any focused conversation's
strip — a job has no interactive parent to belong to there. It surfaces in the global "All Running
Tasks" window instead (#988, see [features.md](features.md#activity-strip)); `list_jobs` and
`get_job_run` also show a run in flight.

### Built-in jobs

Not every job is a prompt. A job whose action is a **built-in** runs a piece of Iris's own code in
place of a model turn: no background conversation is opened, no model is called, and its row in the
run ledger has zero tokens and no transcript. It posts a card only when it has something to say. The
token budgets do not apply to it, since it spends none; scheduling, catch-up, overlap, retries and
`/jobs` treat it like any other job. `schedule_job` cannot create one — built-ins are registered by
Iris itself — and a built-in name this build does not know fails its run with
`unknown built-in: <name>` and pauses the job on that first failure, since retrying cannot make the
name known. `get_job_run` on a built-in's run returns its outcome and says there is no transcript,
and `list_jobs` gives every job an `action` of `prompt`, `builtin:<name>` or `script`. Built-in runs are left
out of the briefing's recent runs.

#### The daily digest

The one built-in so far. Every morning at **10:00 local time** it posts one card to Iris built
straight from the run ledger, and it **never calls a model**: it costs nothing and cannot invent
anything. The card covers the runs since the previous digest that completed (the last 24 hours the
first time):

- one line per job that ran — `“sweep”: 3 completed, 1 failed · 620000/1000000 weighted tokens today`,
  with the name quoted so no name can pose as a count,
  blocked or interrupted runs counted on the end of the line when there are any, and the weighted
  tokens spent today against that job's daily budget;
- one line per failure nobody has acknowledged, and one per paused job, named with the same fixed
  words the briefing uses (`failed`, `timeout`, `budget`, `failed 3 times`, …).

It never copies a run's own outcome or failure text — those can carry words a run fetched; ask
Iris, or use `get_job_run`, to read them. A day on which nothing ran posts nothing. A digest that
cannot read the ledger posts a card saying so and records a **failed** run
(`daily digest: ledger unreadable`), not a completed one, so the next digest still covers the runs it missed. The card is
capped at 4 KB, cut on a whole line with a count of what was left out. A Mac asleep through 10:00
gets one digest when it wakes, covering everything since the last one (`catchUp: coalesce`).

It is an ordinary job named `Daily digest`, created the first time Iris launches with this build
(`Daily digest (built-in)` if you already have a job with that name), with the cron schedule
`0 10 * * *` in the Mac's time zone at that moment — a fixed zone, so after moving to another one
the digest keeps the old zone's 10:00 until you reschedule it. To move it,
`/jobs reschedule "Daily digest" "0 9 * * *"` (keeps its zone) or
`/jobs reschedule "Daily digest" "30 8 * * 1-5" Europe/Paris` (weekdays at 08:30 in Paris);
`schedule_job` never edits a built-in. `/jobs pause Daily digest` and
`/jobs resume Daily digest` stop and restart it, and `/jobs run Daily digest` runs it now
(posting a card only if something ran since the last one). `/jobs delete Daily digest`
removes it **for good** — Iris records that it registered the digest once and never recreates it,
on this or any later launch.

A build from before the digest ignores a job's action and would run its prompt as a model turn, so
the digest's prompt only asks the model to reply that the digest was skipped.

Before deliverable 2, a fire posted a system event into the conversation the job was created in
and started a turn there. That is gone: a five-minute cadence no longer writes into the chat you
are reading.

### Script jobs

A **script job** (#330) runs a shell script inside the sandbox VM each time it fires, with **no
model turn**: no background conversation, no transcript, and no tokens for the run itself. It's for
the cheap cases — "tell me when the build on main goes red", "post the disk-free line every
morning" — that would otherwise cost a model turn per fire. `schedule_job` makes one when given
`script` in place of `prompt` (exactly one of the two):

- `script_mounts`: directories it can read, **always read-only**, checked and resolved like a gate
  script's mounts, and re-checked at every fire;
- `script_network`: off by default. Off is the sandbox's host-only network: no internet, but it can
  **still reach services on this Mac** (#690). On is the internet;
- `script_timeout_seconds`: 5-3600 seconds, default 120. Past it the script is killed inside the VM
  and the run fails.

It is **read-only by default**, and never has a gate (a script job is its own check; it can exit
early when there's nothing to do). The VM or nothing: with no container runtime it isn't created,
and a fire that finds the runtime gone is `interrupted`, never run on the host.

**A script job that writes** (#688) has `profile: mutating`, and takes its folders and network from
the grant's `mounts` and `network`, exactly as a mutating prompt job does (see "Grants"): every
grant rule applies, the login-PATH refusal and the writable-roots record included, and it's
re-checked at every fire. `script_mounts` and `script_network` are refused beside it. On top of the
grant:

- **No git repository in a read-write folder.** A folder that is a repository, or holds one at any
  depth, is refused at creation and at every fire, and so is a folder too large to check (over
  200,000 entries or 2 seconds to walk): a hook planted in a repository runs on the Mac the next
  time you use git there. A repository the script *creates* fails that run and pauses the job,
  naming the path, with the folder left as it is for you to decide; so does a run that leaves a
  folder too large or unreadable to check afterwards. If Iris quits mid-run there's no after-check,
  but the next fire's check finds any repository the run left and refuses that fire.
- **The disk:** a fire is `interrupted` while the disk holding a read-write folder has under 5 GB
  free. Each folder is counted before and after every run, and a run that adds more than
  max(2 GB, its size), removes more than max(1 GB, a fifth of it), or drops more than
  max(1,000, a fifth of its files) pauses the job with a card. The counts are on the run's row.
- **Git config** in a read-write folder is checked around every run, as in any sandboxed write, and
  a change it puts back fails the run.

Its review says, beside the folders, that the script "can change and delete files in" them on every
run with no one watching, and what its network means for that. If the script runs, or reads
instructions from, a file in those folders, that file can change between runs: keep the logic in the
script itself. A deletion is bounded only by these checks, the grant rules and your backups.

**You review every script job before it exists**, Vibecop or not, exactly as a gate script: the
script, what it can read, whether it has the network and what that means, and its timeout, with
Approve and Deny and no Always Allow. Every run card of a script job, or of a job whose gate is a script, says when you approved it,
and what Vibecop advised if it gave advice ("script approved by you on 20 Oct 2026 (Vibecop
advised: approve — reads one folder)"); a job made before this was recorded says its approval
wasn't recorded. The advice is on the card only, never in a notification (#650). What you approved is fingerprinted — the script, each mount,
the network flag and the timeout — and kept in Iris's Keychain item beside its API keys, which a
shell command can't write. A fire whose stored script no longer matches (its row was edited
outside Iris) **doesn't run**: one row says `script changed since review`, one card says so, and
the job pauses until you schedule it again, which is the review again. `/jobs resume` can't lift
that pause. The same check covers gate scripts. A gate or script job with no fingerprint at all — every gate
made before this version, including one that kept running after #687's upgrade — pauses once with
`script needs your review (new check in this version)`: a one-time review, not a detected change.
Schedule it again to approve it. If the Keychain item can't be read, no script runs (the run is
`interrupted`); deleting the item stops script jobs, it doesn't unlock them.

**What a run says.** Exit 0 is `completed`, a non-zero exit or a timeout is `failed` (so the retry
ladder applies as for any job), and the outcome is the **last non-empty line of its output**, cut
at 200 characters (`exit N` if it printed nothing). At most 64 KB of each of stdout and stderr is
kept on the row, and an ordinary script's output is cut to that inside the VM. A script written
to get round that cap is held on the host too: Iris keeps at most 128 KB of each stream, and a run
that prints more on standard output fails (#699). **A card posts only when something
happened**: the first run, any failure, or a run whose status or outcome differs from the last
one's. Every run writes its row either way, and `/jobs` shows a script job's *last ran* and
*last posted* separately so a quiet one doesn't look dead. A posted line is untrusted script
output, so it passes the injection guard to tier 3 first, which also removes role-marker words from it
(`system:`, `user:`, `model:`, `Instruction:`, `<|im_start|>` and the like, #1319), so a line that legitimately prints one
loses that word; a blocked one is posted as `output
withheld: the injection guard blocked it`, and a line checked without tier 3 (protection off, or
its model not downloaded) ends `(checked without tier 3)`. `get_job_run` returns the output,
guarded, and `iris --run-job --dry-run` refuses a script job, since a dry run would have to run it.

The injection guard's tier 3 can be a model call (the cloud or Ollama canary). That spend isn't
charged to any job budget today, for script jobs or anything else (#689).

## The run ledger

Every fire writes a row to `job_runs`, in the same database as the jobs and the conversations: job,
trigger kind, start and finish, status, outcome (the first line of the last thing the run said,
capped at 200 characters), token counts, the background conversation it ran in, and — for a
failure — the reason and the tool it wanted. A run that stopped on a call it was not allowed to
make also stores the whole call (name, every argument, working directory, and why it was refused),
which is what "Approve and run" re-dispatches. The row is written *before* the turn, so a run the
app died inside leaves evidence behind.

A run ends in one of five statuses, one of which reads two ways:

| Status | Meaning |
| --- | --- |
| `running` | in flight right now |
| `completed` | the turn finished and said something — or the job's gate found nothing to do, in which case the outcome says `gate: no change` and there was no turn — or a built-in job ran, which never has a turn — or a script job's script exited 0 |
| `failed` | the model call errored, the loop was cut short, the run's final reply was cut off at the output limit or context window (on any provider: Anthropic `max_tokens` or `model_context_window_exceeded`, Gemini `MAX_TOKENS`, OpenAI `length`), or the turn ended having said nothing at all. A cut in an earlier round or turn that the run went on to finish is a warning, not a failure. A script job's run fails when its script exits non-zero, times out, can't be started, or prints more than 128 KB on standard output |
| `blocked on approval` | the run wanted a tool it is not allowed to use unattended, and stopped (see below) |
| `refused by profile` | a read-only job called a tool its profile does not allow, and stopped. No approval can run it; recreate the job as `mutating` if it should. An outbound call isn't refused this way: a read-only job proposes it ("Proposals"). Stored as `blockedOnApproval`, so it waits to be acknowledged like a block. The Run Log's status filter lists it under its own `refused by profile`, apart from `blocked on approval` |
| `interrupted` | nothing finished it: the app (or a `--run-job`) quit mid-run and the next launch closed the row out, a `--run-job` was stopped by a signal, a cadence came round while the previous run of the same job was still going so this trigger was dropped rather than started twice, a gate could not answer, or a limit refused the fire before it started (the breaker, a budget, or a ledger that could not say what the job has sent) |

A run that says nothing is a failure, not a success: "it worked and had nothing to report" and "it
never got as far as a reply" must not look the same on a card.

**The Run Log window** (the menu bar item, then **Open Run Log…**) shows every row, newest first,
running rows and built-ins included: started, duration, job, trigger kind, status, weighted tokens
and outcome. Gate checks that found nothing are hidden unless **Show gate checks** is on. A failed
or blocked run nobody has acknowledged offers **Acknowledge**, the one-click way to clear a plain
failure from the menu's count. A blocked run offers **Show card**, because the call and Vibecop's
verdict are on the card and the log never approves anything. A run whose transcript is still kept
opens it in the main window; one that retention has pruned says so.

## Event cards and the Iris conversation

When a run ends, one **event card** is delivered: job name, status, the one-line outcome, tokens,
and a "View run" button onto the transcript. (A built-in job's card has no transcript to view, and a
built-in with nothing to report posts no card at all. Nor does a script job's: its card shows the
last line of its output, posts only on a first run, a failure or a change, and marks a line checked
without the injection guard's tier 3 with `(checked without tier 3)`; see "Script jobs".) It goes to the job's destination conversation if it
has one, and otherwise to **Iris** — the pinned conversation Iris creates at launch, keeps at
the top of the sidebar, and treats as your main conversation. (Pinned conversations refuse
`/clear`. `/new` in Iris archives it and starts a fresh one. The pin moves once the rotation's
reflection turn is done, and a card delivered from then on lands in the new Iris; one delivered
during the reflection lands in the old Iris, which is archived, and is carried into the new one's
opening summary.) A run that stopped on a refused call gets a second half as well — the call in full, and
what you can do about it; see "Approve and run" below.

One card in Iris is not a job run: when a conversation other than Iris reflects on its memory
(every 30 messages, or `/reflect`), what the reflection changed is delivered to Iris as a
**memory reflection** card naming that conversation. It has no ledger row, so it never appears in
`/jobs`, the Recent Activity briefing or `get_job_run`, and it carries no buttons: there is no
transcript to view, no call to approve and nothing for `/jobs ack` to acknowledge. Its history line
(`[Event] memory reflection in ‹title›: ‹summary›`) is guarded like any card's. A reflection that
changed nothing posts no card, and Iris's own reflections stay in Iris.

Because Iris reads every other conversation's cards and holds both job-creating tools, calling
`schedule_job` or `register_directory_watcher` from Iris itself asks you first for every job or
watch, read-only ones too (elsewhere only a job that is not read-only asks, above): the call pauses
on the same approval dialog, and declining it creates nothing — unless `autoApproveTools` (the switch a headless driver or scenario run sets) is on,
which exempts this dialog exactly as it exempts every other approval, since there is nobody there
to ask. The same ask applies to any conversation that has received a message from another session
or a background subagent's report — pinned or not, and regardless of whether the job-creating call
is in the same turn that content arrived in or a much later one: the taint is sticky for the life of
the conversation, survives a restart, and is set only by genuine delivery, never by text that merely
looks like one. Without this, a peer — or a background subagent reporting back whenever it finishes,
independent of what the owner is doing by then — could get an ordinary, non-pinned conversation to
create a standing job with nobody in that conversation ever having typed anything. An INLINE
(non-background) `invoke_subagent` result is explicitly not this: it returns as ordinary tool output
inside the owner's own turn, so it needs no taint — the owner is already there.

Every other, ordinarily-driven conversation creates a job or watch without that extra ask — except
a subagent, which is refused both tools outright (declaration and dispatch) and cannot create one
at all, however it was asked. Review is not all-or-nothing either way: a `schedule_job` carrying
`gate_script` is reviewed by you once before the job exists, in whichever conversation asked for
it, whether or not Vibecop is on (see "Gates" above). It is never created unreviewed.

Delivery never wakes a model turn. The card is a `ChatRole.event` message, drawn as a card and
never indexed for search; alongside it the card's one-line summary is appended to the destination's
history, so the next turn *you* start reads it as context. If the destination is mid-turn, the line
rides the steer inbox and the model sees it with its next tool results instead. A job finishing is
news, not a request — waking the model on every run would turn a five-minute schedule into a
five-minute agent loop. Raw run output never enters the destination's messages. (When a
five-minute agent loop is what you want, in a conversation you can talk to, that is
[`/loop`](slash_commands.md), not a job.)

The menu bar item carries the same news without opening the window. A blocked run that nobody has
acknowledged turns the icon to `!` with a count until the run is cleared: dismissed on its card
or its banner, acknowledged with `/jobs ack` or the Run Log window's **Acknowledge**, approved
with **Approve and run**, or gone with its job when you `/jobs delete` it. So does a job paused by
its breaker, a budget, its retry ladder, a failing gate, a vanished folder, a built-in this build
does not know, or a schedule that never matches, until you `/jobs resume` (or delete) it. A plain
failure, including one still on its retry ladder, and a job you paused with `/jobs pause` are
counts in the menu only; the failed-runs row opens the Run Log, where each one is acknowledged.
While a job is running, the icon shows how many.

A blocked run's row in the menu opens its card wherever the card is, an archived Iris after a
`/new` included. If the conversation holding it has been deleted, the row opens Iris with one line
naming the `/jobs ack` that clears the run instead.

**Notifications.** A blocked card, and a failed or interrupted card whose job is paused when the
card arrives — by a limit or another admission check, not by you — also post a banner, unless Iris is
active with its chat window visible and showing that card's conversation. A live approval posts one
too, unless Iris is active with its window visible, because the approval overlay is global. The
title is always `Iris: a job needs you` or `Iris: approval waiting`, because macOS shows titles on
the lock screen. The body names only the job and the tool, reduced to ASCII letters, digits and
`- _ . : / + #` (a name with nothing left reads `unnamed`), never what a run said. The actions are
Open; Deny, for an approval; and Dismiss, for a blocked card, which acknowledges it and needs the
Mac unlocked first — Deny does not, since stopping work is always safe. Nothing on a banner
approves: Open shows the call in full, and approving stays a click in the app. A blocked card's
banner comes down once its run is acknowledged, from any surface. Permission is asked
the first time a banner would be posted; denied, including by MDM, stays denied, with no re-prompt.
Turn banners off with Settings → General → Notifications ("Needs attention" by default). `swift run`
and `scripts/run-dev.sh` never post; dev testing uses Iris Dev.app.

## Approvals fail closed

Nobody is watching a background run, so it never blocks on an approval dialog. A tool call from a
background conversation is checked, after the protected-directory rule, against the job's grant —
`run_command` when the run is sandboxed (which the no-host-fallback rule has already required),
`write_file` under a read-write granted directory, `read_file` under any (see
"Grants") — then against the deterministic allowlist — a call that is already permitted needs no
human, so it runs — and anything else is denied on the spot, without consulting Vibecop and without
a dialog. The whole call is recorded, the run ends `blocked on approval`, and the card shows what
was refused — with an "Approve and run" button, below — so you can decide in the morning. A call
refused outside a grant says so on the card: `needs approval: write_file outside the grant
(nearest: /Users/me/proj)`.

This outranks everything, including the headless auto-approve used by scenario runs, and it is
inherited: a subagent or an evaluator a run spawns is a background conversation too, so delegating
is not a way around the gate. What a descendant was refused is recorded against the run itself, so
it is the run that ends `blocked on approval` and the run's card that names the tool.

The allowlist has one carve-out — the agent's own `~/.iris` directory — and it stops short of two
things. Nothing auto-allows a *write* into a protected directory: `config/`, which holds the file
that grants permissions along with the hook and plugin settings, `plugins/`, where a plugin
with an `mcp` component becomes a command spawned at the next launch, `exchange/`, where
session attachments are kept and only Iris writes ([Sessions](sessions.md#attachments)), and
`profiles/`, the access profiles and identity mappings that decide what a guest or peer may do,
which only the profile pane writes (and, under each profile's own folder, the `memory.md` a session bound to that profile reflects into, [Memory](memory.md)). That check is canonical —
case-insensitive, with symlinks resolved — so `~/.iris/CONFIG/permissions.json` or a link planted
under `memory/` is the same refusal. (`rules/` is not protected: it is prompt text, which the guard
already treats as untrusted, not a way to make something run.) And a background run gets no write
carve-out at all: it reads its own memory freely, but anything it writes needs a rule you approved
or a grant that covers it, and neither a rule nor a grant can hand it a protected directory. In a
*granted* run the two file tools are decided by the grant alone and the allowlist is not consulted
for them — so a `permissions.json` rule cannot put a granted run's `write_file` on the host path
outside its mounts, and the `~/.iris` read carve-out does not apply to a granted run's `read_file`
outside its mounts either (see "Grants").

One kind of call is never approved by the grant or the allowlist: an outbound send once the run has
read untrusted content (next section). The run proposes it to you instead, unless the job exempts that tool.

A background run cannot message other sessions either. `list_sessions`, `describe_session`,
`send_to_session`, `set_session_card` and `close_request` are not offered to it, and all five are
refused if called anyway: delivering a
message starts a real turn in an attended conversation — which would run the work under *that*
conversation's approval path — and the roster is how a sender picks its target. A run reports
through its card; it does not ask a peer to act for it, and it does not advertise itself to peers
that cannot reach it.

## Outbound sends after untrusted content

Once a conversation has read text someone else may have written (a mail, a web page, a file Iris
didn't write, an MCP result: the flag `hasUntrustedToolOutput`), a call that sends or changes
something outside the Mac asks the person when they are there and is refused in a run, where nobody
is (#812). The gated tools are `gmail_send_email`, `google_calendar_create_event`,
`google_tasks_create_task`, `search_web` (its query goes to a search provider, #825), every MCP tool whose server didn't mark it `readOnlyHint: true`, and, on a turn you typed or steered from the composer, or your own attended `/loop` tick or alarm (#1926), `vcs`'s writes (push, pull requests and their comments and ready, issues and their comments), which change GitHub as Iris's account (#1862; `vcs` never runs in a job, so it has no exemption).
Iris trusts an MCP server's own read-only marking; a server you don't trust shouldn't be installed.
A conversation that has read nothing untrusted is not gated.

**What gets asked.** In an attended conversation, the first send of each gated tool asks, with the
recipient and body on the card. Only you can answer: the command allowlist (`PermissionManager`)
never approves a tainted send, and neither does Vibecop, because the model wrote the recipient and
the body after reading the tainted content, and a model judge reads the same content. **Allow in
This Conversation** ends the prompts for that tool there; it is kept with the conversation, and a
new conversation (`/new` included) asks again. It covers that conversation only: a subagent counts
as having read what its parent read, and asks for itself even where its parent was allowed. The
card shows every argument in full. Headless and scenario runs (`autoApproveTools`) approve it as
they approve everything.

**Jobs.** A run never asks and never sends. A tainted send becomes a proposal, held for your yes in the
Inbox ("Proposals", below), and the model is told it was proposed, not sent. So does every `ask_peer`
a run makes, tainted or not, and every outbound call a read-only job makes. `search_web` is the
exception: after untrusted content it's refused, recorded on the run's card ("Approve and run" sends
it once), since its answer would reach nobody once the run has ended. A job's
exemptions are your list too: `schedule_job` and `register_directory_watcher` may propose them in
`outbound_exemptions`, but a job that carries any always asks before it is created, and the card
states each one plainly: "This job may send email to anyone without asking, even after reading
untrusted content." A read-only job can't carry one, except for `search_web`, which a read-only job
uses to read the web, and a tool that isn't outbound can't be exempted. A run's subagents share its exemptions. Afterwards only `/jobs exempt` and `/jobs unexempt`
change them; `/jobs` lists them. A
re-schedule or re-registration stores exactly the exemptions it names, as with a grant.

Not covered: a send in the same batch of
calls as the read that taints the conversation is not gated by that read, since the model wrote it
before seeing the result.

## Proposals

A job's run that has read untrusted content (a mail, a web page, an MCP result) never sends anything
itself (#1921): each `ask_peer`, MCP write and Google write it makes is kept, exactly as the model asked
it, and the model is told "Proposed, not sent". A run never sends to an A2A peer itself, so its
`ask_peer` is always a proposal, and a read-only job proposes its outbound calls whether or not it read
anything. A read-only job's other calls (`run_command` on the host, `write_file`) are still refused by its
profile: no click widens what a read-only job's run can do, and your yes runs one outbound call it
proposed, as your own act. A job's own exemptions (above) still let their tools through.

When the run ends, its proposals go to one Inbox item: each shown in full (the tool, or the peer and the
message, and every argument), with **Decline** on each; declining the last one closes the item. **Approve
the rest** (**Approve it** for one) then runs those still pending, and **Decline all** declines them; the
item takes no written answer. Your answer goes to no session, not the job's next run or the pinned Iris:
Iris runs the calls itself. An approve that can't run (the job was deleted, or the proposals changed
after the item was shown) is refused and leaves the item open, saying why. Each approved call runs once, in the order
proposed, as its own run of the job (an "approval" row, like Approve and run's), with the arguments the
item showed: never a model, and never anything read from the item's text. The checks Approve and run
makes are made again first (a protected path, the sandbox, the grant); one they refuse is recorded as not
run. A declined proposal never runs. An item whose proposals changed after it was shown runs none of
them. Each answer is written to `logs/approvals.jsonl` (layer `inbox-proposal`), and the item shows each
call's result. The job doesn't resume: its next fire goes on as usual.

A run keeps at most 20 proposals; past that a call is refused ("proposal limit reached for this run")
and the item says how many were. A proposal whose arguments are too long to show in full is declined at
once, and the item lists it as not offered. Proposals don't expire: they wait until you answer, whatever
happens to the run's row.

## Approve and run

The card for a run that stopped on an approval shows the **whole call** — the tool, every argument,
and a long body cut to its first 12 lines and 500 characters, with a note of what was cut — because
an approval given without sight of the payload is worse than no button. What the click runs is
never cut: a command, a path, a working directory or a destination is shown exactly as it will run,
every line and character (#829). An outbound send refused after untrusted content (mail, calendar,
tasks, an MCP tool) is never cut either: the click sends the body and recipients exactly as the run
wrote them, so the card shows every argument whole. A long one scrolls in an area of capped height.
A body that is cut says so on the card, with **View whole**: a sheet that reads the call from the
run's ledger record, the copy the click dispatches, and shows the file it writes to (the path
resolved against the working directory), every character of every argument and its size
(#834). The card's cut copy is what the transcript keeps; the sheet never reads from it. Nothing
makes you open the sheet first: Approve and run stays one click at every size, so a long body can
still be approved unread, by decision (#840).
Vibecop is asked about that same persisted call once the card is saved, and its verdict and reason
are then written onto the card beside the button. The card does not wait for it, because a local
model can take seconds and a run stopped in that wait would otherwise leave a blocked row with no
card at all (#521). A verdict that comes back after you have approved or dismissed the run is not
added. With Vibecop off there is no verdict line, only the button. A verdict is information, not a
veto: a `DENY` still leaves the button there, and clicking it is you overruling Vibecop, not
skipping it.

**Approve and run** dispatches exactly that one call, once, as a tracked run of its own: a fresh
hidden conversation titled `<job> · approved <tool>`, a `job_runs` row with the trigger kind
`approval` and a pointer back to the run that asked, and a follow-up card with what the call
returned. It is not "resume the job": the original turn is over, and what the model would have done
next with the result is unknowable. If the job needs to go further, its next fire takes it there.

Approving is one-shot, and the claim is stamped in the database *before* the call runs — so a
second click, a second window, or the app dying between the click and the execution all get the
same refusal rather than running the call twice. The approved run is an ordinary row, so it counts
towards the breaker and the daily budgets the next fire is judged against; admission is not re-run
over it, because a person clicking a button is not an unattended fire.

The job's **profile is re-asked at the moment you click**, not inherited from the run that was
blocked. Between the two you can have uninstalled the container runtime or turned sandboxing off,
and the answer to "may this job do this?" changes with that. In particular, a `run_command` that
came out of a background run — read-only or mutating — runs in the container or not at all: with no
VM to run it in the click is refused with `sandbox unavailable`, the claim is left unspent, and it
is never run on the host instead. A click authorises the command; it does not authorise dropping
the isolation. An approved call of a granted job runs with the same grant — the same mounts,
network and working directory — and is refused, with the approval left unspent, if a granted
directory has since moved (`grant source unavailable: <path>`); a file-tool call that was refused
*outside* the grant is never offered the button and is refused by the click before the approval is
spent, because a granted run has no host path for it to take, and the remedy is a wider grant (see
"Grants").

Precisely: *model-issued* commands. A hook is the other way a command leaves an unattended run, and
it does not follow this rule — a `BeforeTool` or command hook runs under the hooks sandbox setting
and executes on the host when no container resolves. That is deliberate rather than a gap: a hook is
configuration the user wrote, in a file only the user edits, so it is not something an unattended
model can reach for. The rule above is about what the model can issue.

A refusal is said in the conversation the card is in — the job's destination, or Iris —
because a sentence in a conversation you do not have open is the same as silence.

Three calls are never offered the button at all, and are refused again by the runner (and, for
the first, by the ledger) if one is reached another way:

- a call a **read-only** job's profile refused. It was not stopped for want of a human, so no human
  can grant it; the job would have to be created `mutating`.
- a **write into a protected directory** (`~/.iris/config`, `~/.iris/plugins`, `~/.iris/exchange`, `~/.iris/profiles`). A write there grants
  further permission rather than editing a file, and a click says a person vouches for the call —
  it does not change what may be written. Make that change yourself if you want it.
- a **file-tool call outside the job's grant** (`write_file` or `read_file` from a granted run,
  refused with `nearest: …`). A granted run's file tools have no path outside the grant that a
  click can open, so the click could only fail after spending the approval. Re-schedule the job with
  a grant that covers the directory instead.

**Dismiss** acknowledges the run: it leaves `/jobs`'s failure list and stops being exempt from
retention. The card stays in the transcript, because it is a record of what happened. Approving
acknowledges it too, in the same write that claims the call — clicking **Approve and run** is a
stronger "I have seen this" than Dismiss is, so an approved run does not sit in the failure list
waiting for a second click on a button that would now only answer "it has already been approved
once".

## Limits

A job is bounded before, during and after a run. Every number below is a global default a job's own
`JobPolicy` may override, except the global daily budget — a job that could raise the ceiling on the
whole unattended system is not a ceiling.

**Before a run**, admission decides in a fixed order: a paused job is dropped, then a disabled one,
then an overlap (skipped or queued by `policy.overlap`), then the breaker, then the budgets.

- **Breaker** — **6 runs per hour** for a scheduled job, **30** for a directory watch, each its own
  stepper. A watch fires once per save-burst, so a person editing in a watched folder reaches six
  within the first hour and the watch pauses itself on nothing but their own saves (#283); thirty is
  one run every two minutes sustained. A job that names `max_runs_per_hour` keeps its own figure over
  either setting, and `0` removes the breaker — which for a watch also removes the only bound on a
  loop the self-write filter cannot see. The run that would be the next one does not
  happen; the job is paused instead, with the count in the reason. Refusals do not count as runs, so
  a job cannot trip its own breaker by being skipped.
- **Daily token budget** — **1,000,000 weighted tokens per job** per local calendar day, and
  **3,000,000 across every background run together**. The fire that finds the day's weighted tokens
  at or over the figure pauses the job rather than starting — unless it is a built-in job, which
  spends no tokens and so is never refused by a budget. Every budget counts **weighted tokens**
  (since 5c), not raw ones:

  weight = uncached input × 1 + cache read × r + cache write × w + output × 5

  | Provider | r (cache read) | w (cache write) |
  |---|---|---|
  | Anthropic, direct and Vertex | 0.1 | 1.25 for a 5-minute entry, 2.0 for a 1-hour one |
  | Gemini | 0.1 | 0 (Gemini reports no write count; for Gemini 4 see below) |
  | OpenAI | 0.1 | 0 |

  From 2027-01-12 (00:00 UTC), Google charges 1.25x input for Gemini 4's implicit cache writes, but
  Gemini's usage doesn't say which tokens were written. So from that instant a Gemini 4 model's
  uncached input weighs 1.25, not 1, as if all of it were written: an upper bound, so a budget errs
  high (#1701). Gemini 3.x models are unaffected. On the Gemini API-key route, Iris's one-shot calls (the
  cloud guard, Vibecop's cloud judge, the fleet judge, and the guard's health probe) ask Google to write
  nothing to the cache (`cacheControl`, #1705), so Google bills their input at 1.0x; they still weigh 1.25
  here (#1876). An endpoint that refuses the field gets the call again without it, and isn't sent it again
  until Iris restarts, so a refusal costs the opt-out, never the call. On Vertex AI (ADC), Google offers no per-request opt-out ([context caching](https://docs.cloud.google.com/vertex-ai/generative-ai/docs/context-cache/context-cache-overview)),
  so those calls are written to the cache and billed as Google bills them. A model the run routes to (a subagent, a profile's
  turn, the guard's own model) gets the same weight. A run's own usage is re-weighed whenever it's
  read, so a run that spans the date counts its earlier Gemini 4 input at 1.25 too. A routed model's
  charge is priced from all its calls so far while the run is going, then fixed when the run's row
  is written. So on 2027-01-12, a day's weighted tokens jump at 00:00 UTC, not at your midnight, by up
  to a quarter of the Gemini 4 uncached input already spent that day.

  The read ratio r is the run's model's where Iris has a published figure for it (since #370):
  `claude-opus-5-6`, `claude-opus-5-5`, `claude-sonnet-5-6` and `claude-sonnet-5-5` read at 0.05,
  `claude-fable-5-1` and `claude-mythos-5-1` at 0.025, and `claude-opus-5`, `claude-fable-5`, every
  other Sonnet and every Haiku at 0.1. Any other model reads
  at its provider's r above. The model never changes w.

  Which Anthropic writes are 1-hour ones (since 5c): a job run's shared prefix (the system prompt
  and the tools, common to every run) is cached for an hour whenever some enabled, unpaused
  scheduled job that runs a model turn fires more often than hourly, and for five minutes
  otherwise. Polls, watches and built-in jobs don't count toward that: a poll runs a turn only when
  its gate reports a change, a watch is bursty, and a built-in spends nothing, so none of them keeps
  a prefix warm on a predictable cadence. A run's own history stays at five minutes, because runs
  are short. To keep one job's prefix the same from fire to fire, a run's tools don't depend on
  what the turn surfaced: a mutating run always declares `manage_fact`, a read-only run never does. The pinned conversation holds an hour on every marker. So does a conversation with a loop or alarm
  that ticks every 45 minutes or less (a self-paced loop counts at its 20-minute default), so each
  tick reads the last one's history (#1437). Everything else holds five minutes.

  Output × 5 is a floor; real output prices run 4× to 8× input. Each run is priced at the
  provider and model it ran on, which its row records, never at whatever is configured now, and the
  weights are applied when the figure is read, so a changed weight re-prices history without a
  migration. The model is the one the run's tier resolved to when it began. A row records only
  that model, not its subagents', so what delegated subagents read is priced at the higher of the
  run's model's r and the provider's, never at the subagent's own model: under an Opus 5.5 run a
  Haiku subagent's reads count 0.1, not 0.05. A row written before #370 records no model and reads
  at its provider's ratio. A row written before 5c records no provider and is priced at its
  plain total, every token at 1×, as it was charged then. In practice a 20k-token prompt that is 97% cache reads with 500 output
  tokens weighs about 5k, so a 200,000 run budget lasts about 40 such rounds instead of 10; a cold
  first round weighs about 25k. Before 5a an Anthropic run was charged nothing because Anthropic
  reports no total. A run's tokens include what its delegated subagents (and theirs, and
  any evaluator grading their work) spend **while the run is active**; a subagent still going after
  its run has ended spends against nobody's figure. Delegated tokens are counted once, on the run's
  row — a subagent has no row of its own. A run still in flight counts too: the run's total, its
  subagents' included, is written to its row after every model round — the run's own and every
  delegated one — so a run the app quit in the middle of, even in the middle of a delegation,
  still counts toward the day's figure for what it had spent.
- A refused fire writes a zero-length `interrupted` row and one card naming the figure that tripped
  it, so a pause is never silent.

**During a run**, the turn itself is bounded: **200,000 weighted tokens** and **10 minutes** (or the job's own `timeout_seconds`). Time asleep doesn't count toward a run's timeout: a run the Mac slept through, after a lid close or a sleep you asked for, carries on with the time it had left when it wakes (#608). The token
budget is checked before every model round — the run's own, and those of every subagent and
evaluator working for it — against the run's tokens so far, its subagents' included, so whichever
of them would spend past the budget is refused its next round. A round already under way is not
stopped part-way, so the run can end slightly over its budget, by at most one round of each engine
running at the time. A run cannot start a subagent in the background (`invoke_subagent` with
`background`): it is refused, because the subagent would outlive the run's budget and its result
would start a turn nobody budgeted; delegating synchronously is allowed. The deadline does not wait
for a round, and does not wait for the turn either, nor for a free thread: it is timed on a dispatch queue, so app work that is holding Swift's task threads cannot delay it (#603). At the deadline the run is closed `failed`, the
Mac is let go back to sleep and the job is free to fire again; the turn is asked to stop, and if it is parked somewhere that never
checks — a blocking subprocess, a stream with no timeout — it is abandoned rather than waited on.
The run's subagents stop with it (#323). Cancelling the run's turn at the deadline cancels the
subagent it is waiting on, and that subagent's own: the in-flight model call is cancelled, a running
`run_command` is killed with everything it started, and its container is deleted. The run's result
for that delegation reads `status: cancelled`. When the run is closed, any subagent still registered
under it is stopped the same way, so none outlives its run. So is a goal evaluator still grading
a subagent's work for the run (#464): its model call is cancelled and its grade comes back
`grading stopped`, never as a verdict. A subagent's goal loop reprompts it after any turn that ends without `goal_complete`, up to its
iteration cap (10 by default), and each reprompt is a round like any other: charged to the run and
checked against its budget first. So are the run's cloud guard calls (#689): Vibecop on its cloud
engine, and the tier-3 canary when it runs in the cloud, on the primary provider or one of its own (#1662). A canary on
a provider of its own is charged at that provider's and model's rate, as a routed subagent is (#1667), and a model with
no known rate is counted at a high stand-in rate, which a stop it causes names; a check the local guard answered while
that provider was down costs nothing. This holds whether on a tool's output, a
gate's output, a script job's posted line, or the verdict on a blocked run's card (that one is added to the run's row after it
closes), and for the short fixed-text check a routed canary sends to test whether its provider is down (#1676, #1689). A local guard engine (llama.cpp, MLX, Ollama) costs no tokens. A guard call with nothing
to charge it to is logged once ("unattributed guard usage"), never silently dropped. Each of its turns also has a time limit of its own (#402),
restarted every turn: 15 minutes by default (Settings → Advanced → Agent Limits → Subagent turn timeout),
past which the subagent ends `timed out`. That is longer than the run's own 10 minutes by default, so in a run
the run's deadline is what stops a subagent that takes too long. A subagent whose next round the run's
budget refuses ends there and then, with no further model call, and the run reads `status: failed`
and `Stopped by the background run's budget (…)` for it, not a generic stop.
Whichever bound bit, the row and the card say `budget: weighted tokens exceeded` or `budget: time
exceeded`; rows written before 5c still say `budget: tokens exceeded`, and are still read as a budget
stop. A job paused before 5c by a daily budget keeps its old reason, `daily token budget reached …`,
which reads as `budget` too.
The budget stop does not summarize — there is no budget left for a summary — and any message
you steered in mid-run is written to the transcript before the turn ends, without starting another
turn.

**One command inside the VM is bounded on its own**, by the number `run_command` was given —
`timeout_seconds`, clamped to between 10 seconds and an hour, 10 minutes if it says nothing. That
number used to be dropped the moment a command was routed to the container, so a sandboxed command
had no bound at all while the model believed it had set one; it is honoured now. At the deadline
the command is killed — politely first, then not — and the result reads exactly as it does on the
host: `Error: command timed out after N seconds`. The container itself is left alone, because a
deadline is the command's answer and not a sign of a dead container: the session, its installed
packages and its files are all still there for the next command. Stopping a run mid-command reads
differently — `Error: the command was cancelled.` — and leaves the session alone for the same
reason. This is a bound on a command, not on the run: a turn that spends its ten
minutes (by default) on six timed-out commands still ends on the run's own deadline, above.

**After a run**, a failure climbs the retry ladder: **1 minute, 5 minutes, 25 minutes**, and the
fourth consecutive failure pauses the job ("failed 3 times; paused"). A run that finally works
clears the ladder. A watch-driven fire never retries — its input was the paths the filesystem handed
it, and a retry minutes later would re-run the prompt without them; the next save is its retry.
A hand-started fire of a watch job does not retry either, for the same reason.

**A pause is permanent until you lift it.** Nothing un-pauses a job on its own — not the next hour,
not the next day, not a restart. `/jobs resume <name>` clears the pause *and* the retry ladder and
recomputes the next fire from the job's own schedule.

These global numbers are stored with Iris's API keys in its Keychain item, not in the defaults domain (#678), so a host command's `defaults write` doesn't change them; only Settings does. See [install.md](install.md) for what a Keychain prompt at launch means. The six are `ConfigManager` keys — `JOB_MAX_RUNS_PER_HOUR`, `JOB_MAX_RUNS_PER_HOUR_WATCH`,
`JOB_DAILY_TOKEN_BUDGET`, `JOB_GLOBAL_DAILY_TOKEN_BUDGET`, `JOB_PER_RUN_TOKEN_BUDGET` and
`JOB_RUN_TIMEOUT_SECONDS` — and **Settings → Advanced → Job Limits** has a stepper for each. A
stepper wound down to zero reads as "default": the figure above is what the runner then uses, and
the row says so rather than claiming a budget of nothing. Each stepper moves from the figure its
row is showing, so one click up from "default (6)" is 7 and one click down is 5 — and winding one
back down to zero is how you give that number to the default again. A job's own `policy` column
overrides any of them except the global daily budget; the run timeout's override is the
`runTimeoutOverride` key `timeout_seconds` writes.

**What zero means depends on which number it is.** An unset settings key — which is how a `0` reads
— is simply the default above. In a job's own `JobPolicy`, `0` is an answer rather than a gap, and
it means two different things: for the token budgets and the breaker it means **unlimited**, and for
the run timeout (`runTimeoutOverride`, or the legacy `runTimeoutSeconds`, whose stored `600` also
reads as "take the global") it means **take the global default**. The reason for the split is what each
number bounds: since 5c a budget bounds weighted tokens, which a person may reasonably want
unbounded, while the timeout bounds a turn that has
stopped responding, and a run nothing can end is the failure this whole section exists to prevent. A
**negative** figure is not a third answer — nobody writes `-1` to mean unlimited — so it is read as
the typo it is and takes the default, wherever it was written: a settings key, or a hand-edited
`policy` column.

**What you can see of all this.** Every one of these numbers is readable before it bites, not only
in the pause that names it. `/jobs` prints, per job, its weighted tokens today against its own
daily budget (`620k / 1M (62%)`, in weighted tokens) — how many runs it has started in the
last hour against the breaker (`2 / 6`), its place on the retry ladder (`retry 1/3`) beside its next
fire, and a policy column naming whatever it does differently from the defaults; under the table is
the whole unattended system's weighted tokens for the day against the global ceiling. `list_jobs`
carries the same figures as fields — `weightedTokensToday`, `dailyBudget`, `runsLastHour`,
`maxRunsPerHour`, `retryAttempt`, `policy`, `gateKind`, `profile`, `grants`, and
`weightedTokensTodayAllJobs` against `globalDailyBudget` — and `get_job_run` gives one run's raw
counts, its cache reads and writes, its provider and model and its `weightedTokens`, so the model answers "how
much has this job spent today?" from the same arithmetic admission decides on. A figure that could not be read is a dash in the table and a
`null` in the tool, never a zero: "nothing spent today" is a claim, and an unreadable ledger is not
one. One row that will not read inside an otherwise readable day is different: `weightedTokensToday`
prices it at zero and logs it, which errs lenient, toward letting a job run. A pause still names the figure that caused it, in the
pause reason the table prints, on the `interrupted` row and on the card.

## `/jobs`

`/jobs` works in every conversation and never spends a model turn.

| Form | What it does |
| --- | --- |
| `/jobs` | A table of every job — name, trigger (with its gate, if it has one), its policy where it departs from the defaults, when it next fires (or why it is paused), how its last run ended, its weighted tokens today against its daily budget and its runs in the last hour against the breaker — then one line per watch with what its last burst saw and what it has absorbed since launch (see "Watches"), one paragraph per granted job with its mounts and network (see "Grants"), then the day's weighted tokens across every job, then one line per unacknowledged failure with the first eight characters of the run's id |
| `/jobs ack <run id>` | Marks a failed or blocked run as seen: it leaves the failure list, and it stops being exempt from retention. Takes a full id or the first eight or more characters of one, as a card prints it; an ambiguous prefix is refused rather than guessed. The Run Log window's Acknowledge does the same in one click |
| `/jobs pause <name>` | Stops a job firing, with "paused by user" as the reason the table shows |
| `/jobs resume <name>` | Clears the pause *and* the retry ladder, and recomputes the next fire from the job's own schedule |
| `/jobs enable <name>` | Turns a disabled job back on and computes its next fire from now, so a time it missed while off does not fire it at once. It does not lift a pause: if the job is also paused it says so, and `/jobs resume` is what lets it fire (#590) |
| `/jobs disable <name>` | Turns a job off: it does not fire on its schedule, a watch, a link or `/jobs run` until `/jobs enable`. A run already in progress is not stopped. Unlike a pause, it shows no reason; the table's Next column reads `disabled` |
| `/jobs run <name>` | Fires the job now, through the same admission a scheduled fire meets. Says it is starting straight away, then reports what admission decided once the fire is over — an overlap, the breaker or an exhausted budget is named rather than reported as a run. The result itself arrives as a card. A paused or disabled job is refused up front |
| `/jobs reschedule <name> <cron> [timezone]` | Gives a scheduled or polled job a new five-field cron (the same subset `schedule_job` takes), recomputes its next fire and says when that is. Quote a name or cron with spaces in it — `/jobs reschedule "Daily digest" "0 9 * * *"` — or leave them bare and the last five words are the cron. Without a timezone a cron job keeps its own zone and an interval job (which becomes a cron job) takes the Mac's. Works on built-ins such as the daily digest; a polled job keeps its gate; a pending retry is dropped with the old schedule; a job you or the retry ladder paused stays paused, but a job paused because its old cron could never match is resumed by a cron that can, and a new cron that can never match pauses the job with that reason. The zone is any IANA name or abbreviation the Mac knows (`Europe/Paris`, `CET`, `GMT+2`). An invalid cron, a cron of six fields, or an unknown zone (a misspelled `Europe/Pairs` included) is refused with a sentence and changes nothing, and a directory watch, which has no schedule, is refused |
| `/jobs delete <name>` | Deletes a job and its ledger rows. Refused while a run is in flight. The transcripts are left for retention to clear, so a card you are still reading keeps working |
| `/jobs exempt <name> <tool>` · `/jobs unexempt <name> <tool>` | Adds or removes one tool from a job's outbound exemptions (see "Outbound sends after untrusted content"). Adding one states what it lets the job do, in the creation card's sentence; a read-only job (except for `search_web`), or a tool that isn't outbound, is refused. Like any policy change, it turns the job's link off |
| `/jobs url <name> [on\|off]` | `on` makes a link that fires the job, `iris://run-job/<token>` (`iris-dev://` for a dev build), shown once in a sheet with Copy and never saved; `on` again replaces it; `off` retires it; the bare form says whether it is on. Changing the job's prompt, profile or policy, or a model lifting your pause, turns it off. Opening the link fires the job; see "Firing a job from a link" below for what a cold launch does |

## Running one job from a terminal (`iris --run-job`)

```
iris --run-job <id-or-name> [--dry-run] [--json]
```

One job, fired once, against your real store (`~/.iris/conversations.sqlite`) with the real model
client — then the process exits. No scheduler starts, no watchers, no window. What it is for is
**measuring a job before you trust it**: run a new job or a new gate on demand and read its row —
status, tokens, duration, gate signal — instead of waiting for its cadence, feed a gate's verdicts
to an eval harness, or debug a misbehaving job under exactly the rules it has unattended. It is a
measurement and debugging tool, not a way to run jobs in production.

It behaves like `/jobs run`, not like a scheduled tick: the fire's origin is `manual`, so it meets
the same admission checks (paused, disabled, overlap, breaker, budgets) and **skips the gate** — a
person asking for a run does not get outvoted by one. `--dry-run` is where the gate is the
question: it evaluates the gate and nothing else, prints the verdict and the signal, and writes no
run row, no card and no stored signal.

Approvals fail closed exactly as they do at 3 a.m.: no auto-approve, no headless mode, no volatile
settings copy. A tool call a read-only profile denies, or one that would need a human, is recorded
as a `refused by profile` or `blocked on approval` run with the call on it — the same row and the same card a scheduled
fire would leave, so the card is in Iris, the pinned conversation, the next time you open the app.

Apart from the run's own two conversations — its hidden transcript and the pinned conversation
the card lands in — the command leaves nothing behind. The things a *launch* does and a
measurement must not (creating an empty conversation in a store with nothing selected, appending
the guard-provisioning and unreadable-row notices) are suppressed for a CLI run; the fire, its
row, its card and its approvals are untouched by that.

**It refuses while another Iris process has this home**, `--dry-run` included — a dry run
writes nothing, but opening the store may *migrate* it, and a schema migration under a live app is
a worse failure than being told to try again. Whoever holds a `flock(2)` on
`conversations.sqlite.lock`, beside the store, is the only process that may open it: the app for
its whole session, a `--run-job` for its whole run, `--seed-dev-home` while it copies. The kernel
releases the lock however the holder exits, a crash or `kill -9` included, so nothing is left
behind to clean up. The file also holds one line saying who has it, so the refusal names them:
"the Iris app (pid N) has this home open", "another --run-job (pid N, job X) has this home", or
"an iris --seed-dev-home (pid N) is copying this home". GRDB's WAL would survive two writers, but
`AppState` keeps conversation state in memory, so a CLI write behind a live app desyncs the UI and
the app then saves its stale copy over the top.

Two refusals are about the lock itself rather than a holder. An Iris build from before this lock
wrote only a pid into the file and never locks it; while that pid is alive the refusal says "an
older Iris build (pid N) holds the store", and only then does it name the file: if pid N is not
Iris at all (a crashed old build's pid handed to something else), delete that file and try again.
No other refusal suggests deleting the file, because doing that under a live holder is what lets a
second writer in. And a home whose filesystem cannot lock (some network or read-only mounts)
refuses with "could not lock the store", naming the path and the error, rather than opening it
unlocked.

What that covers: a CLI run started while the app is up, a second CLI run started while the first
is going, and several `--run-job` launched at the same instant, of which exactly one proceeds and
the rest refuse. A harness may run them in parallel and read the refusals. **The app launched
during a CLI run waits**: every window shows "An iris --run-job is using this home (pid N, job X).
Iris will open when it finishes." with a Quit button, the menu bar shows an hourglass, and nothing
opens the store until the run ends. It never times out into opening the store, and the app has no
way to stop the run: end it from its terminal, or quit Iris. A harness batch keeps the app waiting
until the batch ends, since each new run may claim the store before the app looks again. A second
app (or `swift run`) on the same home says "Iris is already running on this home" and quits, and
so does an app that finds an older build's pid in the file, or a holder that has not said what it
is within a second. An app that cannot lock the store says "Iris could not lock its store" and
quits.

| Exit | Meaning |
| --- | --- |
| `0` | The run `completed` — or, with `--dry-run`, the gate says something changed |
| `1` | Usage; no job with that id or name; `--dry-run` on a job that has no gate; a store that would not open; the store's lock held by the app, another `--run-job`, the seeder or an older Iris build; a lock that could not be taken (the path and error are named); or the job being deleted out from under the fire |
| `2` | The run did not complete: `failed`, `blocked on approval`, `refused by profile`, `interrupted` (a first signal's clean stop included), an admission refusal (paused, disabled, overlap, breaker, budget), or a gate that could not answer |
| `3` | The gate looked and nothing had changed (`--dry-run`) |
| `129`, `130`, `143` | A second signal (SIGHUP, SIGINT, SIGTERM) exited at once; a row the run had not closed is closed when the app next opens the store |

Without `--json` the row prints one field per line (`job`, `run`, `status`, `trigger`, `started`,
`duration`, `tokens`, `gate`, then `outcome` / `reason` / `blocked tool` when there is one). With
`--json` it is a single object with sorted keys, which is what a script or `jq` should read; a
refusal or an error prints its sentence to stderr and, under `--json`, a `{"error": …,
"exitCode": …, "dryRun": …}` object on stdout too, so a pipeline is never handed an empty stdout.

**Stopping a run.** The first Ctrl-C, `kill` (SIGTERM) or closed terminal (SIGHUP) stops a
`--run-job` cleanly:

- The turn is cancelled, and every host process group the run started (hooks, plugin checks) gets
  SIGTERM, then SIGKILL 2 seconds later. Both happen as the signal arrives, on the CLI's signal
  queue, so they do not wait for a free Swift thread (#372). A job's `run_command` runs in its
  container, not on the host, and the cancelled turn ends it there.
- The CLI waits for the turn to come back until 15 seconds after the signal. A turn that does not
  is abandoned.
- The row is closed `interrupted`, "stopped by a signal (SIGINT)" (or `SIGTERM`, `SIGHUP`), and
  the card is delivered. A stop that lands before the turn has started (including before the
  isolated-network check of a `network: false` grant, which it then skips) closes the row and
  delivers the card the same way.
- The run's session container gets up to 5 seconds to stop and be deleted. The CLI then starts no
  new host process, waits up to 3 seconds for the host groups to end, SIGKILLs any still running,
  and deletes by name every container this process created that is still recorded, in parallel,
  for at most 5 seconds. Here it deletes only by name, never by prefix (see below).
- It flushes its output, and exits `2`.

For a stop while the turn is running, the worst case is about 28.5 seconds after the signal: the
15-second grace, 5 for the container, 3 for the host groups and 5.5 for the deletes. A stop that
lands during the steps before the turn waits first for the step under way: the prompt guard's
model load, or the isolated-network check of a `network: false` grant, which can take about 2
minutes (a `container network ls` and a `network create`, up to 60 seconds each). Writing the row and the card needs a free Swift
thread, so a process whose threads are all blocked finishes those steps only once one frees; the
grace still counts from the signal, so that wait is not added to it.

A signal that lands once the run has closed its row does not change the row or the exit code,
which are the run's own. A built-in job has no turn to cancel and runs in milliseconds, so it finishes as usual: the first
signal only SIGTERMs the run's registered host process groups, and a built-in starts none. A signal before the run starts (while the CLI claims the store or admits the job), or
during a `--dry-run`, exits `2` at once and starts no run.

**A second signal exits at once**, with 128 plus its number: `130` for a second Ctrl-C, `143` for
SIGTERM, `129` for SIGHUP. It first has SIGINT go back to its default, so a third Ctrl-C kills the
CLI outright. The reset waits until the second signal itself has been delivered: a signal source
hears a signal before the kernel delivers it, and resetting then let the second Ctrl-C meet the
default and end the CLI before any of the cleanup below (#510). It then cancels the turn, SIGKILLs every host process group, deletes every container this
process created that is still recorded (in parallel, for at most 5 seconds), flushes and exits. A run
that had already closed its row has its card too: the card is saved before the run's container is
torn down, the slow part a second signal usually lands in. A run that had not closed its row yet
leaves it `running`, with no card. The lock goes with the process,
so a waiting app opens on its next poll, and the next Iris app to open the store closes that row as
`interrupted`, "the Iris process running it ended". The same is true of a crash or `kill -9`.

If the CLI starts with SIGHUP or SIGINT already ignored (`nohup`, or a `&` job in a
non-interactive shell), it keeps that signal ignored, so under `nohup` closing the terminal does
not stop the run. The `container` CLI clients and MCP servers the run starts each lead a process
group of their own (Foundation's `Process` does this on macOS), so neither the terminal's SIGHUP
nor a Ctrl-C reaches them. SIGTERM is always caught.

What a stop does not reach:

- A background process a command started with its output redirected (`nohup x >/dev/null 2>&1 &`)
  is left running, as it is when any command finishes.
- A container whose delete fails or runs out of time, and any container after a crash or
  `kill -9`, is left until the next launch on the same home, of the app or of `--run-job`. Each,
  once it holds the store lock, deletes the containers with that home's prefix that it did not
  make; `--run-job` does it alongside the run rather than before it. Each home names its
  containers `iris-h` plus 8 hex digits of its path's hash (`iris-h1a2b3c4d-…`), so a sweep from
  `~/.iris` never touches `~/.iris-dev`'s live containers (#492). Containers named the older,
  shared way (`iris-<uuid>`, `iris-gate-…`, `iris-hook-…`, `iris-run-…`) are swept only by the
  installed release app, because until a release with per-home names ships, that app is still
  making them.
- A container still being created (a cold create pulling its image) when the CLI deletes the
  recorded containers can be left: its delete can run before the container exists. A second signal
  does that at once; a clean stop does it when the create outlasts the 15-second grace and the
  5-second teardown. The next launch's sweep deletes it.

A `--run-job` builds one `AppState` of its own, over the store it has locked, and never touches the
app's. A skill written during the run (`write_file` into a skill folder, `create_skill`,
`update_skill`, `delete_skill`, the curator) refreshes the prompts of the run's own engines, never
the app's. The app's shared `AppState` is usable only in the app, and only while it holds this
lock: any other process that reaches it stops with a fatal error rather than open a second
`AppState` over the store.

## The job tools

Two read-only tools let the model answer questions about jobs: `list_jobs` (every job, its trigger,
its next fire, why it is paused, how its last run ended, its policy, profile, gate kind and grant
(`grants`, as stored; `null` when it has none or is read-only), its `action` (`prompt`, or
`builtin:<name>` for a built-in such as the daily digest, which runs no model), `urlTrigger`
(whether a link may fire it; the token itself is never shown), what
it has sent today against its budgets and the breaker, and — for a watch — its quiet window, its
ignore globs, its last burst's figures and what it has absorbed since launch, `null` for anything
else) and `get_job_run` (one run, by id or by the eight characters a card shows, including the
last thing the run itself said and, for a watch run, the burst's `watchSummary` as the row stores
it). Neither can change
anything: creating, pausing and deleting a job are `schedule_job` and `/jobs`, and nothing a
background run can reach.

Both are declared **only in a pinned conversation**, and refused at dispatch anywhere else even if
a call arrives regardless. The reason is cost, not secrecy: two extra tool declarations are a tax on
every turn of every conversation, and the conversation where you ask about your jobs is the pinned
one.

## Firing a job from a link (`/jobs url`)

A job can be fired from Shortcuts, Raycast or anything else that opens a URL, once you have turned
its link on with `/jobs url <name> on`. Only you can do that: no tool sets it, and `/jobs` is typed
in the composer. A sheet shows the link once, with Copy. The conversation keeps only a line saying a
link was made, never the link, and the database keeps only a hash of it, so neither the app nor
anything that can read its files can show it again; `on` again makes a new one and kills the old.

Opening the link fires the job exactly as `/jobs run` would: the gate is skipped, and overlap, the
breaker and the budgets apply. The run's row says `url`. Every fire and every refusal says so in
Iris. Repeated refusals of one job, or of links that match no job, update one line with a count
rather than adding a line each. A link carries no input, so nothing in it reaches a model.

At most three URL runs of a job start in any hour; a link held behind a running job counts as
one from the moment it is held. A fourth is refused before admission: it writes no row, never
counts toward the breaker and never pauses the job. The three that are admitted are ordinary runs:
with the job's own cadence they can still trip the breaker or spend its budget. A failed URL
run is retried by the scheduler after 1, 5 and 25 minutes, as any failed run is, and those retries
are not URL runs, so
a failing job can see three URL runs plus their retries in an hour; one URL run on a failing job
can walk the retry ladder all the way to "failed 3 times; paused". A job whose own
`maxRunsPerHour` is 1 to 3 can trip its breaker within the three admitted runs. If
`schedule_job` or `register_directory_watcher` changes what the job does (its prompt, profile,
grant or budgets), or lifts a pause you put on it, the link is turned off, and Iris says so.

If a link launches Iris while `iris --run-job` holds the store, Iris does not open until that run
has finished: the menu bar shows an hourglass, and a small "Iris is waiting" window names the run,
without taking focus from what you are doing. Up to 16 links are held this way, in order, and
checked and fired once Iris has opened, exactly as a link arriving after launch would be. Any
beyond those are dropped unread, and Iris says how many. A notification's Open, Deny or Dismiss
pressed while Iris waits is held the same way, up to 16, and applied in order once Iris has opened;
any beyond those are dropped, so nothing they asked for is done, and Iris says how many. The
waiting window says how many links and clicks it is holding. If the store is held by another Iris *app* instead (for
example `swift run` beside `Iris Dev.app`), the app the link launched says "Iris is already running
on this home", says the link was not run, and quits.

A link that launches Iris starts it without a chat window (only the waiting notice above, when a
run holds the store): the job runs once Iris has finished starting, the menu bar icon counts it
while it runs, and its card lands in Iris. Click the Dock icon, choose Show Chat from the menu bar
icon, or press the hotkey to open the chat. With Iris already open, a link opens no window. A
release build answers only `iris://` and a dev build only `iris-dev://`, so the two never take each
other's links. Iris never writes a link to a log.

A link that arrives while Iris is still starting is held rather than fired early — up to 16 of
them, a flood beyond that refused with one line — and is then checked exactly as a link arriving
after launch would be. The same cold start resumes a goal a restart interrupted and loads plugins
and MCP servers, all before any window opens. Reopening the chat window later does neither again:
plugins and MCP servers are reloaded by `/mcp reload`, or when the setup wizard finishes.

## Retention

Run history is pruned at launch and once a day after that:

- ledger rows older than **90 days** are deleted;
- for each job, background transcripts beyond its **20 most recent runs** are deleted;
- both are overridden by the same exemption: a `failed`, `blocked on approval` or `refused by profile` run that nobody
  has acknowledged keeps its row *and* its transcript, however old. Acknowledging it gives it up:
  `/jobs ack`, the card's **Dismiss**, a banner's **Dismiss**, or the Run Log's **Acknowledge**.

A pruned transcript leaves the ledger's `transcriptConversationId` dangling on purpose — the card
then says "transcript pruned" rather than offering a dead button. Only a background conversation is
ever deleted this way; if a row somehow names a conversation you can see, retention leaves it
alone.
