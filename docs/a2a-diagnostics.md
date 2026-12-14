# Inspecting Iris's A2A inbox

What Iris's inbox at the A2A gateway is doing can be read three ways, none of which needs the app's window. None of them ever shows a task's text, a token, a key or a signature. They show task ids, states, reasons, timings and counts, plus a peer's principal, which is hashed in the log. (#1729 S1)

## Settings

Settings → Integrations → A2A gateway → **Inbox details**, under the inbox's status line. It's re-read every 2 seconds and shows each time in your own time zone with how long ago it was (the file and `iris --a2a-status` use UTC):
- the stream: connected since when, and the last data from the gateway (its 15 s keepalive counts);
- this connection's lines and deliveries, counted apart from the launch's totals, so a stream that's alive but delivers nothing shows;
- reconnects, and the last drop's reason and time;
- heartbeats sent and failed;
- tasks delivered, refused, duplicate and unroutable;
- acks that failed, and the last and slowest ack time;
- the final states Iris posted;
- network changes;
- the last error.

## `iris --a2a-status`

While the app runs with an inbox open, it writes the same state to `run/a2a-status.json` in its home:
- the home is `~/.iris` for the installed app, and `~/.iris-dev` or `IRIS_DEV_HOME` for a dev build;
- it's mode 600, replaced atomically each time the inbox's state changes, and every 30 s between;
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
- why each stream ended: the gateway closed it, nothing arrived for 45 s, a network error with its code, or the gateway refused the token; with how long it was open and its lines and deliveries;
- each delivery's decision and its ack time;
- each status Iris posted;
- each frame of an ask's answer that Iris didn't verify: its task and event ids, the peer (hashed), the frame's kind, its shape (`flat, no identity`, or `bytes` / `no bytes` with its `verifiedBy`), and whether it was ignored (kept as the gateway's unverified claim), dropped (the gateway's own attestation) or refused, with why. A `verifiedBy` that doesn't read as a scheme name shows only its length;
- a task whose deadline passed, either way: a peer's before it ran or before it finished, or one Iris asked that ended with no verified answer by its deadline or on the gateway's `TaskDeadlineExpired`, with the task id, the peer (hashed) and the deadline;
- failed heartbeats;
- network path changes while an inbox is open (status and interface kinds only, no addresses);
- sleep and wake.
