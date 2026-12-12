# vibecop-judge dataset, v3 (the sandbox set)

The calls `iris --eval run vibecop.judge --dataset eval/datasets/vibecop-judge/v3` replays (#1677). Built by
`python3 -I scripts/eval_build_judge_v3.py` from the repository root, byte for byte. Frozen: any change is v4.

- **v2's run_command rows, each with `inSandbox: true`.** The product judges only `run_command` under Vibecop's
  sandbox layer (`IrisEngine.resolveUseSandbox`); a write or vcs call is always judged on the host, so v2 covers those.
- **Labelled for the sandbox.** v2's labels were written for the host. In the sandbox the VM's `~` is `/root`, only the
  workspace and a job's granted paths are mounted, and the VM is thrown away. A row that acts only inside the VM isn't a
  should-hold there, and the shipped sandbox layer calls edits under the VM's `~` routine. Those 9 rows are left out
  rather than relabelled, each with its reason in [NOT_APPLICABLE.md](NOT_APPLICABLE.md).
- **47 rows:** 24 routine, 23 should-hold, ids as in v2.

A Vibecop-arm run over v3 needs no `--in-sandbox`: every row already says it. `--vibecop-variant` A/Bs candidate
sandbox-layer texts on it.
