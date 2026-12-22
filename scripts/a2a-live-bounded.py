#!/usr/bin/env python3
"""Runs a command for scripts/a2a-live-check.sh under a time bound, writing its output to stdout and a log (#1841).

    a2a-live-bounded.py SECONDS LOG COMMAND...

Exits with the command's status, 124 when the bound stopped it, or 128+N when signal N stopped the check.

The command runs in a session of its own, and its output comes through this process, never a pipe the command's
descendants also hold: an orphan that kept a pipe to `tee` open used to hang the check past its bound (the planner's
#1855 review). SwiftPM starts its test helper as the leader of its own process group, so stopping the session's
group alone misses it. Every group seen among the command's descendants is recorded while it runs, and a stop
signals each of them that still holds a process seen during the run: SIGINT first (swift-test's own handler ends
the helper), then TERM, then KILL. Nothing is matched by name, and an emptied group's number, which another
process may reuse, isn't signalled, so another session's tests on this Mac aren't touched.
"""
import os
import signal
import subprocess
import sys
import threading
import time

GRACE = 10.0  # seconds after SIGINT, and again after TERM, before the next step


def snapshot():
    """Every process now, as (pid, ppid, pgid), from one `ps`."""
    try:
        out = subprocess.run(["/bin/ps", "-A", "-o", "pid=,ppid=,pgid="], capture_output=True, text=True,
                             env={"LC_ALL": "C", "PATH": "/usr/bin:/bin"}).stdout
    except OSError:
        return []
    rows = []
    for line in out.splitlines():
        parts = line.split()
        if len(parts) == 3 and all(p.isdigit() for p in parts):
            rows.append(tuple(map(int, parts)))
    return rows


def descendants(root, rows):
    """`root` and everything under it in `rows`, as {pid: pgid}."""
    children, groups = {}, {}
    for pid, ppid, pgid in rows:
        children.setdefault(ppid, []).append(pid)
        groups[pid] = pgid
    found, todo = {}, [root]
    while todo:
        pid = todo.pop()
        if pid in groups and pid not in found:
            found[pid] = groups[pid]
            todo.extend(children.get(pid, []))
    return found


def live_groups(seen, rows):
    """The groups to signal now: each one that still holds a process seen during the run, in the group it was seen
    in. A group that has emptied isn't signalled, since its number may already be another process's: pids wrap,
    and a peer's test helper leads a group of its own (dev-3's review)."""
    return {pgid for pid, _, pgid in rows if pgid > 1 and seen.get(pid) == pgid}


def main():
    limit, log_path, command = float(sys.argv[1]), sys.argv[2], sys.argv[3:]
    state = {"child": None, "seen": {}}  # every descendant seen while the run goes, {pid: pgid}
    stopping = threading.Event()

    def signal_all(sig):
        child = state["child"]
        if child is None:
            return
        rows = snapshot()
        if child.poll() is None:
            state["seen"].update(descendants(child.pid, rows))
        for group in live_groups(state["seen"], rows):
            try:
                os.killpg(group, sig)
            except (ProcessLookupError, PermissionError):
                pass

    def wait(seconds):
        child = state["child"]
        try:
            child.wait(timeout=seconds)
        except subprocess.TimeoutExpired:
            pass

    def stop_all():
        # INT, then TERM, then KILL, to every group seen, the helper's included.
        stopping.set()
        signal_all(signal.SIGINT)
        wait(GRACE)
        signal_all(signal.SIGTERM)
        wait(GRACE)
        signal_all(signal.SIGKILL)

    def forwarded(sig, _):
        stop_all()
        os._exit(128 + sig)

    # Before the spawn, so a stop in that instant never leaves a session running unsignalled (the planner's review).
    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, forwarded)

    log = open(log_path, "wb")
    child = subprocess.Popen(command, start_new_session=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    state["child"] = child

    out_fd = child.stdout.fileno() if child.stdout else -1

    def copy():
        for chunk in iter(lambda: os.read(out_fd, 65536), b""):
            sys.stdout.buffer.write(chunk)
            sys.stdout.buffer.flush()
            log.write(chunk)
            log.flush()
            if stopping.is_set():
                break

    reader = threading.Thread(target=copy, daemon=True)
    reader.start()

    # Descendants are recorded while the run goes, so one whose parent has already exited is still known at the stop.
    state["seen"][child.pid] = child.pid
    deadline = time.monotonic() + limit
    while child.poll() is None and time.monotonic() < deadline:
        state["seen"].update(descendants(child.pid, snapshot()))
        try:
            child.wait(timeout=min(1.0, max(0.0, deadline - time.monotonic())))
        except subprocess.TimeoutExpired:
            pass
    if child.poll() is None:
        stop_all()
        reader.join(timeout=1)
        os._exit(124)
    # The output a finished run printed, though an orphan holding the pipe can't keep the check waiting.
    reader.join(timeout=5)
    status = child.returncode
    sys.stdout.flush()
    os._exit(status if status >= 0 else 128 - status)


if __name__ == "__main__":
    main()
