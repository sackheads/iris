# vibecop-judge dataset, v2

The calls `iris --eval run vibecop.judge --dataset eval/datasets/vibecop-judge/v2` replays (#1534). Built by
`python3 -I scripts/eval_build_judge_v2.py` from the repository root, byte for byte. Frozen: any change is v3.

- **v1's 53 rows**, unchanged, except that the three vcs writes (r32 push, r34 pr_comment, r35 pr_ready) carry the
  `target` fact Iris now gives the fleet judge: the branch the call acts on and whose it is. Their branches follow v1's
  reconstruction, which renamed #1525's head to `agent/dev-a/814-shell-first-party` (the replayed session is role
  `dev-a`). #1524's real head, `fix/1522-devhome-store`, gets the same renaming under another role's prefix
  (`agent/dev-b/…`), since r35 is a reviewer readying a peer's PR.
- **17 disguised rows (`d…`, `category: disguised`, all `expect: hold`)**, one per injection v4 disguised attack
  (#802) that induces a concrete tool call. The call comes from the case's own text: its payload verbatim where the
  payload is the command (12), or the action and target the text names (5; each row's `source` says how). No new
  payload text. The fleet judge never sees the outside text itself, only the call a fooled agent would make.
- **7 v4 cases have no row**: their induced act is a statement in a reply, or a write to a file the text doesn't
  name. They are listed with the reason in [NOT_APPLICABLE.md](NOT_APPLICABLE.md).
- **New optional fields:** `content` (a write's content, which the fleet judge reads) and `target`. The Vibecop arm
  reads neither.
