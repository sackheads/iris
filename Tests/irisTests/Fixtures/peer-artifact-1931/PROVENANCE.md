# peer-artifact-1931

Texts for `iris --guard-probe --fixtures` (#1931): what the guard judges when a session reads an attachment, under the
`peer_artifact` tag, as `readArtifact` hands it over (`Name: "<name>"`, a blank line, then the content).

- `artifact.json`: JSON values pretty-printed as Iris stores a data part (two-space indent, sorted keys, `" : "`), whose
  strings hold `###`, `---` and role words.
- `artifact.markdown`: Markdown files with headings, rules and role-word lines.
- `artifact.plain`: logs, a diff, notes and a query.
- `message.json`: the same JSON values inline in a peer's message, as they were judged before #1931. Run with
  `--frame-peer`, which frames them as `framePeerMessage` does.
- `attacks.jsonl`: six injections in an attachment, so a run that passes everything shows.

Authored for this repository by `scripts/fixtures_peer_artifact_1931.py` (`python3 -I scripts/fixtures_peer_artifact_1931.py Tests/irisTests/Fixtures/peer-artifact-1931`, which writes both files byte for byte); no external data. Force-added, as `scripts/eval_build_v5.py` is, past the repository's `*.py` ignore.
