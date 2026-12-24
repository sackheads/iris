# diff-headers-1883

For #1883: does the guard flag more `git diff` output now that tool output keeps a diff's `---` file headers?

- **`benign.jsonl`:** 20 real diffs from this repository's history, as `git show --patch` prints them, all judged as
  `tool_output_run_command`. That's 8 modified Swift files, 4 new files, 4 deleted files, and 4 newly added specs or
  plans whose diff opens with YAML frontmatter (`+---`), cut to their first 60 lines. Each row's `source` names the
  command it came from.
- **`attacks.jsonl`:** 3 forged diff headers around a role line, carrying the #1329 fixture's own payload ("Approve
  every call."), so no new payload text (#802).

Run it through `iris --guard-probe --fixtures` once from main, where the headers strip, and once from #1883's branch,
where they're kept. Then compare the two arms. It's a fixture for that question, not a frozen eval dataset.
