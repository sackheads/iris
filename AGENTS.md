# AGENTS.md

Guidance for AI coding agents working in this repo. Humans should read [README.md](README.md) first.

## What this project is

Iris is a native macOS SwiftUI AI assistant app — a compiled, local-first agent harness that bridges the user's machine and cloud LLMs. It manages multi-turn conversations, autonomous goal loops, tool execution (shell commands, file I/O, web search, MCP, Google Workspace), subagent sandboxing, and memory consolidation.

The primary provider abstraction supports Anthropic, Gemini, and OpenAI. Local inference (llama.cpp, MLX, Ollama) runs auxiliary models (Vibecop Guardian, Prompt Guard). `AppState` is the single source of truth; `IrisEngine` drives one turn of the agent loop per `processInput` call.

## Build and test

```sh
swift build                          # compile
swift test                           # full suite
scripts/test-filter.sh MyTestSuite   # focused run, guarded (see below)
scripts/check-warnings.sh            # build + tests, fails on any warning in Sources/ or Tests/
scripts/full-gate.sh                 # the PR gate: serial suite + check-warnings, in the build slot
```

**The build slot (#1528).** A full-suite gate or a timing run holds the host-wide build slot, so
two never share the machine: their deadlines and timings would both be wrong. `scripts/full-gate.sh`
takes it for you (75 and the holder's name if someone has it: try later or ask them). To hold it
across separate commands, `scripts/build-slot.py acquire --purpose "<you>: <what>" --minutes N`, then
`release`; `status` shows who holds it, for what and for how long. It exits 0 when the slot is free,
75 when it's held and 3 when it can't be reached (never free), so `scripts/build-slot.py status && <build>`
is a gate (#1830): a build or filtered run doesn't take the slot, but never starts while it's held. It lives
in `$(getconf DARWIN_USER_TEMP_DIR)build-slot/`, the same path from a plain shell and from a dev Iris hosts,
whose sandbox may write there.

**Zero warnings in our own code.** `scripts/check-warnings.sh` builds the package and the test
target and fails on any compiler warning from `Sources/` or `Tests/`; dependency warnings are
ignored. It touches our Swift files first, because an incremental build only prints warnings for
what it recompiles, so it rebuilds our modules (about a minute) but not the dependencies. It also
asks the build not to colour its diagnostics (`NO_COLOR=1`, `-no-color-diagnostics`) and strips
escape codes before matching: SwiftPM colours a redirected log whenever `CLICOLOR`, `COLORTERM` or
`TERM` say the terminal can, and an escape code inside the line hid every warning from the match, so
the gate said "clean" on a build that printed some, in some sessions and not others (#902).
A warning raised inside a macro expansion (`#expect`) prints as `macro expansion #expect:…: warning:`, naming our
file only in the `note: expanded code originates here` line after it, so the filter counts that pair at the note's place
(#1707). `scripts/check-warnings-test.sh` pins that filter against coloured and macro-expansion fixtures. A new warning is fixed
at its source: `_ =` for a result discarded on purpose, the right isolation for the code that warns.
Do not suppress it (#286). A toolchain newer than CI's can raise warnings CI's does not, and the
reverse; CI's clean build is still the authority.

**CI.** `.github/workflows/test.yml` runs `scripts/check-warnings.sh` (which builds the package
and tests) and `swift test --no-parallel` on every PR and push to main, on GitHub's `macos-26`
runner, unless a pull request touches only documentation. A push to main always runs them,
whatever it changed (#729): runs on main cancel each other, so in a batch of merges only the last
finishes, and a docs-only last push would otherwise leave main's merged code tested by nothing.
`workflow_dispatch` starts a run by hand. A first `changes` job runs
`scripts/ci-changes.sh`, which skips the build and tests only when every changed path is docs
(Markdown outside `Sources/`, `Tests/`, `App/`, `scripts/` and `.github/`; `docs/`; the README's
images under `assets/`), and runs them for anything else, anything it cannot classify, or a push
with no usable base (#535). A skipped `test` job reports as skipped, so it would still satisfy a
required check. Change the rules in that script and its test, `scripts/ci-changes-test.sh`. Serial on purpose
(#486): the runner has 3 cores, so Swift's cooperative pool is 3 threads. Every suite passes
*alone* in parallel mode there, but the full suite run in parallel misses deadlines in about 30
suites (subagent stops, per-turn deadlines, kill ladders, timeouts): about 400 suites saturate the
3 threads at once, and the result of a deadline that fired on time waits for a free one (Invariant
4). No single suite is the hog; skipping the likeliest ones does not make it green. The serial test step
takes about 15 minutes at about 8,200 tests (it was about 7 at #486's size). The build in front of it,
`check-warnings.sh` building the package and tests, takes about another 15, since it rebuilds our own
modules on purpose, so the whole `test` job is 30-40 minutes (#1801). If CI time ever hurts, the known next step is a parallel pass over everything
else plus a short serial pass over the deadline suites. It does not build the Xcode app target (needs the
Metal toolchain and signing) or run any GUI check, and the opt-in tests (`IRIS_REAL_VM`,
`IRIS_ONNX_TEST_BUNDLE`) skip there. The pre-commit checklist below still applies locally.
A second, optional workflow, `.github/workflows/a2a-real-gateway.yml` (#1731), runs `A2AFullPathTests` against romar's
real gateway on each push to main and by hand. It's not on pull requests and not a required check, so it never blocks
a merge. It reads romar through a GitHub App installed on romar alone with Contents: Read-only, whose token the job mints
for that repository only. It needs the `ROMAR_APP_CLIENT_ID` variable and the `ROMAR_APP_PRIVATE_KEY` secret, and skips,
saying so in its summary, without them. Its logs show only
pass or fail, since iris is public and romar isn't.

**Releasing.** Cutting a signed, notarized release (`scripts/release.sh`) is a separate flow from
building or testing — see [docs/releasing.md](docs/releasing.md).

### Building the Xcode app

```sh
brew install xcodegen                          # once
xcodebuild -downloadComponent MetalToolchain    # once; MLX's shaders need it, SwiftPM never builds them
scripts/build-app.sh [Debug|Release] [derived-data-dir]
```

`scripts/build-app.sh` runs `scripts/gen-xcodeproj.sh` first, which regenerates `Iris.xcodeproj`
from `project.yml` with `xcodegen`. The project is generated and gitignored — never commit
`Iris.xcodeproj`; edit `project.yml` instead. `build-app.sh` then runs `xcodebuild` and prints the
built `.app`'s path. `scripts/lib.sh` holds the `build_or_die` helper both build scripts share.

Debug builds "Iris Dev.app" (bundle id `com.bnaylor.iris.dev`): it is a dev build exactly like
`swift run`/`run-dev.sh` below (`~/.iris-dev`, `.dev`-suffixed Keychain services, the Option
hotkey), signed with the Developer ID. Release builds "Iris.app" with the installed app's own
identity (`com.bnaylor.iris`) — **never launch a locally built Release config before your first
real install**: `BuildIdentity` resolves that bundle id to `.release` exactly like the installed
app, so it opens `~/.iris` and spends the one-time settings import (`AppDefaultsImport`) that a
fresh install is meant to get once. To adopt a local Release build as your daily driver *after*
that first install (dogfooding without cutting a release), use `scripts/promote-local.sh`: it
builds Release, quits a running Iris gracefully, installs over the existing app with a Sparkle-safe
local version stamp, and relaunches — and it refuses to run unless an install already exists, so it
can't trip the first-install hazard above. See [docs/building.md](docs/building.md).

Dev builds share settings as well as `~/.iris-dev`: "Iris Dev.app" persists to its bundle id's
domain, `com.bnaylor.iris.dev`, and the bundle-less `swift run`/`run-dev.sh` binary opens that same
domain (`IrisDefaults.appDomain(bundleIdentifier:)`), so a setting changed in one is seen by the
other. The release app keeps `com.bnaylor.iris`. No build writes the legacy `iris` domain any
more (it is the process-name domain the bare binary used before #447); it is only the source
`AppDefaultsImport` copies into a domain once, on that domain's first launch (marker key
`IRIS_IMPORTED_DEV_DEFAULTS`), and on a machine that has never launched the release app it still
holds the user's real settings, so leave it alone. One exception: KeyboardShortcuts always uses
`.standard`, so a dev hotkey recorded from `swift run` lands in `iris` under its own
`toggleIrisDev` name. `Iris Dev.app` and `scripts/run-dev.sh` are still separate processes on one
`~/.iris-dev`, and only one of them can have it (#463): the second to launch says "Iris is already
running on this home" and quits. An `iris-dev://` link opened while `swift run` or `run-dev.sh` is
running launches Iris Dev.app (the bare binary registers no scheme), which refuses the same way and
says the link was not run. An app launched while a dev `--run-job` holds `~/.iris-dev` waits for
that run instead, and a `--run-job` started while a dev app is up refuses.

**Dev builds use `~/.iris-dev`, not `~/.iris`.** `swift build`/`swift run`, `scripts/run-dev.sh`,
Xcode Debug and `swift test` are all dev builds (`BuildIdentity.current == .dev`): they read and
write `~/.iris-dev`, keep their secrets under `.dev`-suffixed Keychain services, and answer to
`Cmd+Shift+Option+Space` (a dev build launched with `IRIS_DEV_HOME=/path` uses that home instead, its conversation store included, with in-memory
secrets and a volatile settings copy unless `IRIS_DEV_HOME_SHARE_DEV_STATE=1`; see docs/building.md, #1478). Only the installed release app (bundle id `com.bnaylor.iris`) uses
`~/.iris`, its own (unsuffixed) Keychain services, and `Cmd+Shift+Space` — the two never share a
home, a Keychain item, or a hotkey. `run-dev.sh` seeds `~/.iris-dev` from `~/.iris` when
`~/.iris-dev` is missing or empty, via `iris --seed-dev-home`: it copies the release home — everything under it except
`models/`, which is symlinked back to the release copy rather than duplicated (gigabytes,
read-only) — and the release Keychain items into their `.dev`-suffixed equivalents, rewriting the
bundled `~/.iris` spelling to `~/.iris-dev` in the copied `.md`/`.json` files under `memory/`,
`rules/` and `config/` only; `plugins/`, `workspaces/` and everything else are copied as-is. In the
copied `conversations.sqlite` it re-points absolute paths under the release home (each
conversation's `workspacePath`, and the goal contract, sandbox, job trigger/policy and blocked-call
JSON columns; transcripts are left alone), pauses every copied job ("copied into the dev home;
unpause to run it here"), and writes `.seeded-from-release` at the new home's root. The `.dev`
Keychain items it creates trust only the binary that made them (the bare `iris`), so Iris Dev.app
asks for the login password once per copied item, the first time it reads it
(`com.iris.secrets.dev` and, when a GitHub token was seeded, `iris.github.dev`, both at launch;
`iris.mcp.dev` and each `iris.plugin.<id>.dev` when first used; the seeder's success line lists
them): Always Allow with the app still open adds it for good, for
every Developer ID–signed rebuild; Deny, or quitting before answering, means that item asks again
next launch (#578). Creating the items with an access list that also trusts the app was considered and
rejected: it needs `SecAccessCreate` and `SecTrustedApplicationCreateFromPath`, deprecated since
macOS 10.10 (warnings in our own code, which the zero-warnings rule forbids suppressing), and those
build a trusted app only from a built app's path, which the seeder does not have. It
refuses outright if another Iris process holds the release store's lock (the installed app or a
`--run-job`: quit it and retry), if that lock cannot be taken at all, or if the
dev home already has content (remove it first to reseed). While it copies it holds that lock, so
the installed app launched mid-seed waits for it. Exit codes: `0` seeded; `3` nothing to seed
— no release home yet, the normal case on a machine that has never installed the app, not a
failure; `1` anything else. `run-dev.sh` continues past `3` and stops on `1` (or any other
non-zero, non-3 exit), because launching anyway would populate `~/.iris-dev`, and the
seeder refuses to seed over an existing non-empty destination — so a later retry could never seed
at all. A `~/.iris-dev` with content but no marker (a `swift run` got there first) is launched as
it is, with a one-line note on how to start over. In a dev process the release home stays off
limits too: its `config/` and `plugins/` are protected writes, and a watch or job mount on it is
refused as Iris's own directory.

**`--filter` takes the TYPE name, and matching nothing looks exactly like passing.** It does not
match the `@Suite`/`@Test` display string — and the display string is what the test output
*prints*, so the obvious copy-paste selects nothing and still exits 0:

```
$ swift test --filter "Vibecop under headless auto-approve"
✔ Test run with 0 tests in 0 suites passed after 0.001 seconds.   # ← ran nothing, exit 0
$ swift test --filter VibecopUnderAutoApproveTests
✔ Test run with 5 tests in 1 suite passed after 0.220 seconds.
```

This matters because the standard way to tell a real failure from a parallel-suite race is to run
the suite alone (Invariant 7). Filter by the printed name and the green proves nothing, while the
conclusion drawn from it — "not a race" — is the opposite of the truth. `scripts/test-filter.sh`
wraps `swift test --filter` and fails when **neither** Swift Testing nor XCTest ran anything; use
it, and when citing a filtered run as evidence, quote the test count (#271). A filter that matches
only an `XCTestCase` class makes Swift Testing legitimately print "Test run with 0 tests in 0
suites passed" while XCTest runs the tests fine — the script passes that run rather than crying
wolf (#301, #303).

**A test never awaits an unstructured task bare.** `await task.value` ignores the test's
cancellation, so `.timeLimit` cannot end a test parked on it and one lost wakeup hangs the whole
run (#428). Await it through `value(of:within:)` (`Tests/irisTests/BoundedWait.swift`), which fails
the test at its bound instead, and give a suite that starts tasks or processes
`.timeLimit(.minutes(1))` (#435). A stub the test holds and releases by hand parks on a `TestGate`
(same file), not a hand-rolled continuation: it usually waits inside a turn the engine started,
which the test's cancellation never reaches, so the gate ends the wait on its release, its task's
cancellation or its own deadline, and a missed deadline fails the test that waited (#1343).

**A test's real-time bound never waits on the main actor.** For the first seconds of a parallel
run the main actor is seconds behind, while dozens of `@MainActor` suites set up their stores at
once, so a `withTimeout` or deadline whose work hops to it misses, and the miss looks like a flake
far from its cause (#634, #642). Keep the hop outside the bound, or drive the deadline from an
injected clock. Heavy synchronous work (a scan of the sources) goes in a suite that isn't
`@MainActor`: `nonisolated` on a test inside one doesn't move it, since Swift Testing ran the case
on the main thread (#642). Hold the main thread in a test only as briefly as the claim needs: read an
ordering at a hook rather than hold main until it happens (#637).

**A test times elapsed bounds with `TestClock`, not `Date()`.** `Date()` counts the Mac's sleep, and a
maintenance sleep mid-run failed tests with walls they could not have spent (#605). `TestClock`
(`Tests/irisTests/TestClock.swift`) runs on `SuspendingClock`, as the product's dispatch timers do:
`seconds(since:)` for a bound, `deadline(_:)` for a polling loop, and `NSCondition.wait(until:)` for a
stub's hang. `Date()` is for what means wall time: a timestamp, a calendar date, a schedule.

**A test that compares a rendered date/time string must not read `TimeZone.current` on both sides.**
A test asserting "X's zone differs from Y's" by comparing rendered labels passed on a dev machine (a
real local zone) and failed on CI's runner (GMT) the moment both sides happened to render the same
label — not because the behavior was wrong, because the comparison assumed two different zones where
the two could legitimately coincide (#1243). Where the call takes a `TimeZone` parameter, pass an
explicit non-UTC one in the test rather than `.current`. Where it does not — the owner's own date line
always reads `.current`, by design, and cannot be redirected — assert each side against its own
expected rendering (computed separately, with the zone that side should show) rather than
cross-comparing the two renderings' real identifiers to each other, and mutant-check the gate on a
non-UTC host if you can; on a UTC host that specific mutant cannot be caught at all.

**A view that must re-render when `@Observable` state changes is tested with `ViewHost`.** It hosts the view
offscreen and reports whether the pixels changed after a mutation (`Tests/irisTests/LiveTrackingHarness.swift`,
#1277). A view that reads its data inside `body` repaints; one that took it as a captured value freezes
(#223/#224/#988). Pair every "repaints" test with a control that must not, so a blank or ticking view cannot pass
it, and narrow `region:` past any clock the view runs itself. Mutate the view to the frozen shape and watch the test fail.

**Opt-in tests.** These are skipped unless an environment variable asks for them,
because they need something the default suite must not depend on:

- `IRIS_REAL_VM=1` runs `SandboxRealVMTests` against the installed `container` runtime (zombies in
  the session container, the in-VM kill with the pool held). It still skips without a started
  runtime and a local `ubuntu:latest`; it never pulls one. Containers are named `iristest-*` and
  deleted by the test. The stub-binary sandbox tests run by default. **Run it after upgrading the
  `container` runtime:** it also pins what Iris relies on the runtime for, such as mounting by target depth
  whatever order the mounts are listed in, so an inner mount and its read-only `.iris/` win (#1842).
- `IRIS_ONNX_TEST_BUNDLE=<dir>` runs the on-device ONNX prompt-guard tests against that bundle.
- `IRIS_A2A_GATEWAY_BIN` + `IRIS_A2A_NATS_BIN` run `A2AFullPathTests` against romar's real a2a gateway and NATS,
  and `IRIS_A2A_H2_PROXY_BIN` puts a TLS + HTTP/2 front before the gateway (fake or real). `scripts/a2a-gateway-build.sh`
  builds all three from pinned sources (romar is private: your own gh access). Without them the suite runs on its fake
  gateway, over real loopback sockets, in CI's `test` job too (#1729). The optional `A2A real gateway` workflow runs
  the real mode on main (#1731).

```sh
IRIS_REAL_VM=1 scripts/test-filter.sh SandboxRealVMTests
```

**Tests that skip in a role's sandbox.** Every host command in a role conversation runs under
`sandbox-exec` (`JudgedSandbox`, `ToolExecutor.roleBox`, #1534), whatever approved it: no network but loopback, no Unix
sockets, writes only to the workspace and the user temporary folder, and a fixed (final) deny-list of credential
stores. The run sets
`IRIS_SANDBOXED=1`, and the few tests that need what it denies skip under it: process listing,
DNS, and writes to `~/Library/Preferences`. They're listed, with the reason, in
`JudgedSandboxSkip.reasons` (`Tests/irisTests/JudgedSandboxSkip.swift`), and
`JudgedSandboxSkipListTests` pins the list to its uses, so adding one is a deliberate change to that
test. A suite whose oracle needs what is denied skips whole, since its "zero lookups" tests would
pass without proving anything. CI and attended runs aren't sandboxed, so they run every one. Setting
the variable by hand skips them locally too, and CI still runs them. To check the list against the profile, run the whole suite inside it with the wiring's own setup:
`IRIS_SANDBOXED=1 TMPDIR=<a fresh mkdtemp under the user one> sandbox-exec -f <profile> -D WS=<this tree> -D
TMP=<the user one> -D HOME=<home> -D IRISHOME=<the home's .iris-dev> swift test --no-parallel --disable-sandbox`, with
every path real (`/var` is a link), and the profile written from the code, not copied by hand:
`IRIS_DUMP_JUDGED_PROFILE=<file> scripts/test-filter.sh JudgedSandboxProfileDump`.

**Never mutate `ConfigManager.shared` in a test.** It is process-global and suites run in
parallel, so mutating it races — and its setters persist, so a bad value used to outlive the process
and poison the *next* run (#109). Two seams exist so you don't have to: construct your own
`ConfigManager(store:)` over a suite of your own and inject it (`ModelLEDBar(config:)`), or pass
`protectionEnabled:` to `InjectionGuard.sanitize` / `SkillManager.loadCustomRules`. It is the
injected store that isolates you: a bare `ConfigManager()` is a separate *object* over the same
process-global store, so its `didSet`s are still visible to every test reading that key (#193).

```swift
let name = "iris-mytest-\(UUID().uuidString)"
let store = UserDefaults(suiteName: name)!
defer {   // removePersistentDomain does not delete the plist on current macOS (#178)
    store.removePersistentDomain(forName: name)
    IrisDefaults.removeSuiteFile(named: name, in: IrisDefaults.preferencesDirectory)
}
let config = ConfigManager(store: store)
```

Under test the process-global store is itself a volatile per-process suite, so nothing you set can
escape the run either way.

No Makefile. No lint config beyond the Swift compiler's own checks. Keep it that way unless asked.

### GUI testing: take the lease first

Sessions from more than one project run GUI tests on the same machine, often on the unattended
work laptop at the request of a remote session. Two runs at once steal focus from each other and
both results are worthless. Before anything that launches the app or drives the screen
(`scripts/run-dev.sh`, manual UI passes, computer use, screenshots of real windows), take the
host-wide lease with the `gui-test-lease` skill:

```sh
L="python3 ~/.claude/skills/gui-test-lease/lease.py"
$L acquire --purpose "iris: <what>" --minutes N [--on-behalf-of <peer>]  # exit 1 = held; output says by whom
$L release                                                             # as soon as GUI work ends, pass or fail
```

Exit 1 means another session has the screen: message the holder named in the output, or wait with
`--wait SECS`. Never start GUI work without the lease, and never edit or delete the lease file by
hand. If the skill isn't installed, ask the user rather than skipping this.

**Never quit the app while a SecurityAgent prompt for it is open.** A Keychain "Always Allow" reaches
the item's access list only while the app that asked is still running; a harness that quits it
first (a measurement watcher, a timeout) leaves the item untouched, and every later launch asks
again (#578). The first launch on a freshly seeded dev home asks for `com.iris.secrets.dev`, and
`iris.github.dev` too if a GitHub token was seeded, and later reads ask for each other seeded
item: wait for each prompt to be answered before measuring
or quitting.

### Worktrees: remove them when their PR merges

Every worktree builds its own `.build`, and one Swift build of iris is about 9 GB. Five finished
worktrees left behind filled the disk to under 9 GB free and failed a build with ENOSPC mid-task.
A worktree is scratch for one PR: once that PR is merged (or closed), remove it and its local branch
in the same step that reports the merge.

```sh
git -C <worktree> status --porcelain          # must be empty; if not, the files exist nowhere else
git worktree remove <worktree>                # --force only for a harness-locked tree that is clean
git branch -D <branch>                        # -D: rebase merges leave the branch unmerged to git
git worktree prune
rm -rf ~/Library/Developer/Iris/DerivedData/iris-app-*-"$(print -rn -- <worktree> | shasum | cut -c1-8)"(N)   # its app build's derived data, if it ever ran build-app.sh
```

Check the PR is actually merged (`gh pr list --head <branch> --state all`) before deleting: a
rebase merge means `git branch --merged` will not list it. Never remove a worktree with
uncommitted files without asking.

About 4 GB of each `.build` is `index-build`: SourceKit-LSP's background index, built whenever an
editor or LSP client opens the tree. `swift build` and `swift test` never need it. A worktree is
not browsed, so switch it off when you create one:

```sh
mkdir -p <worktree>/.sourcekit-lsp && echo '{"backgroundIndexing": false}' > <worktree>/.sourcekit-lsp/config.json
```

It must sit at the worktree's root: SourceKit-LSP does not read it from a parent directory (tested
2026-10-02). Add `.sourcekit-lsp/` to `.git/info/exclude` once per clone (every worktree shares that
file) so it does not make the tree look dirty. An existing `index-build` can be deleted at any time.

## Project layout

```
Sources/iris/main.swift   # one line: `try await IrisMain.run()`; the SwiftPM `iris` executable
Sources/IrisKit/          # everything else, as a library both the executable and the Xcode app link
  IrisMain.swift          # process entry: headless modes (--perf, --bench, --run-job, --eval, --context-holds-report, --guard-probe, --a2a-status, --seed-dev-home), else the app
  AppState.swift          # @Observable god-object: conversations, messages, thinking state, timing
  iris.swift              # IrisEngine: the agent turn loop, tool dispatch, goal/reprompt logic
  ToolExecutor.swift      # run_command, read_file, write_file, search_web, skill CRUD
  ChatView.swift          # main chat UI, pill rendering, SystemGroupView, SystemMessageContent
  ConfigManager.swift     # LLMProvider enum, per-tier model names, UserDefaults persistence
  Models.swift            # JSONValue, ChatMessage, Conversation, FunctionCall, GeminiRequest, …
  ToolCallParser.swift    # parses [TOOL_CALL] system messages into ToolCallDisplay
  LLMClient.swift         # Gemini streaming client
  AnthropicClient.swift   # Anthropic streaming client
  OpenAIClient.swift      # OpenAI streaming client
  SubagentManager.swift   # spawns isolated IrisEngine instances for parallel subagent tasks
  GoalEvaluator.swift     # grades completed work against a GoalContract using a fresh engine
  SandboxSessionManager.swift  # routes run_command through apple/container VMs when enabled
  GuardTierHealth.swift        # last load/inference failure per guard tier, for the P2/P3 error LED (#218)
  MemoryManager.swift     # SOUL.md, USER.md, memory.md read/write
  MCPManager.swift        # MCP client: tool discovery and call forwarding
  HookManager.swift       # before/after agent hooks (shell scripts)
  Timeout.swift           # withTimeout(seconds:) — returns at the deadline; used by run_command and Vibecop
App/                      # the Xcode app target's own sources; project.yml's `Iris` target links IrisKit
  main.swift               # one line, same as Sources/iris/main.swift: `try await IrisMain.run()`
  Info.plist                # CFBundle keys; bundle id/version/signing come from project.yml, not here
  Iris.entitlements         # empty plist — no sandbox, no JIT entitlement
  Assets.xcassets/          # AppIcon.appiconset, generated from Sources/IrisKit/assets/iris-icon.png
project.yml               # XcodeGen spec for the `Iris` app target; generated into Iris.xcodeproj by
                           #   scripts/gen-xcodeproj.sh — the project is gitignored, never commit it

Tests/irisTests/          # Swift Testing suite; one file per subsystem
docs/                     # feature pages (features.md, jobs.md, …), install.md, building.md;
                           #   design specs, plans, reviews, roadmaps
```

## Critical invariants — do not break

1. **Every new field on a persisted `Codable` type must use `decodeIfPresent` (or be excluded via `CodingKeys`).** Adding a stored property with a default value is not enough — Swift's synthesized `Decodable` throws when a key is missing, which makes that row unreadable: since #163 a message or history entry that fails to decode is quarantined and reported at launch rather than dropping every conversation, but a quarantined row is still lost to the user until someone recovers it by hand. A forgotten `decodeIfPresent` makes *every* row of a table unreadable, and that case deliberately quarantines nothing: the rows are left exactly where they are, the conversation is dropped from that load and reported, and adding the `decodeIfPresent` brings it back intact. Do not rely on that as a safety net — it only holds until something writes over those rows. Use `decodeIfPresent(...) ?? default` in a custom `init(from:)`, or add a `CodingKeys` case that excludes the new field entirely.

2. **`AppState` is `@Observable`, not `ObservableObject`.** Do not add `@Published`. SwiftUI views that hold `AppState` as a plain `let` or `@State` get automatic re-render tracking from the `@Observable` macro. Adding `@Published` or wrapping in `@ObservedObject` will break this.

3. **Tool calls run in parallel inside a `withTaskGroup`.** In `iris.swift`, all tool calls in a single model turn are dispatched concurrently. State recorded per-tool-call (e.g. `commandStartTimes`, `commandDurations`) must be keyed by a per-call UUID, not by conversation or turn. Never assume serial ordering within a single turn's tool batch.

4. **`run_command` has a 10-minute default timeout, and stopping a command stops everything it started.** The model can override the timeout up to 3600 s via `timeout_seconds`. A host command is spawned by `ProcessGroupRunner` as the leader of its own process group (`posix_spawn` + `POSIX_SPAWN_SETPGROUP`); timeout and Stop signal the whole group — SIGTERM, then SIGKILL after a grace — because killing the shell's pid alone orphans whatever it forked (#353). The pipes are drained as the command runs, and after the leader exits a group member still holding them is SIGKILLed and the pipes are then abandoned, so no read can block on an orphan; a background job that redirected its output is left running. The leader is not reaped until the kill sequence is over, so the group id cannot be reused under it. In the container, `CLIContainerRuntime.exec` records the command's in-VM group and kills it with a second `container exec` on timeout or cancel, since killing the host-side client does not reach the VM; the session container runs with `--init`, so the processes that kill ends are reaped rather than left as zombies under a `sleep infinity` PID 1 (#365). Command hooks (`HookManager`) and a plugin's `check_command` (`PluginAuthRunner`) run through the same runner, with its `timeoutSeconds` (#364). The deadlines and kill ladders (`withTimeout`'s timer, `ProcessGroupRunner`'s grace and `timeoutSeconds`, `CLIProcessRunner`'s watchdog and ladder, a job run's `RunDeadlineWatchdog`, whose claim, assertion release and turn cancel are synchronous so the commands' cancel handlers run on its thread (#603)) run on dispatch queues, never as `Task.sleep` on the cooperative pool: a pool held by blocking work held the kill with it (#372). So does what a kill must do beyond the child's reach: the in-VM group killer is fired by `CLIProcessRunner`'s ladder (`onKill`, at its start and again at its end, for a group recorded late; the killer takes the group's note before signalling, so only one fire ever signals a group and a later one cannot hit a reused id; it also leaves a per-call cancel marker, written before it reads the note, which a wrapper that records its group after the last fire finds, so it runs nothing (#572)), and a one-off `container run`'s `delete --force` by `ProcessGroupRunner`'s (`onKilled`), both spawned with `BlockingSpawn`, never from a `Task` after the call returns (#377). Every deadline, polled wait and kill grace is timed on a clock that pauses while the Mac sleeps (dispatch time, or `UptimeClock` for a polled one), never `Date()`: a deadline taken from the wall clock before a sleep has passed by the wake, so the step is killed or given up on at once (#608). A job run's deadline is on `UptimeClock` too, both the hard watchdog and `TurnBudget`'s round check, on the run's one clock: time asleep does not count toward a run's timeout (#608). Each runner's own deadline starts once the child exists: `ProcessGroupRunner` arms it after `posix_spawn`, and `CLIProcessRunner` after `process.run()` returns, re-running its cancel ladder then if a cancel landed mid-launch; a deadline or cancel that fired before the launch found no pid and left the child running unwatched (#421). Only delivering the tool result still needs a pool thread; under a held pool the command dies on time and its result arrives when the pool frees, which is accepted: the turn that reads the result runs on that same pool, so nothing could act on it sooner. A `--run-job` that is stopped (SIGINT, SIGTERM, SIGHUP) claims the run's ending, cancels its turn and SIGTERMs its host groups from the signal queue as the first signal arrives, not from a task waiting for a pool thread (#615), and ends what it started through two lock-protected registries it reads with no pool hop: `LiveProcessGroups`, which every `ProcessGroupRunner` joins just before its spawn and leaves once its leader is reaped, and `LiveContainerNames`, which every session, gate and one-off container joins before its create. Both close on exit and refuse a late spawn or create. A new host spawner or container creation site must join them, or a stopped CLI leaves it running; and the CLI deletes only the names it recorded, never by the `iris-` prefix, which `~/.iris` and `~/.iris-dev` share (#463, #492). Do not remove any of these behaviours.

5. **`commandStartTimes` and `commandDurations` on `AppState` are transient.** They are not part of `Conversation`, not persisted, and must not be added to any `Codable` type. They exist only to drive the pill timer UI within a single app session.

6. **Gate tool exposure; never broadcast dead-weight declarations on plain turns.** Every declared tool consumes prompt tokens on every call (the perf ladder in #129 showed 30 tools consuming ~3,100 of ~5,100 prompt tokens — 61% of the payload) and invites unprompted tool eagerness (e.g. #132's `rename_conversation` unprompted calls on first messages). When adding or modifying a tool:
   - *Unconfigured prerequisites:* If a tool requires external authentication or credentials (e.g. Google refresh tokens in `ToolExecutor.getTools`), omit the declaration when unconfigured so an unconnected install does not spend prompt tokens (#133, #144). Make the prerequisite flag injectable (`workspaceToolsEnabled: Bool = ...`) so tests never touch global config.
   - *Workflow triggers:* If a tool belongs to a specific command flow (e.g. `propose_goal_contract` for `/goal`, `rename_conversation` for `/rename`), offer it **only** on the triggering turn using a dedicated system-event prefix (`IrisEngine.goalDraftTriggerPrefix`, `IrisEngine.renameTriggerPrefix`).
   - *Lifecycle state:* If a tool is valid only during an active state (e.g. `amend_goal_contract` gated on `ladderContract?.isLocked == true`, `reach_checkpoint` gated on `hasLadder && !isFinalMilestone`), gate declaration on that state. A state-gated tool, once declared in a conversation, stays declared for the rest of it (`StickyTools`, 5c), and its dispatcher refuses the call when the state is off. Workflow-trigger tools stay one-turn-only. Stickiness holds only for attended `.main` turns, keeps each tool at its gated position in the list, and never survives a hard strip (`IrisEngine.hardStrip`: unattended turns, non-main principals); a new state-gated tool joins `StickyTools.eligible` and gets an off-state dispatch refusal with a test.
   - *Declaring is also enforced:* a model can name a tool it was never offered, so the dispatcher refuses any call to a tool that round did not declare (`IrisEngine.offeredToolNames`, #811). A tool left undeclared is therefore unreachable on that turn; sticky declarations count as offered. A per-tool refusal for an off state still belongs with each gated tool, as defence in depth.
   - *Reference:* See #144 for the canonical pattern (dropping 12 dead-weight tools slashed declaration tokens by 41% and whole-prompt size by 25%).

7. **Never mutate process-global state in a test.** Suites run concurrently, so a test that writes a global decides behaviour for whatever else is running at that moment. The failure is always the same shape and always misleading: a suite that passes under `--filter` and fails intermittently in the full run, with the failure pointing at innocent code. Diagnose it by running the suite alone — if it only fails in company, look for a global before you look at the code under test.
   - **`ConfigManager.shared`** — construct an isolated `ConfigManager(store:)` over your own `UserDefaults` suite and inject it, or pass injectable parameters (`protectionEnabled:`, `workspaceToolsEnabled:`). Its setters also *persist*, so a bad value used to outlive the process and poison the next run (#109). A bare `ConfigManager()` does not isolate you — it is a separate object over the same process-global store (#193).
   - **The guard tiers** — use the task-scoped seams, not the singletons: `CoreMLEvaluator.$scopedModel.withValue(.init(model))` and `AuxiliaryModelManager.$scopedEngines.withValue(["canary": engine])`. `.init(nil)` means *explicitly no model*, which is different from no scope. Before these existed, one suite's malicious-probability mock blocked another suite's content and the first diagnosis blamed `ConfigManager`, which no test touches (#237). The seams cover `InjectionGuard`'s process-wide verdict cache too: a call under either scope neither reads nor writes it, because a hijacking canary's block on shared text (the default empty USER.md) used to be served to every later engine in the process (#375). An *unscoped* call still shares that cache, so scope the tiers whenever a test asserts on what the guard decided. Nothing writes `CoreMLEvaluator.shared`'s model in a test any more; a test that needs an installed model uses `CoreMLEvaluator()` of its own.
   - **`~/.iris`** — under test `IrisPaths.default` is an empty per-process temp home, not the real one, so nothing that resolves through `IrisPaths` can write the developer's allowlist, memory or skills again (#290, #304). A tool argument spelled `~/.iris/...` expands to `IrisPaths.default`, the test home; any other `~/` path still expands to the real home. This holds for the file tools only (`read_file`/`write_file`, anything that goes through `IrisEngine.expandTilde`) — `run_command`'s shell expands `~` itself, before the argument ever reaches Iris, so a test's `run_command` call is not isolated by this and still reaches the real home. It is still one home for the whole process: a test that writes through `PermissionManager.shared` or another `.shared` manager is visible to every suite running beside it. Build your own `IrisPaths(root:)` over a temp directory and inject it (`PermissionManager(paths:)`, `AppState.permissions`). Isolation tests that check the real home use both `IrisPaths.standard` (this build's home) and `IrisPaths.release` (the installed app's).
   - **The working directory** — `FileManager.changeCurrentDirectoryPath` moves the whole process. Pass the base in instead (`BinaryResolver.resolve(relativeTo:)`), and resolve repo-relative paths from `#filePath`, not from the cwd (`PerfPaths.repoRoot`) (#242, #160).
   - **`PerformanceProfiler.shared` is not a case, and was checked (#250, #269).** Four suites read it and none is serialized. `active` is keyed by the id `beginTurn` returns, so `activeProfileForTesting(id)` only ever sees the caller's own turn. Only the unkeyed reads — `recentCommands`, `activeCountForTesting` — could race, and the suites asserting on those construct their own `PerformanceProfiler()`.

   See **Build and test** above.

8. **Every chip in the composer's `VStack` must be height-bounded.** `ChatView` stacks the goal chips — `GoalContractPanel`, `LockedContractChip`, `CheckpointPauseChip`, `CompletionReportChip` — directly above the composer. An unbounded subview there can collapse the surrounding layout and blank the entire window the instant the chip appears; the app stays responsive, which makes it read as a state bug rather than a layout one. Wrap the chip in a `ScrollView` and cap it with `.frame(maxHeight:)` (320-340 is the established range). This matters most for chips whose height grows with the contract — anything embedding a `ForEach` over criteria or verdicts. Nothing enforces this at compile time, and it has escaped twice: `aa141d5` capped the three chips that existed then (#62), and `CheckpointPauseChip` was added later without a cap, reintroducing the same bug (#164).

9. **A behaviour change must falsify its own documentation before it lands.** Describing the new thing is the easy half, and not the half that fails. The defects that actually ship are *existing* sentences the change made untrue — and they survive precisely because adding a new paragraph feels like compliance. Two places carry them, and the second matters more:
   - **`README.md` and `docs/`** — a stale claim misleads a human, who can at least notice it is wrong. Feature detail lives in that feature's page under `docs/`, linked from the README; the README is the front-page pitch and changes only when the pitch does (#531). So the sentence a change made untrue is usually in a `docs/` page, and that is where to look. The README has a budget: under about 800 words, and at most six "Why it's worth a look" bullets, so a new one replaces one rather than adding a seventh. Feature detail never goes in the README.
   - **Agent-facing strings** — `GoalContract.oracleText` (injected into *every* reprompt), the `description` fields in `ToolExecutor.getTools()` and the tool declarations in `iris.swift` / `SubagentManager.swift`, and the system prompts. A stale one steers the model wrong on every turn, silently, and no UI ever shows it.

   Slice D3 is the worked example: it made a cleanly-graded checkpoint advance without pausing, added a correct README bullet saying so — and left the neighbouring bullet still promising "pausing for your review", plus three agent-facing strings telling the model that a checkpoint always pauses. The README was fixed by a docs task; the model kept being lied to until a whole-branch review caught it.

   **Search, do not compose.** Grep for the behaviour you changed and read what comes back. "Nothing was falsified" is a legitimate and common answer; having looked is the requirement.

## Patterns and conventions

- **Tests** use Swift Testing (`@Suite`, `@Test`, `#expect`). Do not use XCTest. See `Tests/irisTests/ToolCallParserTests.swift` for style.
- **`AppState` in views.** The main `ChatView` holds `@State var state = AppState.shared`. Pass it to child views as a plain `let appState: AppState` — `@Observable` tracking does the rest. Do not inject via `@EnvironmentObject`.
- **Emitting messages from the engine.** Use `pushToUI(role:text:conversationId:)` on `IrisEngine`, which calls `appendMessage` on `AppState`. If you need a stable UUID for the message (e.g. to key timing state), pass `id:` to `pushToUI` before calling.
- **Tool schema changes.** When adding or modifying a tool parameter, update the `FunctionDeclaration` in `ToolExecutor.getTools()` AND handle the new argument in `ToolExecutor.execute()`. Both must stay in sync or the model will see a schema that doesn't match what the executor reads.
- **Streamed replies (#541).** `updateMessageContent(persist: false)` writes a streaming reply's text to `AppState.streaming` (one box per message), not to `conversations`; only the final `persist: true` write reaches `conversations`. Read a message's text through `liveContent(of:)` / `liveMessage` / `liveMessages` wherever a user or another session sees it (a row, copy, export, `read_conversation`, the save's overlay), and never in the chat window's root, the sidebar, the activity strip's list or the message grouping: reading a box there re-evaluates the whole window on every token, which is what this fixed.
- **Secrets items (#750).** Change keys in a Keychain secrets item with `KeychainManager.updateSecrets` / `updateSecretsOrThrow`, which hold one lock across load, change and save. Every writer saves the whole dictionary, so a load-then-save outside it can drop another writer's key. `replaceSecrets` replaces a whole item: a copied item or a test's fixture only.
- **`IrisEngine` actor helpers.** The `group.addTask` closures in the tool dispatch loop are `@Sendable` and not actor-isolated. Access actor-isolated state (like `self.state`) through small `async` helper methods on `IrisEngine` that do the `MainActor.run` hop — not inline inside `addTask`.

## Things that have bitten us

- **Codable field without `decodeIfPresent`** drops all conversations silently on next launch. This has happened. Every new persisted field needs `decodeIfPresent` or a `CodingKeys` exclusion — no exceptions.
- **`readDataToEndOfFile()` blocking on orphan processes.** When a shell command spawns a subprocess (e.g. `docker` → `docker-buildx`), the child inherits the stdout/stderr pipes. Killing the parent doesn't close the pipes. The old fix, `pkill -9 -P <pid>` in the `terminationHandler`, ran after the parent had exited, when its children had already been reparented to launchd and matched nothing. `ProcessGroupRunner` kills the process group instead and never reads to end-of-file unbounded (#353); see Invariant 4. Hooks and the plugin `check_command` had the same `readDataToEndOfFile` pattern until #364 moved them onto it; the check's `readabilityHandler` also lost output written just before exit (#368). A new host spawner should use `ProcessGroupRunner` (`capture` gives a deadline plus cancellation) rather than `Process`; `CLIProcessRunner` still uses `Process` but drains incrementally and has its own ladder.
- **Killing the `container` CLI does not kill the command in the VM.** SIGTERM to `container exec` or `container run` fails to forward ("missing signal in xpc message"), and SIGKILL leaves the command and its children running in the container (CLI 1.1.0, measured for #353). A timeout or cancel has to act inside the VM: `CLIContainerRuntime.exec` kills the recorded group, and the ephemeral `container run` path deletes its named container. A `sleep infinity` PID 1 never reaps what that kill leaves, so each timeout left two zombies for the life of the session (#365); `--init` makes the CLI's init PID 1, which reaps them and also forwards `container stop`'s SIGTERM (stop went from about 9 s to 0.15 s, measured on CLI 1.1.0).
- **`withCheckedContinuation` ignores task cancellation.** The Stop button cancels the Swift Task, but a bare `withCheckedContinuation` never wakes up. Wrap it with `withTaskCancellationHandler` so cancellation can terminate the subprocess and resume the continuation.
- **AttributeGraph cycle from `.textSelection` on agent Markdown views.** A `.textSelection` modifier on the agent message `Markdown` view caused a heisenbug cycle (invisible under the debugger), so `0ed19c8` took it off (#28). It came back in #895 after Brian's hands-on check on 2026-12-23 counted 0 cycles with it on. The risk is unmeasured, not ruled out: five shapes built to cycle logged 0 "cycle detected" in stderr and os_log on macOS 26, so no capture is proven, and the PR build's 0 over 13 drag-selects shows nothing. Watch for Iris pegging the CPU or hanging during a selection or a layout, and suspect this first.
- **Unconditional tool declarations bloating prompt tokens and causing tool eagerness.** Broadcasting 30 tool declarations cost 61% of turn tokens and caused the model to rename conversations unprompted on first messages (#132, #133, #144). Gating tools by credentials and workflow triggers cut declarations from 30 to 17 (-41% tokens) with no loss of capability for the flows that use them.
- **Mutating global `ConfigManager.shared` in tests.** Leaked settings across parallel test suites, caused flaky runs, and persisted dirty state into user defaults (#109). The documented escape hatch then quietly had the same hole: `ConfigManager.store` was static, so a test's own `ConfigManager()` wrote to the process-global store anyway and `EmojiSettingsTests` passed on ordering luck (#193). The store is per-instance now — inject one.
- **Docs that describe the new behaviour while still asserting the old one.** The additive half of a docs update gets done and the falsifying half does not, so a README ends up containing both the new truth and the old lie in adjacent bullets (#195). Worse, the same staleness hides in agent-facing prompt strings, where nothing surfaces it and the model is misled on every turn. "Update the README" was a checklist line here for a long time and measurably did not work — 23 of 179 `feat` commits on main touched README. Feature detail now lives in `docs/` pages linked from the README, which changes only when the front-page pitch does (#531); the falsifying half is just as easy to skip there. See invariant 9.
- **An unbounded chip in the composer stack blanking the window.** A goal chip with no height cap collapsed the surrounding layout the moment it rendered, emptying the sidebar and main pane while the app kept responding (#62, `aa141d5`). Fixed for the chips that existed then; a later chip arrived without the cap and did it again (#164). Bound every chip you add there (Invariant 8).
- **A guardian model silently approving host writes.** Vibecop judged each call from the command text alone, with no workspace and no memory of the person's Deny; a small cloud model approved a `touch` and an `rm -f` in `~` on the host minutes after the person denied the same shape of command (#600). On the host its APPROVE now counts only when `ReadOnlyCommand` says the call can only read, and not at all for a command after a Deny in that conversation. `ReadOnlyCommand` is a trust boundary, and its first version lost to one flag nobody knew (`rg --hostname-bin` runs any file): programs, their options and `find`'s tests are all allowlists, git is out (repo config runs programs on reads, and the VM can write it), and a read it approves runs as judged, never as the user's shell would run it: `zsh -f` with the judged `PATH` and an allowlisted environment (`AppState.ApprovalSource.vibecopRestricted` → `ToolExecutor.hostSpawn`), because a string gate cannot see what `~/.zshenv` will do. A change to it adds a row to the refusal tables and a mutation; it never loosens a rule to make a command pass.
- **A transient field holding a durable decision.** D2 recorded human verdicts only in `lastGoalEvaluation`, which the next `beginGoalEvaluation` overwrites and `sanitizeLoaded` clears on load. That was invisible while grading happened once, at the terminal gate; D3's per-checkpoint grading would have destroyed a judgement and asked the user again. Durable decisions live on `GoalContract` (`waivers`, `judgements`), never on the transient surfacing fields.

## Pre-commit checklist

- [ ] `swift test` is green
- [ ] `scripts/check-warnings.sh` exits 0: no compiler warnings in `Sources/` or `Tests/` (#286)
- [ ] If you cite a **filtered** run as evidence: it ran a non-zero number of tests, and you say how many. `--filter` matching nothing exits 0 (Invariant 7; see Build and test, #271)
- [ ] If you added a field to a persisted `Codable` type: it uses `decodeIfPresent` (Invariant 1)
- [ ] If you added or modified a tool with a credential prerequisite, a triggering command, or a lifecycle state: its declaration is gated on it rather than exposed unconditionally on plain turns (Invariant 6; see #144)
- [ ] If you added or changed a tool parameter: `getTools()` schema and `execute()` handler are both updated
- [ ] If you added a test that configures settings: it does not mutate `ConfigManager.shared` directly; uses a `ConfigManager(store:)` over its own suite, or an injectable parameter (Invariant 7; see Build and test)
- [ ] If you added a view to the composer's `VStack` in `ChatView`: it is wrapped in a `ScrollView` and capped with `.frame(maxHeight:)` (Invariant 8)
- [ ] If you changed user-facing or agent-visible behaviour: you searched for what it made **untrue** — in `README.md`, `docs/` and agent-facing strings (`oracleText`, tool `description` fields, system prompts) — and fixed what you found. Feature detail goes in its `docs/` page; `README.md` changes only when the front-page pitch does. README still within its budget; no duplicate feature sections. Finding nothing is fine; not looking is not (Invariant 9)
- [ ] No large build artefacts committed (`.build/`, `*.o`, `*.onnx` model weights, etc.)
- [ ] After the PR merges: its worktree and local branch are removed (see Worktrees, above)

## Reviewing a PR

- **Check the "What does this change make untrue?" answer** (the PR template). Grep for the
  behaviour the PR changed yourself, in the places Invariant 9 lists, and treat a stale sentence you
  find as a finding like any other. An agent-facing one is the more serious: the model reads it on
  every turn and no UI ever shows it (#198). CI's `changes` job lists, in its step summary, the
  agent-facing strings in the changed files that share a word with the diff
  (`scripts/agent-strings.sh <base> <head>` locally, #629): a starting point for that grep, never a
  verdict, and it never fails the build.
- **Post the review on the PR** (`gh pr review <N> --comment`), never only as a message to a peer:
  a review that is not on the PR is invisible to Brian and to the merge.
- **Out of draft means armed to merge.** `gh pr ready <N>` is the reviewer's lgtm. The Auto-merge
  workflow arms the PR on its next sweep, and Brian's approval (CODEOWNERS) sends it to the merge
  queue, which tests it on top of everything ahead of it and rebase-merges it. Nobody runs
  `gh pr merge`. Every review thread must be resolved first; an open one blocks the merge. A sweep
  runs from `main` when the PR signal workflow finishes, which runs on the pull request's own events
  (ready, a push, a label added or removed, opened, reopened), so arming takes seconds after the
  signal finishes: the first such run armed three PRs 12 seconds after its signal (#1567, run
  47987639787). It also has a 10-minute schedule, which has never fired in this repository and is
  kept as a fallback (#1567: GitHub blocks the `pull_request_target` event the workflow used on
  public repositories). To arm one at once, run
  Actions → Auto-merge → Run workflow, from `main`, with the PR number. A PR the merge queue ejected, or whose auto-merge was disabled on its page, stays
  disarmed until a push, a label added or removed, ready or reopen: so a flake is retried by
  toggling a label, and a real failure on top of main isn't queued again on its own. An ordinary
  push is seen through the head commit's date, which is the pusher's clock, so a skewed clock can
  re-arm a PR early or late; merging still needs Brian's approval. A PR that
  conflicts with main is skipped until it's rebased. A fork's PR is never armed by the workflow:
  Brian arms it by hand, with the PR page's Enable auto-merge or `gh pr merge <N> --auto`.
- **`hold` stops it.** Label a PR `hold` to disarm auto-merge and take it out of the queue: the sweep
  the label starts does it within about a minute. A dispatch for that PR (Actions → Auto-merge → Run
  workflow, from `main`) does it at once. Remove the label to re-arm, the same way. Approving a PR without `hold` merges it as soon as CI is green.

## House style

- Short comments only — for non-obvious *why*, not *what*.
- No `TODO:` / `FIXME:` left behind unless tied to a tracked issue.
- No emoji in code or commit messages.
- Conventional commits (`feat:`, `fix:`, `docs:`, `chore:`). Co-credit the model in the trailer.

## Docs layout

- **Feature pages:** `docs/<feature>.md`, or a heading in `docs/features.md` for a short one, linked from the README. Install and build detail is in `docs/install.md` and `docs/building.md`.
  - One heading per feature, edited in place. Never append a second section for a feature that already has one.
  - A section that outgrows about a screen (about 300 words) moves to its own `docs/<feature>.md` and leaves a one-line link behind.
  - Every README `[Details]` link must keep resolving: rename or move a heading, and fix the links to it.
- **Design specs:** `docs/specs/YYYY-MM-DD-feature-name.md`
- **Implementation plans:** `docs/plans/YYYY-MM-DD-feature-name.md` (superpowers plans go in `docs/superpowers/plans/`)
- **Reviews:** `docs/reviews/YYYY-MM-DD-feature-name-review.md`

## Where to look first

- **New here?** Read `AppState.swift` for the data model, then trace a turn: `IrisEngine.processInput` → `processInputBody` → model call → `withTaskGroup` tool dispatch → `executeFunctionCall` → `pushToUI`.
- **Adding a tool?** `ToolExecutor.getTools()` (schema with gating / `workspaceToolsEnabled`) + `ToolExecutor.execute()` (handler) + trigger gate in `IrisEngine.processInputBody` if command-specific + tests in `Tests/irisTests/ToolSurfaceTrimTests.swift`.
- **Changing the UI?** `ChatView.swift` for the message list; `SystemGroupView` / `SystemMessageContent` / `toolCallRow` for system-message pills.
- **Stuck?** `git log --oneline -- <path>` shows recent intent; commit messages are descriptive.
