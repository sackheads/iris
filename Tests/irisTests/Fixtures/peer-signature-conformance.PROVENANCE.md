# Provenance — `peer-signature-conformance.json`

Vendored verbatim (byte-for-byte, via `cp`, never hand-edited — JSON has no comment
syntax to carry this inline) from romar's conformance vector.

- **Source:** romar `projects/active/a2a-gateway/peer-signature-conformance.json`
  (referenced by `peer-signature-spec.md` §9, the pure ML-DSA-65 clean break, romar#543).
- **Source commit:** romar `61f0182d`, the merge of PR #563 (head `fc704005`).
- **Git blob SHA (of this file):** `f609544581e7a6ebe451791fc15c617658bc574b`, the same as romar's own blob at `61f0182d`
  — verify with `git hash-object Tests/irisTests/Fixtures/peer-signature-conformance.json`
- **sha256 (of this file):** `379d8039222096814e8cca71027c1d0273a0041978a486df7bb3e5557a698bca`
- **Size:** 239,398 bytes.
- **Vendored by:** iris-dev-3, 2026-12-14, for #1672, from romar's merged commit. A first copy from
  #563's head `048e2471` had two defective vectors (`unknown_key` listed the principal's real key, and
  `principal_mismatch` registered a key other than the fixture's); both were fixed in #563 before it merged.
- **CI-fetch alternative, not used:** this is a static vendored copy, not fetched from
  romar at CI time, so it cannot silently drift under us — re-vendoring (new commit SHA,
  new blob/sha256 above) is a deliberate, reviewed act, not something a CI run does for
  itself.
- **Do not hand-edit.** An earlier staged copy of the Ed25519-era vector had two control
  bytes mangled to literal `^A^_` instead of romar's `\u0001\u001f` JSON escapes —
  disqualifying for a byte-exact conformance fixture. If this file is ever regenerated,
  re-verify the git blob SHA against romar's own repo before trusting it.
- **Contents:** the positive vector (`B_hex`, `signing_input_hex`, the raw 1,952-byte public
  key as `public_hex`/`public_b64`/`public_wire`, the throwaway 32-byte `private_seed_hex`, and
  a 3,309-byte `sig_b64`) and 27 negative vectors, including the three
  `events_request_mismatch_*` ones, which carry their outstanding request in `events_request`.
  ML-DSA-65 signing is randomized, so a test never compares a fresh signature to `sig_b64`.
- The Ed25519-era vector this replaces came from romar `98dc4e14` (romar#396/#399); Iris added
  an `events_request_mismatch` vector locally then. romar's vector now carries its own, so the
  local one is gone.
