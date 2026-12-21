# Inspecting Iris's A2A inbox

What Iris's inbox at the A2A gateway is doing can be read three ways, none of which needs the app's window. None of them ever shows a task's text, a token, a key or a signature. They show task ids, states, reasons, timings and counts, plus a peer's principal. (#1729 S1) Settings and `iris --a2a-status` (with the status file both read) name the peer in the clear: only you read them, on this Mac, and the file is mode 600 in Iris's home. The log hashes it, which still tells you whether two lines are the same peer: the unified log is readable by any process running as you, and it goes into every sysdiagnose, which people attach to bug reports (#1747). A setup mistake names this Iris's principal and the one its deliveries are addressed to, in full in Settings and the status file and hashed in the log (#1749).

## Settings

A setup mistake Iris can name (below) shows under the inbox's status line, in orange, and as the first lines of Inbox details and `iris --a2a-status`.

Settings → Integrations → A2A gateway → **Inbox details**, under the inbox's status line. It's re-read every 2 seconds and shows each time in your own time zone with how long ago it was (the file and `iris --a2a-status` use UTC):
- the stream: connected since when, and the last data from the gateway (its 15 s keepalive counts);
- this connection's lines and deliveries, counted apart from the launch's totals, so a stream that's alive but delivers nothing shows;
- reconnects, and the last drop's reason and time;
- heartbeats sent and failed;
- tasks delivered, refused, duplicate and unroutable;
- the refusals by reason, most frequent first: the verifier's reason (`unknown_key`, `invalid_signature`, `recipient_mismatch` and the rest), or the inbox's own (an unsigned or malformed frame, a task id the gateway didn't route). A peer you pinned whose only key here is its old Ed25519 one counts on its own row, `unknown_key, old Ed25519 key pinned`, rather than as `unknown_key`: usually a peer that updated, whose new key replaces the old one with **Add New Key…** on its row (#1751, #1754);
- the last task refused (or left undecided) at the inbox: its task id, the reason, and the principal its frame claims to be from, in the clear, marked as a claim that isn't verified. A claim that names a peer you've added says "claims to be <peer> (pinned); not verified", because a forged frame can carry any name; when that peer's only key here is its old Ed25519 one and the reason is `unknown_key`, the line adds that the key you have is the old one and to use **Add New Key…** on its row (#1751); anything else shows in quotes as the claimed sender, with control characters removed and at most 200 characters (#1771);
- acks that failed, and the last and slowest ack time;
- the final states Iris posted;
- the last task whose deadline passed, either way (one a peer sent, or one Iris asked), the line a live check looks for (#1747): its task id, the peer, the deadline (a time like the others, shown as stored only if it can't be read, #1770), and whether it passed before the task ran, before it finished, with no verified answer, or at the gateway (`TaskDeadlineExpired`). Here the deadline is a clock time without its own age, followed by how long after it Iris saw it pass ("3 s after it"), since its age would repeat the line's last time (#1779); the file and `iris --a2a-status` keep both in UTC;
- network changes;
- the last error.

## Setup mistakes it names (#1749)

Two mistakes made the #1729 live check look like gateway trouble, and a third came after. Iris names them from the inbox's own signals. It only says so: it reconnects, backs off and stops exactly as it would without the note.
- **Another app holding this principal's inbox.** The gateway keeps one inbox per principal, so a second app (the installed Iris and a dev build, both with Accept tasks from peers on) closes this one each time it reconnects. The note shows after four clean closes by the gateway in a row, each at least 5 s after the inbox opened, within 3 s of each other, and under a minute. An error, the 45 s watchdog or an unroutable delivery breaks the run, so an ordinary network drop never shows it. A break restarts the count but leaves the note up, so a blip between two holders doesn't hide it; it clears once a connection stays open a minute, or a new inbox starts (turning Accept tasks from peers off and on). Both apps show it, so it's worded for either window: "Another app may be holding iris-dev's inbox: the gateway closed this one 4 times in a row, each about 15 s after it opened. Only one app can hold it: turn off Accept tasks from peers in whichever one shouldn't receive iris-dev's tasks."
- **A token for another principal.** Deliveries refused as `recipient_mismatch` twice in a row name the principal they're addressed to (the token's) and the one this Iris signs as. A verified delivery clears it. A 403 for Iris's own endpoints (`forbidden: token is not authorized for /v1/agents/iris/*`) stops the inbox as before, and says the token is for another principal or has no inbox rights for this one: the gateway sends the same words for both and doesn't say whose a token is, so Iris names both (#1809). The gateway's other 403s keep their own words. Of the two remedies, a token issued for this Iris's principal is the one to try first: changing the Principal means every peer has to add this Iris again.
- **No inbox for this principal at the gateway.** A gateway that doesn't relay for this Iris's principal refuses its inbox with `principal not provisioned for an inbox` (a 403 it sends before it reads the token). The inbox stops, and the note says this Iris can't accept tasks there. To accept them, ask the gateway's operator to provision an inbox for the principal, then turn Accept tasks from peers off and on: the inbox reopens when the setting changes. Without an inbox, turn Accept tasks from peers off; asks still go out (#1809, #1821).

## `iris --a2a-status`

While the app runs with an inbox open, it writes the same state to `run/a2a-status.json` in its home:
- the home is `~/.iris` for the installed app, and `~/.iris-dev` or `IRIS_DEV_HOME` for a dev build;
- it's mode 600, replaced atomically each time the inbox's state changes, a delivery is decided or a task's final state is posted (#1747), and every 30 s between, so its delivery and answer counts are current at once, while the stream's lines and last data (the keepalives) can be up to 30 s behind;
- it's removed on quit. Turning inbound off leaves it in place, reading `stopped`, until Iris quits.

`iris --a2a-status`, run from the same build, prints it. It reads only its own build's home, never another's. A file whose process is gone, or that hasn't been updated for 90 s, is reported as `stale` with exit code 2, so a crash's leftover never reads as live. The counters are process-lifetime: each launch starts at zero, and nothing is read back.

## The log

Iris logs to the unified log under subsystem `com.bnaylor.iris`, category `a2a`:

```sh
log stream --predicate 'subsystem == "com.bnaylor.iris" && category == "a2a"' --level info
log show --last 1h --predicate 'subsystem == "com.bnaylor.iris" && category == "a2a"' --info
```

It records:
- the inbox opening and closing;
- why each stream ended: the gateway closed it, nothing arrived for 45 s, a heartbeat's 409 said the gateway held no stream for Iris (#1734), a network error with its code, or the gateway refused the token; with how long it was open and its lines and deliveries;
- each delivery's decision and its ack time, and for a refused or undecided one the principal its frame claims to be from (hashed);
- each status Iris posted;
- each frame of an ask's answer that Iris didn't verify: its task and event ids, the peer (hashed), the frame's kind, its shape (`flat, no identity`, or `bytes` / `no bytes` with its `verifiedBy`), and whether it was ignored (kept as the gateway's unverified claim), dropped (the gateway's own attestation) or refused, with why. A `verifiedBy` that doesn't read as a scheme name shows only its length;
- a task whose deadline passed, either way: a peer's before it ran or before it finished, or one Iris asked that ended with no verified answer by its deadline or on the gateway's `TaskDeadlineExpired`, with the task id, the peer (hashed) and the deadline;
- failed heartbeats;
- a setup mistake when it's first seen: the second holder's close times, or both principals (hashed);
- network path changes while an inbox is open (status and interface kinds only, no addresses);
- sleep and wake.
