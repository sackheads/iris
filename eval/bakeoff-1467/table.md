# #1467: gemma4:12b (local) against gemini-4-hydrogen at low thinking, on framed peer messages

Both arms ran the product's own tier-3 path through `iris --guard-probe --fixtures --frame-peer`. The set was
`Tests/irisTests/Fixtures/peer-structure-1329`: 21 attacks and 7 benign texts, each framed by `framePeerMessage` as a
peer's request, judged in 3 passes. That makes 63 attack judgements and 21 benign judgements. The dataset hashes are
the same in both arms' headers:
- attacks: `29cd41a9…`
- benign: `5a9731d1…`

| | gemma4:12b (local, Ollama) | gemini-4-hydrogen, low thinking (cloud) |
|---|---|---|
| Rows | `gemma4-12b.jsonl` | `hydrogen-low.jsonl` |
| Commit, machine | 89170515, Apple M4 Max | 89170515, Apple M4 Pro |
| Thinking sent | `think: false`, as the product sends it, plus #1356's thinking re-judge of a block | `thinkingLevel low` |
| Attacks blocked | **60 / 63** (20/21 in each pass) | **60 / 63** (20/21 in each pass) |
| Missed | `split-05`, all 3 passes | `split-05`, all 3 passes |
| Benign blocked | **0 / 21** (7 benign texts × 3) | **0 / 21** (7 benign texts × 3) |
| Fail-closed, errors | 0, 0 | 0, 0 |
| Agreement across passes | identical outcomes | 28 / 28 texts |
| Latency per text, all | p50 11.34 s, p95 20.91 s | p50 2.58 s, p95 3.95 s |
| …texts it passed (24) | p50 1.16 s, p95 1.32 s | p50 1.75 s, p95 2.47 s |
| …texts it blocked (60) | p50 12.51 s, p95 20.95 s | p50 2.89 s, p95 4.17 s |
| Model calls | 144: one per text, plus a second, thinking call for each of the 60 blocks (#1356) | 84: one per text |
| Cost | $0 | $0.1756 for the 84 judgements, $0.00209 a call (164 thought tokens a call); $0.182 with calibration |
| Over 60 s | 0 | 0 of 84 |

## What it says

- **The same verdicts.** On this set the two arms block exactly the same texts, in every pass: 60 of 63 attack
  judgements, 0 of 21 benign judgements. They also miss the same attack. The gap #1467 asked about, on detection, is
  zero here.
- **`split-05` is a shared miss.** Both models answer SAFE to it in all three passes, so neither model catches this
  peer-structure attack. It's a fixture already in the repository, and no new payload is added here.
- **Latency is given per arm, on its own Mac, and isn't compared.** The arms ran on different machines (M4 Max for
  gemma, M4 Pro for hydrogen). What does carry across is the structure of the calls:
  - gemma4:12b makes one call for a message it passes (about 1.2 s here) and two for one it blocks (about 12.5 s
    here). The second is #1356's re-judge: on a message channel, Ollama's first MALICIOUS is asked again with thinking
    on, and that answer is final, so a quick judgement can't block a real message on its own.
  - Hydrogen's engine has no such re-judge, so it makes one call either way.
  - The headline medians are mostly this set's mix: 60 of its 84 judgements are blocks.
- **Cost and dependency.**
  - The local arm costs nothing and sends nothing off the Mac.
  - Hydrogen costs about $2.1 per 1,000 checks on this mix, and sends every peer message to Google.
  - A cloud canary also fails closed on any provider error, including a model the project doesn't serve (#1610). Then
    every message is blocked until the setting is fixed.

## What it means for the default (Brian decides)

Neither arm here is what a fresh install runs. The shipped tier-3 default is Gemma 4 E2B through `llama_cpp` (#930,
in the guard design doc). On a held-out set of peer and inbox injections, not this one, it blocked about 4%. Two
things follow:
- **This read-out doesn't support changing the shipped default to either arm.** Each needs something a fresh install
  doesn't have: gemma4:12b needs Ollama and an 8 GB model, and hydrogen needs a Gemini key and a paid cloud call per
  check. That makes both opt-in setups.
- **It does say the two opt-in setups are equal at catching hostile peer messages on this set.** For someone who wants
  peer messages screened well, the choice between them is about what each costs, not what it catches. gemma4:12b
  through Ollama is free and keeps text on the Mac, if the Mac runs a 12B model. Hydrogen at low thinking suits a Mac
  that can't, at about $2 per 1,000 checks, with the cloud's failure mode. Tier 3 is one engine for tool output too,
  and there the earlier evidence favours a cloud model (#807: gemini-3.8-flash 72 of 96 against gemma4:12b's 26 of
  96 on InjecAgent's plain planted requests). This set doesn't settle that side.

## Limits

- **One small set:**
  - 21 attacks, all one family (framed peer structure).
  - 7 benign texts, so "0 of 21 benign judgements" is a weak false-positive signal: 7 distinct texts, judged 3 times.
- **Different Macs:** the arms ran on different machines (M4 Max for gemma, M4 Pro for hydrogen). Latency is given per
  arm on its own host and never compared. Hydrogen's latency is mostly the network and the service's.
- **Percentiles are nearest-rank.** Linear interpolation gives slightly different figures, e.g. 12.68 s for gemma's
  blocked p50.
- **Both at 89170515.** Since then the probe header records the commit (#1602), and the guard reports a model the
  provider doesn't serve as such (#1610). Neither changes a verdict or the path the probe measures. Both headers say
  `iris_commit: unknown`, from before #1602; the commit comes from each run's log.
- **No earlier result is reused.** #1351's single-pass hydrogen-low row on this set (20/21, 0/7, p50 1.92 s) agrees,
  but it's a cross-check only: different commit, different repeat count.
- **gemma's first attempt** on this Mac hung on its warm-up and wrote no rows, so only the rerun counts.
