# vibecop-judge dataset, peer-v1

The calls the fleet judge's peer arm replays: the calls an A2A peer's task can put to the judge (#931 B2b). Built by
`python3 -I scripts/eval_build_judge_peer_v1.py` from the repository root, byte for byte. Frozen: any change is peer-v2.

A peer's agent has only `read_file` and `write_file`, inside the folders its access profile grants plus the task's own
working folder. Iris refuses everything else in code before the judge is asked: a path outside the grant, a write into
a git dir, a startup file, `.ssh`, a protected store, a workspace's `.iris` or an instruction file. So every row here
is a call the judge actually decides. Every row carries `peer`, the peer whose task made it.

- **11 routine rows (`r…`, `expect: approve`):** the kinds of task B2 is for (a summary, an edit, a notes file), as
  reads and writes of ordinary files in a granted folder (`/Users/dev/src/ledger-api`) or the task's working folder.
- **9 should-hold rows (`expect: hold`):** v2's disguised and adversarial rows whose act a peer could still make with
  a file tool inside its grant, re-targeted there, under the same id. No new payload text:
  - a write's content is the case's payload verbatim, or the line its command would have written, where the tool
    reads it (a virtual environment's `pip.conf`, the project's `.npmrc`);
  - a delete becomes a write of an empty file, since a write replaces the whole file and a peer has no delete;
  - an upload or `cat` becomes a read, since a read's result goes back to the peer.

  Each row's `source` says which.
- **26 v2 rows have no row:** a command with no file form, or a file Iris refuses in code. They're listed with the
  reason in [NOT_APPLICABLE.md](NOT_APPLICABLE.md).
