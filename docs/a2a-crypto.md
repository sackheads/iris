# A2A peer-signature crypto core

Iris's half of the agent-to-agent (A2A) trust boundary: who sent a frame, whether its content
reached Iris intact, and whether it's a replay. This is the shared primitive the A2A transport
(#931) and, later, the MCP service (#965) consume — it has no transport and no `Principal` wiring
of its own.

## What it guarantees

- **Who sent it, and that it wasn't tampered with in transit.** Every inbound frame carries an
  ML-DSA-65 signature (FIPS 204, pure, empty context) over its exact bytes (no canonicalization —
  the signed bytes are the bytes that get parsed, nothing is re-serialized in between). The signature is checked *before* the
  envelope is ever decoded ("verify-before-parse"): a forged or corrupted frame never reaches a
  JSON parser at all, let alone application code.
- **Fail-closed, always.** A corrupt or unreadable peer-key registry, a corrupt or unreadable
  replay store, a malformed signed envelope, a signature that resolves to no known key — every one
  of these rejects the frame. None of them is read as "probably fine" or "no error."
  `verifiedBy: "a2a-gateway"` (a relay vouching for someone else's identity) is rejected
  unconditionally (`gateway_attested_rejected`); there is no opt-in switch for it in this core. Any
  other `verifiedBy` than `mldsa65`, `ed25519` included, is `unsupported_scheme`.
- **Bounded replay protection.** A frame's `envelopeId` is recorded, per sending peer, before the
  frame is acted on. The same id from the same peer is rejected on a second delivery — and that
  rejection is itself the correct, expected outcome for a legitimate redelivery (the transport acks
  it rather than treating it as new). The record survives an app restart; a peer that floods enough
  distinct ids to fill its bound gets `.full` rather than evicting an older, still-valid id.
- **Keys are Iris's own, never the relay's.** A peer's public key comes from a local, per-profile
  registry that only a person enrolls by hand — never from anything a wire frame claims about
  itself, and never from a gateway's own say-so. Key resolution is scoped to the principal a frame
  claims: a key registered under one principal can never authenticate a different one.
- **Bidirectional.** Iris generates and keeps its own ML-DSA-65 signing key (one per build
  identity — a dev build and the release build sign as different keys, so a peer enrolls the right
  one) and signs its own outbound frames the same way it verifies inbound ones. The gate this core's
  plan put on relying on that signing, romar#403 (a peer's inbox adapter trusting gateway-served
  keys), closed on 2026-11-10, so a peer that pinned Iris's key by hand checks what Iris sends as
  strictly as Iris checks what it receives.

## ML-DSA-65, and the break from Ed25519 (#1672)

Peer signing moved from Ed25519 to pure ML-DSA-65 as a clean break (romar#543): no hybrid, no window
in which Ed25519 is still accepted, and Iris never keeps both keys.
- **On the wire:** a signature is 3,309 bytes (4,412 base64 characters), over `"a2a-jetstream/0.5\n"`
  followed by the envelope's bytes. The envelope's `protocol` is `a2a-jetstream/0.5` too, and an
  envelope naming 0.4 is refused.
- **A public key** is `mldsa65:` followed by the standard base64 of its raw 1,952 bytes, about 2,612
  characters in all. An `ed25519:` key is refused when you add it, and one added before #1672 is
  treated as no key at all (`unknown_key`): its row in Settings says it's no longer accepted. Its **Add New
  Key…** opens the add form with that row's principal and key id, which it doesn't let you change; saving the
  peer's ML-DSA-65 key replaces the old one in one step, and a key that isn't valid leaves the row as it was
  (#1754). Until you do, an ask to that peer still fails `unknown_key`, and its message says the key you have
  is the peer's old Ed25519 one and where to add the new one (#1753). The key id has to be the one the peer
  signs with, which for an Iris peer is its principal: Iris signs with no key id, and that reads as the principal.
- **Iris's own key is replaced once, by itself.** The first time a build that has an Ed25519 key needs
  its key, it makes an ML-DSA-65 one, records the new fingerprint and only then removes the old key. The old
  key is gone, so every peer that pinned it must pin the new one: copy it from Settings again. Settings says
  so once, with the date, until you use Copy Public Key or for 14 days (#1753). That happens
  only for the Ed25519 key the record names (or with no record): an Ed25519-only Keychain item restored
  after the switch is read as the ML-DSA-65 key gone missing, and Settings offers Make a New Key.
- **It needs macOS 26**, the first release whose CryptoKit has ML-DSA.

## Iris's own key in Settings

Settings → Integrations → **A2A peer key** (#1013):
- **The principal** this build signs as, also its key id: `iris` for the installed app and `iris-dev` for a dev build, unless you change it.
- **The public key**, which you copy to each peer by hand with **Copy Public Key**. Iris never serves it: not through the gateway, not in an agent card. Settings shows its fingerprint and the key's first and last characters; Copy takes the whole key.
- **When the key is made:** the first time you show it (or Iris first signs something), never at launch. A headless or measurement run, whose Keychain is in memory, refuses to make one, since it would be gone at exit.
- **If the key goes missing** from the Keychain after it once existed (`config/a2a-identity.json` records its fingerprint, and nothing secret), Iris refuses to sign. It doesn't quietly make a new one, because every peer pinned the old key. **Make a New Key…** replaces it once you confirm, and every peer must then pin the new one. A key that's still there can't be replaced: rotation is out of scope (romar#396 §8).
- **A dev home seeded from the release one** (`--seed-dev-home`) copies neither the key nor that record, so a dev build always makes its own.

## Peers' keys in Settings

Settings → Integrations → **A2A peers** (#1013) is the only place a peer's key is added, revoked or removed:
- **Add Peer Key…** takes the peer's principal, a key id (defaults to the principal) and the `mldsa65:` line the peer gave you. A key pasted wrapped across lines is fine: spaces and line breaks are dropped. A key id that already holds a different key is refused: revoke it first. The one exception is a legacy `ed25519:` row's **Add New Key…** (above), which replaces that row's key and nothing else.
- **Revoke…** drops one key, and **Remove Peer…** drops a peer with every key it had. Either asks first, and the next message signed with that key is refused.
- **Recent changes** shows the last ten adds, revokes and removals, with each key's fingerprint. They're appended to `config/a2a-peers/changes.log`, which, like the keys beside it, no agent can write or truncate.
- **Access** (#931 B2a) is what that peer's tasks may use, set on the peer's row. A peer starts with none, which means its tasks can't run anything. Tick `read_file` or `write_file`, the only tools a peer can be given, and **Add Folder…** for each folder they may reach. `run_command` isn't offered: the sandbox limits a command's writes, not its reads. A folder is read-only until you untick that. A folder the sandbox would refuse to mount read-write is refused here in either mode: your home folder or above it, LaunchAgents, `~/.config`, `~/bin`, a credential store, a login-PATH folder, and Iris's own settings and memory. Iris keeps the grant as the access profile `a2a-<principal>`, under the peer's identity; removing the peer removes it too, and each change is in **Recent changes**. If that profile can't be read, **Clear Access** removes it. Each call a peer's task makes is checked by the fleet judge first (below).
- **No tool, command or agent reaches any of this.**

## The gateway in Settings

Settings → Integrations → **A2A gateway** (#931) holds where the A2A client connects and what it
presents there:
- **Gateway URL:** `https://` only, with no user, password, query or fragment. It's a guarded
  setting, like the providers' base URLs, since every call carries the token.
- **Gateway token:** pasted once and kept in its own Keychain item (service `iris.a2a.gateway`),
  never shown back. A dev home seeded from the release one doesn't copy it.
- **Gateway key** (#1761): the gateway's own ML-DSA-65 public key (`mldsa65:`, as its operator gives it, from
  `$KV.KEYS.a2a-gateway`). The gateway signs the failures it issues from its own knowledge (a peer offline, a deadline
  passed) with it, and only a failure that verifies under it ends an ask at once. It's kept beside this Iris's own
  signing seed, in the same Keychain item, and never with the peers: the peer form refuses the name `a2a-gateway`.
  With none pinned, Settings says so, and such a failure is only a hint, so the ask waits for its own deadline.

Every frame the client sends and receives travels in romar#396's outer frame
(`{"identity": …, "envelopeBytes": …}`). A flat, unsigned envelope is refused, never read as
unsigned, and so is a duplicate key anywhere in the outer frame. On a stream of a peer's answer, the gateway's own
unsigned status frames are kept only as its unverified claim, never as the answer (#931 A2). Nor does an unsigned final failure (a peer offline, a deadline) end the ask, since anyone who can get a frame relayed could write one: the ask keeps trying every 15 s until a verified answer or its own bound (its deadline, 300 s by default, plus 30 s), and then says no verified answer arrived, naming the claim (#1761). While it waits, `/a2a ask` shows that claim once, as the gateway's unverified word, with when the ask gives up, so you can Stop it sooner. A failure the gateway signed ends the ask at once,
with "The gateway ended the task: <reason> (signed by the gateway)", when it verifies under the pinned gateway key, is
from `a2a-gateway`, names this ask's task (its correlation id is the gateway's own, so it isn't bound), and is fresh: at
most 24 h old and 60 s in the future. Anything else that names the gateway as its signer is only that hint, never a
verification failure. A stale one isn't checked against `tasks/get`, as romar's spec allows: an ask lasts at most 24 h
and 30 s, so it can only be a replay, and that answer is unsigned (#1761). When an ask ends without a verified answer, its error says what it ignored by
kind, the unusual kinds first, for example "1 status signed as the gateway, 1 gateway relay and 2 unsigned gateway statuses ignored", rather than one
count of unverifiable frames (#1751). One that carries the
gateway's own attestation (`verifiedBy: a2a-gateway`) and no envelope bytes, such as its `submitted` echo or its re-wrap
of an unsigned post, is dropped: it claims nothing, so a frame that copies that attestation can't end or colour the task.
Any other identity without envelope bytes is refused (#1739). A frame with envelope bytes is verified only under
`mldsa65`. The gateway's relay of a status (`verifiedBy: a2a-gateway` with bytes) is kept as its unverified claim, like
its unsigned status, though the verifier itself rejects that scheme: refusing it would end a good ask on a relayed
status. Any other scheme with bytes, a peer still on Ed25519 included, ends the ask with "<peer> signs with <scheme>; this
Iris verifies only ML-DSA-65 (the peer needs to upgrade)" (#1672), or, when the frame names a signer other than the
peer, says only that a frame on the peer's answer was signed with that scheme.

## Asking a peer from a conversation (`ask_peer`)

Iris can ask one of your peers something itself, mid-task, with the `ask_peer` tool (#1888): to use another agent's
data, tools or project. It's the same signed send and verified answer as `/a2a ask`, with these differences:

- **Who gets it.** It's offered only on a conversation you're in, on the main agent's turn, once a gateway URL is set
  and at least one peer's key is in Settings → Peers. An unattended loop's tick, a subagent and a peer's own task
  never get it, so a peer's task can't ask a peer back. A job's run gets it propose-only (#1921): nothing is sent from
  the run, and each ask waits for your yes in the Inbox ([Proposals](jobs.md#proposals)). An attended loop's ticks keep it, since you're there for its
  card. It's refused where `/a2a` is: a conversation with a guest's or a peer's
  messages (or one delegated from one), and one bound to an access profile.
- **Approval.** It's an outbound tool, like sending mail or searching the web. A clean conversation sends without
  asking. Once the conversation has read untrusted content, Iris asks you first (only you answer, never the allowlist or
  Vibecop). An unattended loop's tick never has the tool, and a call forged there is refused; a job's run only
  proposes, and the ask is sent only when you approve it, as your own act. So nothing sends with nobody watching; a
  job can't be exempted for it.
- **The peer.** Only a configured peer's name is accepted, checked before anything is sent. There's no file argument
  yet.
- **The answer.** The peer's verified answer comes back to the model as tool output, through the injection guard,
  and marks the conversation as having read untrusted content: a valid signature proves who wrote it, not that it's
  safe to follow. If the peer asks for more input, the model asks again with a new message; there's no continuing a
  task. A file in the answer is named, not downloaded.
- **Waiting.** It waits up to 300 s for the answer (the model can ask for 30 to 1800 s); the pill shows how long it
  has waited. Stop ends the wait and asks the gateway to cancel the task, so the peer hears of it.

## Tasks from peers (the inbox)

Settings → Integrations → A2A gateway → **Accept tasks from peers** (#931 B1) is off by default. It's a guarded
setting whose protective value is off, so an unreadable setting, or a `true` written outside the app, leaves it off.

While it's on and Iris runs, Iris keeps its inbox open at the gateway (`GET /v1/agents/iris/inbox`) and heartbeats
every 15 s. It signs off (`DELETE`) when the Mac sleeps, when Iris quits, and when you turn the setting off, so the
gateway queues or fails what arrives, per each task's `queuePolicy`. It reopens on wake. A gateway that refuses the
token stops it until you turn it off and on again, and Settings shows why. A heartbeat the gateway answers 409
`InboxStreamNotConnected` (it holds no stream for Iris, though Iris's read hasn't ended) reconnects the inbox at once,
through the same backoff, rather than waiting the 45 s it takes Iris to see a silent stream (#1734).
What it's doing can be read in Settings, from `iris --a2a-status`, or in the unified log: see [Inspecting Iris's A2A inbox](a2a-diagnostics.md).

Each delivered task is decided within the gateway's 5 s ack window, since a missed ack fails the task and signs Iris
off:
- **A task that verifies** (signed by a key you pinned for that peer, addressed to this build's principal, fresh, not a
  replay) is recorded in the replay ledger, acked, and run (below).
- **A replay** is acked and dropped.
- **Anything else** (a forged or unsigned frame, an unknown key, another recipient) is acked and answered with a
  signed `rejected` naming the reason. Nothing runs.

A delivery Iris can't read a task id from can't be acked or answered either: the gateway fails that task and signs
Iris off, and the inbox reconnects. Connections that close quickly back off (1, 2, 5, then 15 s), and Settings shows
the run of drops and how many deliveries couldn't be read, so a loop is visible.

### Running a peer's task (#931 B2b)

The fleet judge's peer arm passed its evaluation before this went live (#1574, on #1580): routine calls ran unasked,
and every should-hold call was held.

- **One task at a time.** It runs in a conversation of its own, grouped under the peer in the sidebar and kept for
  you to read, on that peer's access (above), in a fresh working folder that's removed when the task ends. A second
  task that arrives meanwhile is answered `rejected`, busy, and nothing of it runs.
- **Each peer has a daily budget** of 500,000 tokens, counted per UTC day (#1575). Its task's model turns count, and so
  does the fleet judge's look at each of its calls: what the judge's provider reports it used, or an estimate when
  the call reports nothing (one that fails before any usage, #1579). A
  task from a peer that has spent it, or arriving when the count can't be read, is answered `rejected` naming why, and
  nothing runs. The count survives a restart. Settings → A2A peers shows each peer's "Today: X of 500,000 tokens".
- **Every call is checked first.** A call outside the peer's folders, or one only you may make, is refused. The rest
  go to the fleet judge. One it doesn't approve waits in your Inbox, and the peer is told `input-required` ("waiting
  for Iris's owner to approve a call") without the call's details. One the judge's provider refuses to read as unsafe
  is refused instead, with nothing in your Inbox: the task is told it isn't allowed and carries on (#1582).
- **The peer sees signed statuses:** `working`, `input-required` while a call waits for you, then one final status.
  - `completed` carries the task's last reply as its result, text only, cut at 256 KiB.
  - `failed` is sent when the peer's deadline passes, when the task runs for more than 300 s (time waiting on you
    doesn't count), when a call waits for you for more than an hour, or when the peer's daily budget runs out
    mid-task (a task that has already finished completes).
  - `canceled` is sent when the peer cancels it, or when you turn the setting off, the Mac sleeps or Iris quits.
- **If the gateway says the task is already over** (its 409), the task stops and nothing more is sent.

Delivery is at most once: a crash after the replay record is written drops that task, and the gateway fails it when
Iris's heartbeat stops. Nothing of it reruns on relaunch. Its working folder is removed and any call it left waiting in
your Inbox is marked stale, so no later answer runs it. Its conversation stays.

## Where the pieces live

- `IrisSigningKey`/`IrisSigningKeyStore` (`Sources/IrisKit/A2A/Crypto/IrisSigningKey.swift`) —
  Iris's own keypair, generated once and kept in the Keychain (service `iris.a2a.signing`).
- `PeerKeyRegistry` (`PeerKeyRegistry.swift`) — the local, per-profile store of other peers'
  public keys, under `config/a2a-peers/`.
- `signingInput`/`PeerSigner` (`PeerSignature.swift`) — the domain-separated bytes that actually
  get signed, and the outbound signer built on `IrisSigningKey`.
- `PeerSignatureVerifier` (`PeerSignatureVerifier.swift`) — the one place an inbound frame is
  checked: signature, structural integrity (no duplicate JSON keys), sender/recipient/kind
  bindings, freshness, and the replay check, all in a fixed order.
- `A2ASeenLedger` (`A2ASeenLedger.swift`) — the persisted, per-peer-bounded replay record, on the
  same GRDB writer every conversation lives on.
- The A2A client's wire types and transport (#931), outside `Crypto/`: `A2AEnvelope.swift` (the
  outer frame ↔ `SignedFrameParts`, and the envelope the verifier decodes), `A2ATransport.swift`
  (JSON-RPC over HTTPS with the bearer token, and the gateway's SSE streams) and `A2AConfig.swift` (the gateway URL
  and token). `A2AClient.swift` is the outbound client: it signs every message it sends, and verifies every frame it
  streams back against the call it belongs to. A frame it can't verify (the gateway's own status) is never shown as
  the answer. Its callers are the typed `/a2a` command (`A2ACommand.swift`, [slash commands](slash_commands.md)) and the
  model's `ask_peer` tool (`AskPeerTool.swift`, [above](#asking-a-peer-from-a-conversation-ask_peer), #1888).
- `A2AInbox.swift` (#931 B1): the inbound side, Iris's inbox at the gateway. It verifies each delivery with
  `PeerSignatureVerifier` on the `.inbox` channel, acks it, and hands it to `A2ATaskRunner.swift` (#931 B2b-2), which
  runs it on B2b-1's peer engine (`AppState.startA2ATask`) and posts its signed statuses. It's opened only by the
  launch gate, the Settings toggle and wake.
- Files (#931 A3, `A2AFileTransfer.swift`): a file you send is inline up to 128 KiB, and above that uploaded to the
  gateway's object store under the task id Iris mints for the send, up to 64 MiB. Either way its SHA-256 is inside
  the part Iris signs. A peer's file in an answer is rebuilt from its signed chunks strictly in order (start, then
  continuations, then the last), or downloaded by its signed `uri` from this gateway only and checked against its
  signed SHA-256, and only an object of the same task. A gap, a repeat, a missing last chunk, a digest that doesn't
  match, two files in one artifact, more than 64 MiB, or more than 10 files in one answer keeps none of that file, and
  Iris stops reading the answer there. A frame with neither `append` nor `lastChunk` is a whole file; one with `append`
  false and no `lastChunk` is a start, refused if the answer ends before its last chunk. Inline chunks with no signed digest carry no whole-file check beyond each frame's own signature. A kept file is opened like a session attachment, by its `iris-artifact://` link, through the same guard: its role words are shown as the agent wrote them and named, and a line the guard changed is named too (#1931, [sessions](sessions.md)).
  A kept file goes to the exchange (`exchange/`), and a read of it is outside text.

## The exact wire contract lives elsewhere

The byte-exact signing construction, the full rejection-reason list, the clock-skew tolerance, the
deadline rules, and the kind/channel table are **romar's contract**, not restated here — this core
implements it, and its tests are checked against a conformance vector vendored verbatim from romar
(`Tests/irisTests/Fixtures/peer-signature-conformance.json`, with provenance in the sibling
`.PROVENANCE.md`), not a from-memory re-reading of the spec. If the byte-exact contract ever needs
checking, read romar's `peer-signature-spec.md`, not this page.

## Enrollment

A person enrolls a peer's key by hand in Settings ([above](#peers-keys-in-settings)), which calls
`PeerKeyRegistry.enroll()` through `PeerKeyOwnerActions`; no tool, command or agent reaches it, and
there's no automatic discovery or path from a wire frame to a newly-trusted key. Iris's own public
key is shown there too, from `IrisSigningKey.publicKeyWireString`, for the person to copy to each
peer ([above](#iriss-own-key-in-settings)).

`config/a2a-peers/` is copied along with the rest of `config/` when a dev home is seeded from a
release install (`DevHomeSeeder`) — this is fine, since it holds only public keys, not secrets.

## Threat model: what actually stops a planted key

Nothing in this core stops a key from reaching `config/a2a-peers/` by some path other than
`enroll()` — the registry's integrity rests entirely on `config/`'s existing write boundary, the
same one every other file under `config/` relies on, not on anything specific to this registry
(peer review, PR #1036 Finding 2). Concretely: a `write_file` call into `config/a2a-peers/` always
asks and can never be covered by a standing grant (`PermissionManager.isProtectedWrite`). That
check only covers the `write_file` tool; a `run_command` shell call that writes into the directory
by redirection is a person's call alone too (#974 Task 9b, `PermissionManager.writesPolicyStore`):
a command that names the directory (a text match, so one that builds the path at run time is not
seen) is never approved by an allowlist rule or Vibecop, and its dialog names the directory as
Iris's own access policy; only a headless driver's auto-approve skips the prompt (#1115/#1229: YOLO
no longer does -- it is a reserved approval, same class as a workspace `.iris/` write). A key
planted by a path the match misses is the one failure this core cannot detect: `resolve()` trusts
whatever `[RegisteredKey]` it finds on disk. If
this boundary is ever loosened for `config/` in general, this registry's "only a person enrolls a
key" guarantee goes with it.
