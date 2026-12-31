# GitHub Identity

Iris's own GitHub contributor identity (#966, the first slice of the #974 access
boundary) is a real account, like `sackheads-bot`, that she commits, pushes and opens pull requests
as, independent of your own identity. **The account is yours to name** (#1184): create one and give its
username in Settings (or `iris --set-github-login`). This page calls it `<account>`; in the
repository this feature was built in, it is `iris-main`. Until a username is set, Iris behaves as if
no token were configured: the tools are not offered and git is untouched. This closes the actual clickhole the feature was
built for: a session running under your ambient `gh`/git auth authors its own PRs as `@bnaylor`,
and with `CODEOWNERS = * @<you>` nobody — including you — can approve your own PR. The account
fixes part one (she authors as herself); CODEOWNERS plus an approval gate fix part two for
*other* routine PRs (yours, or `sackheads-bot`'s): she can clear them without that being a blank
check. GitHub still blocks an author approving their own PR, so an account-authored PR still
needs a second code owner — see "The account's own PRs" below.

**The one thing locked down is approval, not contribution.** Iris pushes and opens PRs as
the account freely. What stays under you is approval of anything that matters:
`CODEOWNERS` makes the account's own approval count only for `/docs/` and `/assets/` (not their `plans/` and `specs/` folders) — a structural
guarantee for `Sources/`/`Tests/`, not a request she might ignore — and the `github_approve` tool
refuses to even submit an approval on anything else, as defence in depth on top of that. For a
rename *out of* `plans/`/`specs/` specifically, CODEOWNERS is not that guarantee (see "The three
tools" below) — `github_approve`'s own check is the only thing standing there, not a second layer.

## The tools

Two host-side tools, declared to the model only when a token, the account's username and a
non-empty allowed-repos list are all configured and GitHub confirms the token is that account's (see
"Setup" below). Every call is bound to the user-configured allowed-repos list before anything else
happens: a repo not on the list sends nothing.

- **`vcs(action, repo, …)`** (#1435): an agent's pull requests, under a policy the tool enforces
  rather than an approval prompt.
  - **Actions:**
    - `fetch`: GitHub's `main` into the workspace as `origin/main`, plus a `branch` (as `origin/<branch>`) or a
      pull request's head (`pr`, as `origin/pr/<n>`) if given. Nothing is checked out. Fetching `main` or a role's
      own `agent/<role>/…` branch leaves the conversation as it was. Fetching another session's branch (a
      reviewer fetching the author's), a PR head, or any branch on your own turn brings someone else's code, so
      it taints the conversation.
    - `push`: the workspace's `branch` to GitHub's branch of the same name. It's never `main`, and a role pushes
      only `agent/<role>/…`. With `force`, it replaces GitHub's branch under a lease on what GitHub had a moment
      before.
    - `resolve` (#1550): the Swift packages the workspace's `Package.resolved` pins, into `.build/repositories`,
      so `swift build` works in a role's sandbox, which has no network (unless its profile's
      [GitHub](agent_profiles.md#network-and-github) switch is on). Only packages already in `main`'s
      `Package.resolved` are fetched (a version bump of one is fine). A **new** dependency refuses the whole call: you
      run `swift package resolve` from your own terminal, or merge the dependency to `main` first. A package at a
      commit `main` doesn't pin brings code nobody here reviewed, so it taints the conversation.
    - `pr_create`: a draft into `main`, from a branch already pushed. `draft` defaults to `true`.
    - `pr_comment`
    - `pr_ready`: marks a draft PR ready for review, which is a reviewer's lgtm; the Auto-merge workflow arms it on the sweep that event starts, seconds after the event's signal finishes (#1567). A role
      may ready only another session's PR, one whose branch is under a different `agent/<other>/…` in this repository:
      never its own, never a branch that isn't an agent's, and never a fork's, whatever its branch is called (#1559).
      That's rule 25, told by the head branch and the repository it lives in, since every agent's PR is the same
      account's. Your own typed (or steered) turn, or your own attended tick or alarm, may ready any.
    - `pr_view`: state, branches and description.
    - `pr_checks`: the CI checks on the head.
    - `issue_view`: an issue's title, state, labels, description and its latest ten comments (#1420).
    - `issue_list`: issues by `state` (open by default, closed or all) and an optional `label`, one line each, at
      most 50, pull requests left out.
    - `pr_diff` (#1862): a PR's changes, file by file (name, status, counts, then the patch), cut at 30,000
      characters, and GitHub lists at most the first 100 files. A fork's PR works too.
    - `pr_reviews` (#1908): a PR's reviews (author, state, the commit each is on, when), then its inline review
      comments (path and line, author, commit, when), then its conversation comments, each list oldest first and each
      body quoted and capped, the whole cut at 30,000 characters. It's what a review loop read with `gh api`.
    - `pr_file` (#1908): one file at the PR's head commit, read through the API, so it needs no `fetch` and works in a
      session with no workspace; a fork's PR works too. Its first line names the repository, PR, the head's full sha,
      the path and the lines shown; each line is numbered, as `nl -ba` numbers it (a CRLF file too), and any other line
      break inside a line (a bare `\r`, U+2028) is shown as an escape. `start_line` and `line_count` pick lines, as for
      `read_file`, and a long file is cut at 30,000 characters with where to read on; one line longer than that is shown
      cut, so the next call moves on. A path with a `.`
      or `..` segment, a leading or doubled `/`, a backslash or a control character is refused (a dotfile such as
      `.github/workflows/test.yml` is read), and so are a directory, a binary file, one over GitHub's 1 MB inline
      limit and a missing path, each saying which.
    - `repo_file` (#1908): one file at `ref`, a branch, tag or commit, read exactly as `pr_file` reads one, with the same
      numbering, cut and refusals. Left out, `ref` is the repository's default branch as GitHub reports it, not a
      spelled `main`. The ref is resolved to its full sha first, and the first line names both (`owner/name main at
      <sha>: path (lines …)`). One that names no branch, tag or commit is refused, as is a ref outside git's name rules.
      It's for code no PR touches, or a file's base: main's copy of a file a PR deleted.
    - `whoami` (#1908): which account `vcs` acts as, from what the identity check recorded, so a session can confirm
      it without posting something and reading its author. It names the configured login and whether the token is
      verified as that account's, unverified, or another account's (that account named), or says the check hasn't
      finished yet, or that the token changed since it ran
      (another process set a new one, and the re-check starts then). It makes no request, needs no `repo`, never shows the token or its fingerprint, and doesn't taint.
    - `pr_list` (#1862): PRs by `state` (open by default, closed or all), newest first, one line each (number,
      title, draft, head and base), up to `limit` (1 to 50, default 50).
    - `issue_create` and `issue_comment` (#1862): open an issue, or comment on one. Like `pr_comment`, they post
      publicly as Iris's account.
  - **Who gets it:**
    - A `.main` session with a `/role`, attended or not. It opens PRs only from branches starting
      `agent/<role>/`.
    - Your own attended conversation, from any branch but `main`.
    - Never a subagent, evaluator or MCP guest. A turn a guest's message started or steered gets it only as the role
      it steered, and only when that guest's grant (Settings → Integrations → Guest access) ticks Iris's GitHub
      account (#1088 S2). That gives it the reads, plus two writes (#1088 S2b): a `push` to the role's own
      `agent/<role>/` branches (not a force push, so the role's own commits there can't be rewritten; the owner or the role
      rebases) and a `pr_create` from one that is a draft. Both hold only while the guest's own message is the conversation's
      only untrusted text: anything else it read (a peer, fetched code, any file read, or a command that could reach the network: on the host or in a sandbox with network) keeps the taint rule. A command run in the role's offline sandbox doesn't count (Brian: "Only commands that could reach the network count as outside text; file reads still count"), so testing in the sandbox before a push leaves the lift open. The owner's own commands run with the network, so a role session you've worked in yourself has that mark for good, and a guest's push there is refused with a message saying so: give the guest a fresh session instead. The rule is by tool, not by what a command reads: `read_file` always counts, but a command run offline that prints a file (`cat`, `grep`) doesn't, so text already in the worktree from elsewhere, an earlier fetch or a mounted folder, can reach a guest's turn that way without closing the lift (accepted with Brian's ruling). A request for a non-draft pull request is
      refused, not opened as a draft, and both still meet the role's own branch rules and protected paths. A guest's
      message is outside text, so every other write (`pr_comment`, `pr_ready`) meets the taint rule below and is
      refused, and `github_approve` is never offered.
    - A session bound to an access profile only when that profile grants Iris's GitHub account (#1088 S1). An access
      profile is a JSON file in Iris's protected `profiles/` folder, `~/.iris/profiles/<id>.json` (`~/.iris-dev/` in a
      dev build; #974): not an [agent profile](agent_profiles.md), which grants nothing. The grant is one entry in its
      `credentials` list, `{"type": "github", "id": "iris"}`, added by hand, since no setting writes it. Without it
      the tool isn't offered and a call is refused, as it was for every profile-bound session before. Nothing in the
      app binds a conversation to an access profile yet (#961 is held for #974), so today this reaches only a session
      bound some other way, such as a job's run, which carries the profile of the conversation that made the job.
      `github_approve` stays your own turn's alone, whatever a profile grants.
  - **Through a mirror** (#1435 slice 2): `fetch` and `push` go through a bare mirror Iris owns under
    `~/.iris/vcs/`, a protected folder. The workspace never talks to the network. The mirror fetches the branch
    out of it, and `fetch` writes refs into it with a fetch that runs in it with Iris's settings forced.
    Neither step runs the workspace's hooks, filters, diff drivers, `core.fsmonitor` or `url.insteadOf`. A
    symlinked `.git`, or one pointing into Iris's folder, is refused.
  - **How `resolve` fetches:** Iris reads `main`'s `Package.resolved` from its own mirror and contacts each package by
    `main`'s spelling of its URL, never the workspace's, with no credential. The request names nothing the agent
    wrote: it fetches every branch and tag into Iris's own copy under `~/.iris/vcs/packages/`, then checks the pinned
    commit there, so a commit on no branch or tag is refused. Each package's folder in `.build/repositories` (SwiftPM's
    own name for it) is replaced by a fresh clone of Iris's copy, so a config planted in the old one never runs. A
    `.build` or `.build/repositories` that is a symbolic link is refused. In the sandbox, `swift build`, `test`,
    `run` and `package` get `--force-resolved-versions`, so they use only those pins and never fetch.
  - **`push`'s checks, in the mirror:** no protected path in any of the branch's commits (one added and then
    removed still counts), at most 300 files and 5 MB of new content, and no symbolic link pointing outside the
    repository.
  - **Protected paths:** `pr_create` first lists the branch's changed files (a rename's source
    included). It refuses one under a protected path:
    - `.github/workflows/`, `.github/actions/`, `CODEOWNERS`, `docs/plans/`, `docs/specs/` and `.gitmodules`;
    - `pr_create` checks it when the PR is opened, and `vcs push` checks it on every push. A push made some other
      way (host git, while it still holds the credential) isn't checked;
    - the list lives in `~/.iris/config/vcs-policy.json`, a protected file, and an unreadable one
      refuses every `pr_create`.
  - **The taint gate:** on a conversation that has read outside text, `push`, `pr_create`, `pr_comment`, `pr_ready`,
    `issue_create` and `issue_comment` run only on your own attended turn, where you see the call. A peer's message
    that once reached the conversation doesn't change that; it only turns `/yolo` off there, so the write asks (#1929).
    On your own typed or steered turn, or your own attended tick or alarm, a peer's message counts as outside text even when no tool output did, so after
    one, your write asks, under `/yolo` too; an unattended tick still reads only what its tools read.
    A turn you steer from the composer while it runs, a `/loop` tick's or an alarm's included, is yours from then on,
    so you no longer wait for it to end and type the request again (#1929): `vcs` is offered from then on even in a
    conversation with no `/role`, and on an unattended loop's tick the write asks you in a dialog, not in the Inbox or
    the fleet judge (with `/yolo` on and no peer's message, it runs unasked, as on a turn you typed); that dialog holds the tick until you answer it or press Stop, and the loop's next tick waits for it. A peer's or a guest's message mid-turn doesn't do that. An attended `/loop` tick or an alarm's turn in your own conversation is yours too (#1926, Brian:
    "In general I'd like to fix bugs like this."): its write asks as a typed turn's does, and its dialog holds the loop
    until you answer it or press Stop; a peer's, a guest's, a job's, a subagent's or an `--unattended` tick's isn't.
    On a turn you typed or steered, or your own attended tick or alarm,
    each of them also asks you first, once (Brian, #1862: "every public vcs write asks once in a tainted conversation"),
    as a send after outside text does ([#812's outbound gate](features.md#outbound-send-gate)): no saved rule or Vibecop
    answers that ask, and "Allow in This Conversation" lets every `vcs` public write in that conversation run unasked
    after (it allows the tool, `vcs`). Unless `/yolo` is on: as for every send after outside text (#1230), YOLO approves
    it without asking. With no outside text read, they run unasked. A turn you didn't type or steer, and that isn't your own attended tick or alarm, is as before:
    an unattended loop's write is held or judged (below), and a guest's lifted push or draft PR runs. On an unattended loop's tick they're held
    for your Inbox instead (#1520): one item showing every argument (a PR's title and body, a comment's text), which
    runs that exact call once if you choose to and nothing otherwise. There's no Always allow, since no rule covers it.
    With Judge fleet loops' calls on (#1534), a loop with a role asks the fleet judge first, showing it every word
    the call would send; only its exact APPROVE runs the call, under the branch rules above, and anything else is held
    as here, with its reason.
    In a job run, or on a turn a peer started in a conversation that isn't an unattended loop, they're refused and the
    result says it needs you. The one exception is a role turn a guest steered under a grant of Iris's GitHub account,
    which may push its own branches and open a draft pull request (above, #1088 S2b). `fetch`, `resolve`, `pr_view`, `pr_checks`, `pr_diff`,
    `pr_list`, `pr_reviews`, `pr_file`, `repo_file`, `issue_view` and `issue_list` are reads and always run, an unattended tick's included.
    What `pr_view`, `pr_checks`, `pr_diff`, `pr_list`, `pr_reviews`, `pr_file`, `repo_file` and the issue reads return taints the
    conversation, and so does a `fetch` of
    someone else's code (above).
  - **Fleet code (#1420):** on a repository marked collaborators-only, another fleet role's work is a milder
    taint. That covers a `fetch` of its `agent/<role>/` branch, or of a PR whose head is one in the same repository
    (not a fork), and `pr_view` or `pr_checks` of such a PR. Its only effect: on an unattended loop's turn, the saved
    prefix rules for `swift build`, `swift test`, `scripts/test-filter.sh` and `scripts/check-warnings.sh` still count,
    so a reviewer can build and test the branch it fetched. Every other consequence of taint stays: the outbound
    gates, Vibecop's host approve, the secret-read rules, and every other prefix. Any other outside text makes it
    full taint for good. The main defence is upstream: a tainted author can't `vcs push` unattended without your answer
    in the Inbox, so a poisoned fleet branch needs you to approve it into existence. The mark is the backstop.
    - **The mark:** in `vcs-policy.json`, `"repos": {"owner/name": {"strangersCanWrite": false,
      "collaboratorsOnlyUntil": "2027-04-28"}}`. GitHub's collaborators-only interaction limit expires (the most it
      lasts is six months), and Iris's account can't read it without admin rights. So the mark carries the limit's
      end date and holds only strictly before it, from midnight UTC on that day. Past it, or with no date, the repository
      counts as open, and the conversation says so once. Renew the limit on GitHub (sackheads/iris's ends
      2027-04-28), then update the date. A file holding only `repos` keeps the default protected paths; a file that lists its own
      `protectedPaths` uses exactly that list, an empty one included, since that's the owner's choice.
- **`github_approve(repo, pr)`**: attended, non-guest-origin main conversation only. It submits an `APPROVE` review as the account, but only if the PR
  is open and every changed file (including a rename's source path) is under `docs/` or `assets/`
  and not inside a `plans/` or `specs/` folder of `docs/` at any depth (those are instructions that
  sessions read and execute, so a human approves them); anything else is refused outright, never submitted. The approval is bound to the exact commit
  checked (so a push after the check can't ride it), and the result says if the PR moved while it
  was being checked.

  **This is the only place a rename out of `plans/`/`specs/` is actually caught.** GitHub's own
  CODEOWNERS feature resolves ownership from the PR's current diff only — verified empirically
  (#1186): renaming a real `docs/plans/` file to a plain `docs/` path requested the broader `/docs/`
  owner set, not `@bnaylor` alone. A raw `gh pr review --approve` run directly with the account's
  credential, bypassing this tool, has no equivalent check and is **out of
  policy** for approving anything that CODEOWNERS alone would route to the account.

The token itself is read from the Keychain only inside the client that makes these calls; it never
appears in a prompt, a tool argument, a tool result, or an error string (scrubbed as hygiene, not
as the control — see "What the credential is," below).

## The account as a git contributor

Beyond the two tools, `run_command`'s own host git commits as the account when it touches an allowed
repo. Since #1435's slice 3 it holds **no credential**: a push or fetch goes through `vcs`, whose mirror is
the one place Iris's credential helper runs.

- **Identity.** Commits attribute to the account (`user.name` is its username, `user.email` GitHub's
  `<id>+<account>@users.noreply.github.com` noreply address — no separate email to configure). The
  id comes from the same `GET /user` call that confirms the token's identity. GitHub only
  recognizes the bare `<account>@users.noreply.github.com` form for an account that enabled "Keep
  my email address private" before July 18, 2017; any account set up for this feature now gets
  only the id-based form, so that's the one used (#1188).
- **No credential on host git (#1435, Brian's F5).** Every host `run_command` runs its git with
  `credential.helper` emptied at command scope, which clears any helper from your own config (a
  keychain helper included), and with no askpass and no ssh. So neither Iris's token nor yours is
  reachable from it. `gh`, and git's remote commands (`push`, `fetch`, `pull`, `clone`, `ls-remote`,
  `remote`, `submodule`, …), git spelled as a path or run through another program, and git with `-c`,
  `--config-env`, `--exec-path` or `--git-dir`, are yours alone to approve: no rule, Vibecop or YOLO
  approves them, and Always allow isn't offered. Pushing and fetching are `vcs push` and `vcs fetch`.
  **What this stops, and what it doesn't:**
  - The strip and the person-only list stop the **direct** forms: a `git` command, a helper, `security`, or a git variable in the command itself.
  - A script, a hook or an interpreter on a turn you approved, or **any host turn under YOLO**, can still reach the credential in your login keychain. For example: `bash x.sh`, `security -i`, a hook a repository's `core.hooksPath` names, or `python -c`. No check on a command's text can be complete.
  - The full fix is containing host agents: #1435's S5, parked.
- **No hooks in a role conversation's git.** Every host `run_command` in a conversation with a `/role`, or a delegate
  of one, runs git with `core.hooksPath=/dev/null`, `core.fsmonitor=false` and the rest of the sandbox's git overrides
  (no pager, editor, diff or signing program from the repository; its credential helpers emptied). That holds whatever
  approved the command: the fleet judge, your Inbox "Run it", or an Always-allow rule. The environment is inherited, so
  the git SwiftPM runs during a build gets it too. So a planted hook or fsmonitor doesn't run, and neither do the
  clone's own hooks: a repository whose pre-commit checks matter has to run them as a build or test step. A
  conversation without a role is unchanged. This is defence in depth, not a boundary: a setting git names per remote
  or per driver (`remote.<name>.uploadpack`, a `filter.<name>` command) can't be forced this way, so a config planted
  in a bare mirror under `.build/repositories` can still run a command on fetch. Every host command of a role runs in the
  role sandbox, so such a command only ever runs boxed (#1534 S4, [the role sandbox](loops.md)). Needs git 2.31 or later, for `GIT_CONFIG_COUNT`; macOS's own git is
  2.54 (Apple Git-157).

  **Until then, on your side:** in **Keychain Access**, open the `github.com` internet password, go to **Access Control**, choose **Confirm before allowing access**, and remove `git-credential-osxkeychain` from the always-allow list. Any helper read then raises a macOS prompt you can refuse, whoever asks. The same goes for any other token you keep there that an agent shouldn't read silently.
- **In the sandbox VM** git is Iris's wrapper: every local command, no hook, no transport and no credential, and
  commits carry this identity ([Git inside the sandbox](sandbox_repositories.md#git-inside-the-sandbox)).
- **Isolation.** None of this touches `~/.gitconfig` or any other ambient git/`gh` state. It's
  injected per `run_command` invocation, scoped to exactly the repos on the allowlist — a remote
  for any other repo behaves exactly as it did before this feature existed.

### What the credential is

The design goal is **identity separation, not credential-hiding.** The account's PAT is Iris's own
contributor credential, the same way `sackheads-bot`'s tooling holds its credential — Iris already
runs from a highly privileged place on your Mac, so hiding this one token from the model buys
nothing. What actually bounds the account is **not** a withheld token scope: the PAT has
`Contents`, `Pull requests` and `Issues`, each read and write — a real contributor needs to push.
The bound is branch protection (a PR plus a code-owner review to merge) and CODEOWNERS (her
approval only counts for `/docs/` and `/assets/`, minus `plans/` and `specs/`), with the in-Swift allowlist and the
`github_approve` gate on top — except a rename out of `plans/`/`specs/`, where CODEOWNERS does not
see the old path and only the `github_approve` check stands (see "The tools" above).

## Setup

Set the account's username, its token and the allowed repositories in **Settings → Integrations →
GitHub**, or by command on a headless machine (step 2). The pane and the commands share one set of
checks, so each accepts the same usernames, tokens and repo lists. The tools are offered only
while GitHub confirms the token belongs to the named account (`GET /user`), since otherwise commits
would be signed as one account while the token acts as another. Three outcomes, all shown in the pane:
**match** (tools on); **mismatch**, GitHub answered with a different username (tools off, and the pane
says "This token belongs to X, expected Y"); and **unverified**, GitHub could not be asked, offline or
an error (tools off, and the pane says it couldn't verify, never that the token is wrong). The check
runs in the background after launch, so the tools appear a moment after Iris starts; it never delays
launch. Saving a token or username in the pane turns the tools off at once and re-checks, and a token
replaced by command is caught at its first use (step 2); an unverified
result is retried at most once a minute, when a turn next asks whether the tools are on. A mismatch is
not retried: fix the token or username (or press Check token).

1. **On GitHub**, once, in the web UI or `gh`:
   - Ensure the account exists (you choose its name), and make it a **write collaborator** on each repo Iris
     should act on.
   - Issue it a **fine-grained PAT**, scoped to those repos only, with `Contents`, `Pull requests`
     and `Issues` each set to **read and write** — no Administration, Secrets, Workflows or
     Settings. Give the account a verified email.
   - Commit a `.github/CODEOWNERS` file:
     ```
     * @bnaylor
     /docs/          @bnaylor @<account>
     /assets/        @bnaylor @<account>
     /docs/**/plans/ @bnaylor
     /docs/**/specs/ @bnaylor
     /.github/CODEOWNERS @bnaylor
     ```
     `Sources/` and `Tests/` are deliberately absent — they fall under `* @bnaylor`, so only you
     can approve code or test changes. `@bnaylor` is listed on the `/docs/` and `/assets/` lines too:
     GitHub takes a file's owners from the last matching pattern, not every pattern that matches, so
     without you there the top `* @bnaylor` line would not apply and your own approval would not
     clear a docs PR (approval is what sends a PR to the merge queue). The account's approval still
     counts there. `sackheads-bot` is not an owner: every agent session
     posts as it, so its approval would let a session clear its own docs PR. The two `**` lines are later and more specific, so they win: they take
     `docs/plans`, `docs/specs`, `docs/superpowers/plans` and `docs/superpowers/specs` back to you
     alone, because those hold instructions sessions execute and a docs-only PR runs no CI. `**`
     matches zero or more folders, which is why one line covers both depths. CODEOWNERS patterns are
     case-sensitive, so `docs/Plans/` falls to the `/docs/` line; the `github_approve` gate compares
     case-insensitively and refuses it, and so must any other bot approval path.
   - On the `main` ruleset, require a pull request with review from code owners, and enable
     **both** "Dismiss stale pull request approvals when new commits are pushed" **and** "Require
     approval of the most recent reviewable push." Both matter: stale-dismissal fires at push
     time, so without the second setting a late approval of an older, routine-only commit could
     still count toward merging a newer head that added a `Sources/` change.
2. **On the Mac**, enter the account's username, paste its token and add each repository in the
   Settings pane, or run, after updating to a build with this feature:
   ```sh
   printf '%s' '<account-username>' | iris --set-github-login
   printf '%s' '<the account's PAT>' | iris --set-github-token
   printf 'owner/repo\n' | iris --set-github-repos
   ```
   All three read from stdin, never argv (argv is visible in `ps`). The repos list is one `owner/name`
   per line; the allowlist is empty — nothing is allowed — until you set it, and the setter
   refuses the whole write if any line is malformed. A username is 1 to 39 letters, digits and single hyphens (GitHub's own rule); empty input clears it.
   A value saved in the Settings pane takes effect at once, with no restart (#1861): the tools appear
   once the identity check below confirms the new values, which a turn starts as soon as they change,
   and they go away the moment one is removed. A value set by command is another process's: a running
   Iris picks up the repos and the login at its next launch. A new token needs no relaunch (#1914): the
   identity check keeps a SHA-256 of the token it confirmed (in memory, never the token), so the next
   GitHub call that reads a different one, a role command's token and git's credential included, doesn't
   use it. That call says "GitHub's token changed since Iris checked its account; re-checking it", the
   tools go off, and the next turn checks the new token's account. Until that check matches, the new token isn't
   used anywhere: a check that finds another account's, or can't verify it, keeps it unused.

**First-time setup needs all three:** the account's username, its token and at least one allowed
repository. With any missing, Iris behaves as if no token were configured and the tools are not offered. Even with
all three, they stay off until the check above confirms the token is the account's. While they're off on an
install with any of the three set, a turn you type in a plain session tells the agent which piece is
missing, in fixed words ("GitHub tools are off: allowed repos not set", "… the identity check is
pending"), so it doesn't guess at a `gh` that would prompt; it never shows the token or a login the
check didn't confirm. An install with none set says nothing (#1861).

Once both the GitHub-side and Mac-side setup are done, Iris can already **approve other people's
routine PRs** (yours, or `sackheads-bot`'s) as the account — that's the main clickhole relief, and
it works without anything further.

### The account's own PRs

`CODEOWNERS` names `@bnaylor` and `@<account>` as owners of `/docs/` and `/assets/`.
The account approving *other* routine PRs works today. Its *own* authored PRs
(`vcs`'s `pr_create`) can't be self-approved — GitHub blocks an author approving their own PR —
so an Iris-authored routine PR needs your approval (you are an owner there). `sackheads-bot` was
once an owner there too, with a second proxy for it planned (#1170); it no longer is, because every
agent session posts as it, so its approval would let a session clear its own PR.

## Known limitations

- **A second remote in the same checkout, named as an extension of an allowed repo, fails loudly
  rather than silently.** The `includeIf` git config that scopes the identity and credential to an
  allowed repo is per-*repository* (so an unrelated repository, or a repository elsewhere on disk,
  is never affected) but not per-*remote*: once any remote in a checkout matches an allowed repo
  and loads the routing config, that config's rewrite rules apply to every remote resolved in that
  same checkout. A second remote whose name is a literal string extension of the allowed one (for
  example `owner/iris` allowed, a second remote pointing at `owner/iris-fork`) gets its URL mangled
  and the push or fetch fails outright. This is the accepted trade: the alternative — not rewriting
  at all — is exactly the silent fall-back to your own ambient SSH key that this feature exists to
  prevent. In practice this only bites a checkout that deliberately keeps a second, unrelated
  remote whose name happens to extend an allowed one.
- **Iris-authored routine PRs need your approval**: no other owner of `/docs/` or `/assets/` can
  approve them (see above).

## Review focus

The input classes a reviewer of this feature's code should check: a PR touching `Sources/` or
`Tests/` (directly, by rename, or on a later page of changed files) is refused by `github_approve`;
a push landing after the approve check does not ride the approval; a repo not on the allowlist
reaches neither the tools nor `run_command`'s git identity; a guest-origin or unattended turn never
sees `github_approve` even if a call is forged, and a guest-origin turn reaches `vcs` only on its guest's grant (#1088 S2); the credential never appears in a tool result or error
string; the git-identity environment never changes behavior for a repo that isn't on the
allowlist.
