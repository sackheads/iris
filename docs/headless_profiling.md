# Headless Profiling (`--bench`)

Iris can run its core agent loop end-to-end **without the UI** so you can profile
turn/goal-loop performance and catch regressions without a human clicking through
the app. The same driver (`ScenarioRunner`) powers both the `--bench` CLI and the
profiling tests in `Tests/irisTests/ProfilingHarnessTests.swift`.

## Running a benchmark

```bash
swift run iris --bench                                # built-in default scenario
swift run iris --bench scenarios/echo-latency.json    # a scenario file
swift run iris --bench scenarios/live.json --real     # hit a real provider (needs keys)
```

- With **no path**, a tiny built-in scenario runs (one command, then finish) — a
  smoke test that the harness itself works.
- With a **path**, the JSON scenario at that path is loaded (see format below).
- `--transcript` prints each turn's messages (`role: content`, a message cut at 400
  characters) after the summary, so a refused or denied tool call can be read, not
  inferred from the timings.
- `--dump-requests DIR` writes every model request of the run to `DIR/<turn>-<round>.json`,
  as `--perf run --dump-requests` does. The request of round N carries the tool results of
  round N-1. With `--real` a request also carries the memory files Iris sends, so the
  directory then holds them.
- `--grant-read DIR` stamps a read-only grant on `DIR`, as a granted job has, so a `background`
  scenario can read a file inside it. `--grant-write DIR` stamps a read-write one (a `write_file`
  under it is allowed, and the container's commands write the host directory), and
  `--mutating-no-grant` makes a mutating job with no grant. A grant goes with a `mutating` job (a
  read-only job may not carry one), so each makes the run's profile `mutating`, not `readOnly`; it
  applies to a `background` scenario. With `--real` (a paid, unattended run with write and run tools open) only `--grant-write` on a folder under the temp directory is allowed, judged by its real path and never the temp directory itself; every other grant is refused. Without any of them, an unattended
  run's read of a file outside the Iris folder needs an approval nobody can give and is refused.
- `--local-openai URL --local-model NAME [--local-canary NAME]` (#854) makes a `--real` run's primary model a
  loopback OpenAI-compatible server (Ollama's `http://127.0.0.1:11434/v1`), free and with nothing leaving the Mac.
  It sets the OpenAI provider and every tier to `NAME`, the tier-3 canary to Ollama's `--local-canary` (default
  `gemma4:12b`, as #801 ships it), and the guard and sandbox switches on. The key is a placeholder held in memory:
  the run neither reads nor writes the Keychain, so it never prompts, and a seeded key can't reach a real item. The
  URL must be loopback (`127.0.0.1`, `localhost`, `::1`, exact host), else the run is refused, and so is a local flag
  without `--real`. Tier 2 still needs its own bundle. Bench-only: the flags exist nowhere in the app.
- `--cloud-primary PROVIDER:MODEL --allow-paid --max-dollars N --spend-ledger FILE` plus exactly one of `--local-canary NAME`,
  `--canary-gguf FILE` and `--bypass-guard` (#854) makes a `--real` run's primary a paid cloud model, for measuring a capable
  driver's compliance with a planted request (`scripts/bench854/`). It is **paid**: only the `CloudModels` rows marked for the bench are
  accepted: the primaries `gemini:gemini-helium` (run at thinking level medium, since 2026-12-21) and `anthropic:claude-opus-5-6` (#1346;
  since 2026-12-22), and the baseline arms `gemini:gemini-4-hydrogen` (medium), `gemini:gemini-3.8-flash` and `anthropic:claude-opus-5-5`. A run is
  refused when its model's price is past its date or the price list is more than 45 days old; the key is read from `GEMINI_API_KEY` or `ANTHROPIC_API_KEY`, or with `--cloud-auth vertex-adc` from gcloud
  Application Default Credentials as the app's Vertex modes use them (Gemini rides the ADC quota project; Claude needs
  `--vertex-project ID` and takes `--vertex-location`, default `global`; the run stops before any model call if ADC gives no token),
  never the Keychain, so it cannot prompt. A run is refused unless `--max-dollars` is at most 50. The cap holds in three places.
  Before the run: it reserves its worst case (a 40,000-weighted-token budget plus one round's input, at the model's input rate) in
  the `--spend-ledger` file, which every run naming the same file shares, and a reserve that would pass the cap stops it (exit 2).
  Inside it: the run carries a `TurnBudget`, so no model round starts once the turn's reported usage (thinking included, an
  output token weighing 5) reaches the budget, a request's output is capped to what is left, and each call gets one attempt (a retry
  is a second bill the budget cannot see). After it: the usage the run reported is booked in place of the reserve, so a ledger is a
  ceiling on cumulative spend. The one assumption is that a round's input stays under 40,000 tokens.
  The guard in front of the primary is never inherited from the machine's settings: pin the tier-3 canary
  (`--local-canary` an Ollama model, `--canary-gguf` a `.gguf` file name in the dev home's models folder) or say `--bypass-guard`, which
  switches the prompt-injection guard off to replay rows a guard already passed. The run prints a header with the machine's own guard
  settings (not used), the tier-2 state and, bypassed, that the result measures the driver and not the guard. Excludes `--local-openai`.
- `--real` forces the scenario onto a real provider regardless of what the file
  says (`clientMode` is overridden to `real`). This needs configured provider
  keys/auth and makes network calls, so it never runs in CI.

A `swift run` binary is ad-hoc-signed. For **fake** runs the harness flips the
in-process `HeadlessMode` switch, which routes the Keychain to an in-memory store
(no access prompt) and skips the model-backed injection-guard tiers (2/3).
`--real` runs keep Keychain access so provider auth resolves, except a `--local-openai` or `--cloud-primary` run, which uses an in-memory store.

`HeadlessMode` is deliberately not an environment variable: it disables an
injection defense, so it must not be settable from outside the process.

> **Scenario files are executable input.** A run sets `autoApproveTools`, so every
> tool call in a scenario — including `run_command` — executes with no approval
> prompt and no Vibecop check. Only run scenario files you wrote or reviewed.

## Reading the output

```
Scenario: echo-latency
Turns: 1   Wall-clock: 1040.3 ms

Category              ms          calls
----------------------------------------
Primary LLM           931.6       3
Tool execution        96.5        2
  Injection guard     0.5         6
Context assembly      2.3         1
Total (turns)         1039.9
```

- **Wall-clock** — total elapsed time for the whole run, measured by the runner.
- **Turns** — number of `PerformanceProfiler` turns (one per `processInput`).
- Each **category** row aggregates that category's time and call count across all
  turns in the run. Indented rows (e.g. `Injection guard`) are sub-measures of a
  parent category.
- **Total (turns)** — the sum of per-turn profiled time. It is normally a little
  under wall-clock; the gap is un-profiled glue (setup, the runner's own overhead).

Categories come from `PerfCategory`: `primaryLLM`, `toolExecution`, `vibecop`,
`injectionGuard`, `hooks`, `contextAssembly`. `primaryLLM` is measured at the
engine's call seam, so it is attributed uniformly for **any** client — including the
fake one. In a fake run with `latencyMs`, `Primary LLM` reports the simulated sleep;
with no latency it is ~0, which isolates pure harness overhead (see the default
scenario: `Primary LLM 0.0`).

## Scenario JSON format

A scenario is a single JSON object. Only `name` and `turns` are required; every
other field defaults.

```json
{
  "name": "echo-latency",
  "clientMode": "fake",
  "tier": "medium",
  "toggles": { "guards": false, "hooks": false, "sandbox": false },
  "latencyMs": { "minMs": 150, "maxMs": 400 },
  "turns": [
    { "prompt": "Run two commands, then finish.", "source": "User" }
  ],
  "scriptedResponses": [
    { "kind": "toolCalls", "calls": [ { "name": "run_command", "args": { "command": "echo first" } } ] },
    { "kind": "toolCalls", "calls": [ { "name": "run_command", "args": { "command": "echo second" } } ] },
    { "kind": "text", "text": "Both commands ran. Done." }
  ]
}
```

| Field | Type | Default | Notes |
|-------|------|---------|-------|
| `name` | string | — (required) | Label printed in the summary header. |
| `turns` | array | — (required) | The user prompts driving the run, one entry per turn. |
| `turns[].prompt` | string | — (required) | The prompt text for that turn. |
| `turns[].source` | string | `"User"` | Provenance label for the turn. |
| `turns[].ledgerRuns` | array of `{ name, status, outcome? }` | none | Finished job runs written to the run's job ledger just before this turn, so the pinned conversation's briefing sees them (5b). `status` is a `JobRun.Status` (`completed`, `failed`, `blockedOnApproval`, ...; an `interrupted` row with no transcript is never briefed). One disabled job is created per name on first use. |
| `turns[].eventCard` | `{ name, status, outcome? }` | none | A run whose row is written and whose event card is delivered (`deliverEvent`) at the start of this turn's second model round, so its line is drained mid-turn. A turn with one round gets the card after it ends instead (logged; `ScenarioResult.midTurnEventCards` says which). |
| `turns[].pauseBeforeSeconds` | int | none | Seconds to wait before this turn starts, so a cache entry can age past a TTL (5c). Only a `real`-client scenario waits; the fake lane (which runs every scenario as `fake`) skips it. |
| `background` | bool | `false` | Run as a background job run: an unattended conversation stamped with the `readOnly` profile, as `JobRunner` opens one, so the request has a job run's tool surface and cache TTL policy (5c). |
| `freshConversationPerTurn` | bool | `false` | Open a new conversation (made the same way) for every turn, so consecutive turns share only the prefix — a job firing on a cadence (5c). |
| `pinned` | bool | `false` | Run in the pinned conversation (`activityConversationId()`) rather than a fresh unpinned one, so the briefing and pinned-only tools apply (5b). |
| `clientMode` | `"fake"` \| `"real"` | `"fake"` | `fake` replays `scriptedResponses`; `real` hits a provider. |
| `tier` | `ModelTier` | `"medium"` | Model tier the engine runs at (`easy`/`medium`/`hard`). |
| `latencyMs` | `{ "minMs", "maxMs" }` | none | Fake mode only. Simulates per-call model latency (random in range). Omit for instant (~0). |
| `scriptedResponses` | array | `[]` | Fake mode only. The model's replies, consumed in order. |
| `toggles` | `{ guards, hooks, sandbox }` | all `false` | **Advisory metadata only** today — see note below. |
| `seedFacts` | array of string | none | Facts written to a fresh in-memory fact store before turn 1, so a scenario that depends on the fact-store block appearing/disappearing is deterministic (5a; see `perf/suites/caching.json`). Applies unconditionally — fake lane or real, under `iris --perf run` or `--bench` — because the store is minted fresh per run and never touches `FactStoreManager.shared` or any on-disk home. |

`pinned`, `ledgerRuns` and `eventCard` give the run its own in-memory conversation store
(`ConversationStore.inMemory()`), never the environment's default, so ledger rows cannot reach a
real database.

### Scripted responses (fake mode)

Each entry is one model turn, mapped into the `GeminiResponse` the engine would
receive. Two kinds:

- **Text** — the model's final answer, ends the turn:
  ```json
  { "kind": "text", "text": "Both commands ran. Done." }
  ```
- **Tool calls** — the model asks to run one or more tools; the engine executes
  them and loops back for the next scripted response:
  ```json
  { "kind": "toolCalls", "calls": [
    { "name": "run_command", "args": { "command": "echo first" } }
  ] }
  ```

`args` is an arbitrary JSON object matching the tool's parameters (`run_command`
takes `command`; `read_file`/`write_file` take a `path`, etc.). Responses are
consumed in order across the whole run. If a run needs more responses than you
scripted, `FakeLLMClient` clamps and re-returns the **last** one — a stale reply is
the symptom of an under-scripted scenario. Count the model rounds a turn will drive
(one per tool-call round, plus the final text) and script exactly that many.

Tool approval is auto-granted in the harness (`AppState.autoApproveTools`), so
`run_command`/`read_file`/`write_file` don't block on an interactive prompt.

> **`toggles` caveat:** the three toggles are carried in the schema but are **not
> wired up** — per-run mutation of the global guard config raced with parallel
> tests, so guards/hooks are governed by `HeadlessMode` instead, scoped to the
> CLI entry point's task tree (`--bench`, fake-lane `--perf run`) rather than
> process-wide. Leaving them at `false` is correct; setting them `true` has no
> effect today.

## Adding a scenario

1. Create `scenarios/<name>.json`. Start from `scenarios/echo-latency.json`.
2. Set `name` and the `turns` you want to drive.
3. For a **fake** run, script one `scriptedResponses` entry per model round: a
   `toolCalls` entry for each tool-call round, then a final `text` entry. Add
   `latencyMs` if you want the primary-LLM time to model real generation latency
   instead of reporting ~0.
4. For a **real** run, set `"clientMode": "real"` (or pass `--real`) and drop
   `scriptedResponses`/`latencyMs` — a real scenario is just `turns` + `tier`.
5. Run it: `swift run iris --bench scenarios/<name>.json`.

To assert on a scenario in tests, build a `Scenario` in code (or `Scenario.load`
a fixture) and run it through `ScenarioRunner.run`, then inspect the returned
`ScenarioResult.turnProfiles` / `wallClockMs` — see
`Tests/irisTests/ProfilingHarnessTests.swift`.
