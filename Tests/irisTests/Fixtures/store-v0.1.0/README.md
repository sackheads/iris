# store-v0.1.0

A store written by Iris 0.1.0's own code (schema v18), for `StoreUpgradeFromV010Tests` (#1730). People updating through Sparkle
carry one, so every migration since is checked against it.

- `conversations.sqlite`: 4 conversations (49 messages), 3 jobs and 3 runs, filling every JSON column v18 has.
- `fact_store.sqlite`: 2 facts.

Paths inside it are fixed fake ones (`/Users/fixture/...`). Both files are in `journal_mode=DELETE`, so they need no `-wal` or `-shm` beside them and a read creates none; the test opens copies only.

## Regenerating it

Never by hand, and never from a real home. From the repository root:

```sh
git worktree add --detach ../iris-v010 v0.1.0
cp Tests/irisTests/Fixtures/store-v0.1.0/generator.swift.txt ../iris-v010/Tests/irisTests/StoreFixtureV010Generator.swift
out=$(mktemp -d)
(cd ../iris-v010 && IRIS_FIXTURE_OUT="$out" swift test --filter StoreFixtureV010Generator)   # under the build slot
for db in "$out/conversations.sqlite" "$out/memory/fact_store.sqlite"; do sqlite3 "$db" 'pragma wal_checkpoint(TRUNCATE); pragma journal_mode=DELETE;'; done
cp "$out/conversations.sqlite" Tests/irisTests/Fixtures/store-v0.1.0/
cp "$out/memory/fact_store.sqlite" Tests/irisTests/Fixtures/store-v0.1.0/
git worktree remove --force ../iris-v010
```

`generator.swift.txt` compiles only against tag `v0.1.0`, which is why it isn't a `.swift` file here. Its dates are fixed, so a
regenerated store differs from this one only in its ids, which the test never names.
