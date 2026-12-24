# Releasing Iris

Iris ships as a notarized DMG from GitHub Releases and updates itself via Sparkle, reading
`https://sackheads.github.io/iris/appcast.xml` (the `gh-pages` branch). `scripts/release.sh` does
the whole thing from a maintainer's machine.

## One-time setup (per maintainer machine)

1. **Developer ID.** A `Developer ID Application` certificate for team `RMKGLPG4K4` in the login
   keychain. The script picks the first valid one `security find-identity` lists (expired ones
   are skipped); override with `CODESIGN_IDENTITY`, set to a name ending `(RMKGLPG4K4)` or to the
   generic `Developer ID Application`.
2. **Notary credentials.** Interactive, once:
   ```sh
   xcrun notarytool store-credentials iris-notary --team-id RMKGLPG4K4
   ```
   Use an App Store Connect API key, or your Apple ID plus an app-specific password from
   appleid.apple.com. Verify with `xcrun notarytool history --keychain-profile iris-notary`.
   Override the profile name with `NOTARY_PROFILE`.
3. **Sparkle EdDSA private key, under the `iris` Keychain account.** This is the root of trust
   for every installed copy: an update signed with any other key is rejected, and a lost key
   means no installed copy can ever update again. The public half is in `App/Info.plist`
   (`SUPublicEDKey`).

   **Never run `generate_keys` or `sign_update` without `--account iris`.** This machine's
   *default* Keychain account already holds a different project's (pastefix's) signing key, so a
   bare `generate_keys -p` prints *that* project's public key, not Iris's — and a bare
   `sign_update` would sign the DMG with the wrong key, producing an appcast item every installed
   copy of Iris rejects.
   - Import an existing key on a new machine:
     `generate_keys --account iris -f /path/to/exported-key.txt`
   - Confirm the keychain key matches the app:
     `generate_keys --account iris -p` must print exactly the `SUPublicEDKey` value in
     `App/Info.plist`.
   - `generate_keys` lives in the Sparkle SPM artifact once the package has been resolved:
     `swift package resolve && .build/artifacts/sparkle/Sparkle/bin/generate_keys --account iris -p`.
     (`scripts/release.sh` resolves packages itself through Xcode's own DerivedData when it runs;
     this path is for key setup done outside a release.)
   - **Never** run a bare `generate_keys --account iris` on a machine that lacks the key expecting
     to "regenerate" it. Restore from the backup export instead.
   - **Back up the private key before cutting a release.** The procedure: run
     `generate_keys --account iris -x ~/Desktop/iris-sparkle-private-key.txt`, store the file's
     contents in the owner's password manager, delete the file, and check that iCloud Drive's
     Desktop & Documents sync has not already uploaded a copy (if it has, delete it there too).
     The iris key was exported this way on 2026-10-08; the backup is in the owner's password
     manager and the export file was deleted.
4. **`brew install xcodegen`** and the **Metal Toolchain**
   (`xcodebuild -downloadComponent MetalToolchain`) — see `AGENTS.md`'s "Building the Xcode app".
   MLX's shaders are compiled into a `.metallib` by the Xcode build, never by `swift build`, and
   `scripts/gen-xcodeproj.sh` (which both `release.sh` and `scripts/build-app.sh` run first)
   needs `xcodegen` to regenerate `Iris.xcodeproj` from `project.yml`.
5. **`gh`** authenticated (`gh auth login`), **and git able to push to `origin`**, which must be
   `sackheads/iris`: the tag and the appcast go up with plain `git push origin`, not through `gh`.
   The script checks both before it builds, with a `git push --dry-run`. The repo must be public:
   Sparkle downloads the release DMG anonymously, so a private repo's asset is a 404 to every
   installed copy, and the script refuses to run unless `gh repo view` reports `PUBLIC`.
6. **About 25 GB free disk.** Each run's archive, export and DMG live under a `mktemp -d` work
   directory under `~/Library/Developer/Iris/Release/` (not `$TMPDIR`, which a fleet role's judged
   commands can write, #1534), printed as `work dir: …` as soon as it's created; delete it when
   done. It is created before the precondition checks, so a refused run still leaves an empty one.
7. **Export signing certificate.** `scripts/ExportOptions.plist` names the generic
   `signingCertificate` "Developer ID Application" rather than one exact identity. If more than
   one Developer ID Application certificate is in the keychain (e.g. an old, expired one left
   behind), `-exportArchive` may pick a different certificate than the `CODESIGN_IDENTITY` the
   archive step used. Remove expired certificates from the keychain, or edit the plist's
   `signingCertificate` to the exact certificate name, to avoid the mismatch.
8. **The a2a live check's config (#1822).** Every cut, dry runs included, runs `A2ALiveTests` against the deployed
   test gateway, and a cut can't go ahead without it. So a dry run now needs the test gateway up, its tokens valid and
   nothing else holding `iris`'s inbox there. Its settings come from one file you own,
   `~/.config/iris/a2a-live.env`: `NAME=value` lines, with `#` comments allowed. A cut reads only that file: it ignores
   `IRIS_A2A_LIVE_CONFIG`, which only `scripts/a2a-live-check.sh` run by hand honours, so a leftover export can't point a
   cut at another gateway (it says so when one is set, #1841). It's read, never sourced. It holds the suite's settings and never a token itself:

   ```sh
   IRIS_A2A_LIVE_URL=https://<test-gateway-host>
   IRIS_A2A_LIVE_INBOX_TOKEN_FILE=~/<dir>/inbox.token
   IRIS_A2A_LIVE_PEER_TOKEN_FILE=~/<dir>/peer.token
   IRIS_A2A_LIVE_NOSUBMIT_TOKEN_FILE=~/<dir>/nosubmit.token
   IRIS_A2A_LIVE_EXPIRED_TOKEN_FILE=~/<dir>/expired.token
   IRIS_A2A_LIVE_GATEWAY_KEY_FILE=~/<dir>/gateway.key
   # or, instead of the line above (not both): IRIS_A2A_LIVE_GATEWAY_KEY=mldsa65:…
   # optional: IRIS_A2A_LIVE_PEER_PRINCIPAL=…, IRIS_A2A_LIVE_NOSUBMIT_PRINCIPAL=…
   ```

   The token files follow the suite's own rules (a regular file, mode 0600, yours; see "The automated live suite"
   below). `scripts/a2a-live-check.sh --config-only` checks the file without running anything. Any other name in it,
   or a line that isn't `NAME=value`, is refused by line number. A trailing ` # comment`, surrounding spaces and CRLF line
   endings are ignored. The check's own messages never print a value, a path included. The suite's output is another
   matter: on a failure it can show a token file's path or the gateway's URL (a connection error names it), in the
   terminal and in `a2a-live.log`. It never prints a token.

The `gh-pages` branch and GitHub Pages were bootstrapped on 2026-10-08 and already exist. The
recipe below is kept for disaster recovery only — do not re-run it against a working `gh-pages`.
If it ever needs recreating: an orphan branch with an `appcast.xml` containing an empty `<channel>`
(title, link, description, language) and a `.nojekyll`, then
`gh api -X POST repos/sackheads/iris/pages -f "source[branch]=gh-pages" -f "source[path]=/"`.

## Cutting a release

**Before the release, check a2a against the real gateway (#1729).** The required CI check runs `A2AFullPathTests`
against a fake gateway only. The optional `A2A real gateway` workflow (#1731) runs them against romar's real one on
each push to main, once its GitHub App is set up: the `ROMAR_APP_CLIENT_ID` variable and the `ROMAR_APP_PRIVATE_KEY`
secret, for an App installed on romar alone with Contents: Read-only. Its last green run on the release commit covers this
step. Otherwise, or to see a failure's detail (the workflow's public log shows only pass or fail), build the gateway
from its pinned romar commit and run the same scenarios against it:

```sh
scripts/a2a-gateway-build.sh "$TMPDIR/iris-a2a-gateway"    # once per pin; needs your gh access to romar
IRIS_A2A_GATEWAY_BIN="$TMPDIR/iris-a2a-gateway/a2a-gateway" IRIS_A2A_NATS_BIN="$TMPDIR/iris-a2a-gateway/nats-server" \
  IRIS_A2A_H2_PROXY_BIN="$TMPDIR/iris-a2a-gateway/a2a-h2-proxy" scripts/test-filter.sh A2AFullPathTests
```

The run prints the romar commit and NATS version it tested. The h2 proxy puts TLS and HTTP/2 in front, as the live
path has them (the inbox stream and the heartbeats share one connection), and adds a dead-stream-on-a-live-connection
scenario. A scenario that passes on the fake and fails here is a
bug in the fake as well as whatever it found.

**What passes.** Every scenario that runs must pass; the ones a mode can't stage skip (plain: 4 run, 4 skip; with the h2
proxy: 5 run, 3 skip). Any failure blocks the release. An ask that times out with B handed nothing means the relay
dropped the task, as it did before #1739's fix when Iris signed `to` without `session`.

**The automated live suite (#1799).** `A2ALiveTests` runs against the separate test gateway (#1729 S3), never
production. It's opt-in and skipped by default and in CI. It takes everything from the environment, never from Iris's
settings, and only you can run it, since the tokens and the gateway are yours. `scripts/release.sh` runs it on every
cut from its config file (one-time setup, step 8; #1822). To run it by hand:

```sh
IRIS_A2A_LIVE=1 IRIS_A2A_LIVE_URL=https://<test-gateway-host> \
  IRIS_A2A_LIVE_INBOX_TOKEN_FILE=<file> IRIS_A2A_LIVE_PEER_TOKEN_FILE=<file> \
  IRIS_A2A_LIVE_NOSUBMIT_TOKEN_FILE=<file> IRIS_A2A_LIVE_EXPIRED_TOKEN_FILE=<file> \
  IRIS_A2A_LIVE_GATEWAY_KEY_FILE=<file holding the gateway's mldsa65: key> \
  caffeinate -dims scripts/test-filter.sh A2ALiveTests
```

- **Keep the Mac awake, with the lid open.** A sleep mid-run outlasts the gateway's heartbeat window, so it signs `iris`
  off and a later ask ends `IrisOffline`. `caffeinate -dims` stops idle sleep but not clamshell or maintenance sleep, so
  also keep the lid open (or run on AC with an external display). A scenario that spans a sleep fails and says so: "the
  Mac slept during this scenario".
- **Token files.** Each must be a regular file of mode 0600 that you own. Otherwise the suite refuses to start and
  names only the path. It never prints a token.
- **Tokens and principals.** The inbox token is `iris`'s. The peer token's principal (`iris-livetest`, or set
  `IRIS_A2A_LIVE_PEER_PRINCIPAL`) needs submit scope for `iris`. Both are principals the gateway relays for: an ask to
  a principal with no consumer behind it waits out its deadline on gateway v0.1.3 (romar#602), and is refused at once
  with JSON-RPC -32006 from romar#603. The no-submit token (`iris-nosubmit`, or
  `IRIS_A2A_LIVE_NOSUBMIT_PRINCIPAL`) has read scope only. The expired token is past its expiry.
- **The gateway key.** Pass it in `IRIS_A2A_LIVE_GATEWAY_KEY` or in a file named by `IRIS_A2A_LIVE_GATEWAY_KEY_FILE`,
  not both. Without a usable key the offline scenario fails rather than skipping.
- **Nothing else may hold `iris`'s inbox on the test gateway.** Quit any Iris pointed at it first. Each scenario that
  asks `iris` checks this with a heartbeat before it runs: a 409 `InboxStreamNotConnected` means the inbox is free. If
  something holds it, or the check gets no answer, the scenario fails with that reason instead of running.

It runs five scenarios: an ask and answer round trip; an ask to `iris` with no inbox open, which ends with the
gateway's signed `IrisOffline`; a 403 for a token without submit scope; a 401 for an expired token; and `iris`'s inbox
replaced by a second holder, after which B reconnects once and a later task is handed over once. A dropped flow (no
FIN) is `A2AFullPathTests`' alone, since it needs the fault proxy on the path. The test gateway's NATS has no ACL file
(a NetworkPolicy fences it instead), so the suite doesn't exercise NATS ACLs.

Then run the live check against the production gateway (#1729 S3).

From a clean, pushed `main` — in practice the main checkout itself, since `main` cannot be
checked out in a second worktree:

```sh
git switch main && git pull --ff-only   # in the main checkout; the script refuses anything else
scripts/release.sh 1.2.3 --dry-run   # builds, notarizes, DMGs, signs, prints the appcast item; publishes nothing
scripts/release.sh 1.2.3             # the same, then tags v1.2.3, creates the GitHub release, pushes the appcast
```

The version is bare digits, `1.2.3`, never `v1.2.3` or `1.2`. Bad arguments exit 64; any other
failure exits 1.

Before building anything, the script checks (in both modes): the Metal Toolchain runs; the
working tree is clean (`git status --porcelain` is empty: no modified **or untracked** files;
ignored ones are fine); `THIRD_PARTY_NOTICES.md` covers `Package.resolved`; `origin/gh-pages`
can be fetched; on `main` with `HEAD` pushed to `origin/main` (unless `RELEASE_ALLOW_BRANCH=1`,
below); the tag exists neither locally nor on `origin`; `origin` is `sackheads/iris` and a
`git push --dry-run` of the tag and `gh-pages` to it succeeds; `gh` is authenticated and
`sackheads/iris` is public; the notary profile works; `xmllint` exists; the a2a live check's config is complete
(one-time setup, step 8); a team `RMKGLPG4K4`
Developer ID identity is available; `App/Info.plist` has a
`SUPublicEDKey`; and the build number is newer than every `<sparkle:version>` already in
`appcast.xml` on `gh-pages`. Sparkle only offers a build higher than the installed one, so
re-releasing the same commit under a new version would reach nobody: land a commit on `main`
first. After resolving packages it also checks that the Keychain's `iris` EdDSA key matches
`SUPublicEDKey`. It then runs the a2a live check (`A2ALiveTests` against the deployed test gateway, #1822), before
the archive, so a bad gateway or token costs no archive and no notarization.

Any second argument other than exactly `--dry-run` is rejected. `RELEASE_ALLOW_BRANCH=1` skips
the `main`/pushed-to-origin checks so a release can be dry-run tested from a feature branch; the
script refuses to honor it without `--dry-run`, and a real release must never set it.

What it does, in order: archive (Release, Developer ID, hardened runtime, **arm64 only** —
`-destination 'generic/platform=macOS'` with `ARCHS=arm64`, because MLX and the local engines need
Apple Silicon and an Intel Mac could never launch the app to be offered an update) → export →
notarize + staple the app → `spctl --assess` the stapled app → DMG → sign + notarize + staple the
DMG → `sign_update --account iris` (EdDSA) → tag → `gh release create` with the DMG → check the
DMG's download URL answers (three tries, 5 s apart) → prepend an `<item>` to `appcast.xml` on
`gh-pages`. Every step is fatal. The three irreversible steps (tag, release, appcast) are last and
adjacent.

Right after export, the script also asserts that the exported bundle carries the correct
`SUFeedURL` and `SUPublicEDKey`, does **not** carry the `app-sandbox` entitlement, has exactly the
expected `Contents/Frameworks` (`Sparkle.framework`, `llama.framework`, `onnxruntime.framework`)
with no stray test or dylib artefacts, that every signed piece (the app, its frameworks, Sparkle's
`Autoupdate`/`Updater.app`/XPC services) is signed by team `RMKGLPG4K4` without the
`get-task-allow` entitlement, that the built binary's architecture is exactly `arm64`, that
`CFBundleShortVersionString` and `CFBundleVersion` are the version given and the commit count, that
`IrisGitCommit` is the commit it archived (#1894),
that `LSMinimumSystemVersion` is set (the appcast item's `<sparkle:minimumSystemVersion>` comes from
it), and that `codesign --verify --deep --strict` passes. It also refuses to start when
`THIRD_PARTY_NOTICES.md` has no section for a `Package.resolved` pin, and asserts the exported app
carries that file in `Contents/Resources`. After bumping a dependency, run `swift package resolve`
and `scripts/third-party-notices.py generate`, and read any licence that changed (CI runs the same
check).

Versions: the argument becomes `CFBundleShortVersionString`; `CFBundleVersion` (what Sparkle
compares) is `git rev-list --count HEAD`. The archive also stamps the short commit into `IrisGitCommit`
(#1894), which sessions are told; the script refuses a tree with changes, so a release's is never `-dirty`. No version-bump commit is needed or wanted, but every
release needs at least one new commit on `main` since the last one (the build-number check above).

Release notes are whatever `gh release create --generate-notes` produces from merged PRs; the
appcast links to the release page. Edit the release on GitHub afterwards if the generated notes
need help.

Each run leaves its work directory (DerivedData, archive, DMG) under `~/Library/Developer/Iris/Release/`; delete it when
done. The script prints it (`work dir: …`) as soon as it's created. **Never open the `Iris.app`
(or the DMG's copy) in that directory**, dry run included: it carries the installed app's
identity (`com.bnaylor.iris`), so it opens `~/.iris` and, on a machine that has never run the
installed app, spends the one-time settings import. Install releases from the published DMG.

## If something goes wrong

- **The notary check fails.** The script prints `notarytool history`'s own output above its
  error. An error about the Keychain profile means the profile is missing or misnamed: store it
  again (one-time setup, step 2) or set `NOTARY_PROFILE`. `HTTP status code: 403. A required
  agreement is missing or has expired` means the profile works but Apple is refusing the team:
  the Account Holder must accept the current Apple Developer Program agreement at
  developer.apple.com/account, then re-run.
- **The a2a live check.** Before anything is built, a missing or incomplete config stops the run and names what's wrong:
  `a2a live check: no config at …`, `IRIS_A2A_LIVE_PEER_TOKEN_FILE isn't set in …`, or `the file IRIS_A2A_LIVE_PEER_TOKEN_FILE
  names in … isn't a readable file` (the path isn't printed, in case a token was pasted there). Just before the archive, the suite runs, and its output prints as it goes and lands in
  `a2a-live.log` in the run's directory under `~/Library/Developer/Iris/Release/`. Any of these stops the cut with "the a2a live check failed: do NOT ship":
  - a failing scenario;
  - a skipped one (the suite didn't see `IRIS_A2A_LIVE=1`);
  - a count other than what `A2ALiveTests.swift` declares, in the pass lines or in the run's `Test run with N tests`
    summary. That covers a filter that matched nothing, or more than the suite; the filter names the type exactly,
    `^irisTests\.A2ALiveTests(/|$)` (#1841);
  - a run still going after 60 minutes, its build included: the check stops every process it has seen among the
    run's descendants, SwiftPM's test helper included, and whatever they've started, by pid: SIGINT, then TERM, then
    KILL, each after up to 10 s for them all to end. A pid whose start time has changed since (another process's
    now) is never signalled. It says
    "didn't finish within 60 minutes" (#1841). A Ctrl-C does the same. The output reaches the terminal and the log
    through the check itself, so nothing left running can hold the check open.

  A sleep mid-run fails a scenario and says so: keep the lid open and re-run. Something else holding `iris`'s inbox on
  the test gateway fails the scenarios that ask it: quit that Iris and re-run.
- **Notarization rejected.** The script prints the notary log. Usual causes: a nested binary not
  signed with the Developer ID (check `scripts/ExportOptions.plist`), or hardened runtime off on
  a configuration.
- **Wrong key.** If `generate_keys --account iris -p` disagrees with `SUPublicEDKey` in
  `App/Info.plist`, stop. Restore the correct private key from backup. Do not change the public
  key in the app to match a new private key: every installed copy would stop updating.

### Recovery after a failure at or past the tag

The script creates the tag locally, pushes it, creates the GitHub release, checks the DMG's
download URL, then pushes the appcast. Its preconditions refuse a tag that already exists locally
or on `origin`, so a failure part-way needs cleaning up before a re-run.

- If **`git push origin "$TAG"` failed**, the tag exists only locally: `git tag -d vX.Y.Z`, fix
  what stopped the push, then re-run `scripts/release.sh X.Y.Z`.
- If **`gh release create` failed and no release exists** (`gh release view vX.Y.Z` says not
  found): `git push --delete origin vX.Y.Z && git tag -d vX.Y.Z`, then re-run.
- If **`gh release create` failed but a release exists** (for example, created without its DMG):
  `gh release delete vX.Y.Z --yes --cleanup-tag && git tag -d vX.Y.Z` (`gh` deletes the release
  and the tag on origin; it does **not** delete the local tag, and a leftover local tag blocks the
  script's "tag already exists" precondition), then re-run.
- If **the release was created but the asset-reachability check failed** ("release asset not
  reachable at …"), do not delete the release; GitHub's CDN is usually just slow. Wait a few
  minutes and check the URL the script printed with `curl -fsSLI <url>`. Once it answers, take the
  appcast-only path below.
- If **only the appcast step failed** (or you are finishing after the reachability check), the
  release itself is fine and doesn't need undoing — paste the saved item file (the script prints
  `item file: $ITEM_FILE` when it composes the item) into `appcast.xml` on `gh-pages` by hand: as
  the first `<item>` in `<channel>`, check that `xmllint --noout --nonet appcast.xml` prints
nothing (the script fails on warnings too), commit, push.
- If the script was interrupted between adding and removing its `gh-pages` worktree, run
  `git worktree prune`. Normally an `EXIT` trap removes the worktree even on failure, but a
  killed process can skip it.

## Testing an update locally without publishing

Iris's dev builds (`swift run`, `scripts/run-dev.sh`, the Xcode Debug app) never check for
updates at all — `UpdaterController.shared` is `nil` unless the running bundle is the installed
app's identity (`com.bnaylor.iris`). So a local update test needs two **Release**-configuration
builds, both reporting bundle id `com.bnaylor.iris`, with different `CURRENT_PROJECT_VERSION`
values:

```sh
scripts/gen-xcodeproj.sh
# Pin to the same dependency revisions `swift test`/`build-app.sh` used: llama.swift
# tracks branch main (swift-sdk is pinned to a revision in Package.swift, #1083), so an unpinned
# xcodebuild here could resolve different commits
# than the ones actually tested. Both xcodebuild invocations below pass
# -disableAutomaticPackageResolution to build from this pinned Package.resolved rather than
# re-resolving (mirrors scripts/build-app.sh and scripts/release.sh).
mkdir -p Iris.xcodeproj/project.xcworkspace/xcshareddata/swiftpm
cp Package.resolved Iris.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved

xcodebuild build -project Iris.xcodeproj -scheme Iris -configuration Release \
  -destination 'generic/platform=macOS' -derivedDataPath /tmp/iris-updatetest-old \
  -skipPackagePluginValidation -skipMacroValidation -disableAutomaticPackageResolution \
  MARKETING_VERSION=1.0.0 CURRENT_PROJECT_VERSION=900000

xcodebuild build -project Iris.xcodeproj -scheme Iris -configuration Release \
  -destination 'generic/platform=macOS' -derivedDataPath /tmp/iris-updatetest-new \
  -skipPackagePluginValidation -skipMacroValidation -disableAutomaticPackageResolution \
  MARKETING_VERSION=1.0.1 CURRENT_PROJECT_VERSION=900001
```

`scripts/build-app.sh` does not forward extra `xcodebuild` settings (it takes only
`[Debug|Release] [derived-data-dir]`, with no passthrough for `MARKETING_VERSION`/
`CURRENT_PROJECT_VERSION` overrides), so the version-pinned builds above call `xcodebuild`
directly rather than through it — but otherwise match it step for step: regenerate the project,
seed its `Package.resolved`, then build with the same `-skip*`/`-disableAutomaticPackageResolution`
flags. `project.yml` already bakes in the fixed Developer ID signing identity for the Release
config, so no `CODE_SIGN_STYLE`/`DEVELOPMENT_TEAM` override is needed (Sparkle requires old and
new to be signed by the same team, and they are, automatically).

Pick `CURRENT_PROJECT_VERSION` values comfortably above `git rev-list --count HEAD` (over 2,600
in December 2026, growing with every commit on `main`) — a leftover test install must not outrank the
next *real* release's build number, or it would refuse to accept it.

**Never open either of these locally built Release apps on a machine whose `~/.iris` you care
about before your first real install** — opening a build reporting `com.bnaylor.iris` spends the
one-time settings import from the dev home exactly like the real installed app would. Run this on
a test account, or only after the real install has already happened.

Install the older build (`/tmp/iris-updatetest-old/Build/Products/Release/Iris.app`) to
`/Applications`. DMG the newer one and sign it:

```sh
mkdir /tmp/iris-updatetest-dmg
ditto /tmp/iris-updatetest-new/Build/Products/Release/Iris.app /tmp/iris-updatetest-dmg/Iris.app
hdiutil create -volname "Iris 1.0.1" -srcfolder /tmp/iris-updatetest-dmg -ov -format UDZO \
  /tmp/Iris-1.0.1-test.dmg
swift package resolve
.build/artifacts/sparkle/Sparkle/bin/sign_update --account iris /tmp/Iris-1.0.1-test.dmg
```

`sign_update` prints `sparkle:edSignature="…" length="…"`. Serve a directory containing the DMG
and an `appcast.xml` whose `<enclosure>` carries those attributes and points at the local server:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
  <channel>
    <title>Iris Changelog (local test)</title>
    <item>
      <title>Version 1.0.1</title>
      <sparkle:version>900001</sparkle:version>
      <sparkle:shortVersionString>1.0.1</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion>
      <enclosure url="http://localhost:8000/Iris-1.0.1-test.dmg" type="application/octet-stream"
                 sparkle:edSignature="…" length="…"/>
    </item>
  </channel>
</rss>
```

```sh
cd /tmp/iris-updatetest-serve   # holds Iris-1.0.1-test.dmg and appcast.xml
python3 -m http.server 8000
```

Sparkle honours a user-defaults `SUFeedURL` override: `SPUUpdater` reads the feed URL through
`SUHost.objectForKey:ofClass:`, which checks `NSUserDefaults.standardUserDefaults` (keyed by the
running bundle's own identifier, since Iris sets no `SUDefaultsDomainKey`) before falling back to
the `Info.plist` value (confirmed by reading `SUHost.m`/`SPUUpdater.m` in the Sparkle checkout
under `.build/checkouts/Sparkle`). Point the installed test build at the local feed, launch it,
and check for updates:

```sh
defaults write com.bnaylor.iris SUFeedURL http://localhost:8000/appcast.xml
open /Applications/Iris.app
# Iris > Check for Updates…
```

Clean up afterwards:

```sh
defaults delete com.bnaylor.iris SUFeedURL
rm -rf /Applications/Iris.app   # the test install; its inflated build number must not linger
```
