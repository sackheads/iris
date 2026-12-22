#!/usr/bin/env python3
"""Runs a command for scripts/a2a-live-check.sh under a time bound, writing its output to stdout and a log (#1841).

    a2a-live-bounded.py SECONDS LOG COMMAND...

Exits with the command's status, 124 when the bound stopped it, or 128+N when signal N stopped the check.

The command runs in a session of its own, and its output comes through this process, never a pipe the command's
descendants also hold: an orphan that kept a pipe to `tee` open used to hang the check past its bound (the planner's
#1855 review). SwiftPM starts its test helper as the leader of its own process group, so stopping the session's
group alone misses it. Every group seen among the command's descendants is recorded while it runs, and a stop
signals each of them: SIGINT first (swift-test's own handler ends the helper), then TERM, then KILL. Nothing is
matched by name, so another session's tests on this Mac are never touched.
"""
import os
import signal
import subprocess
import sys
import threading
import time

GRACE = 10.0  # seconds after SIGINT, and again after TERM, before the next step


def descendant_groups(root):
    """The process groups of `root` and everything under it now, from one `ps` snapshot."""
    try:
        out = subprocess.run(["/bin/ps", "-A", "-o", "pid=,ppid=,pgid="], capture_output=True, text=True,
                             env={"LC_ALL": "C", "PATH": "/usr/bin:/bin"}).stdout
    except OSError:
        return set()
    children, groups = {}, {}
    for line in out.splitlines():
        parts = line.split()
        if len(parts) != 3 or not all(p.isdigit() for p in parts):
            continue
        pid, ppid, pgid = map(int, parts)
        children.setdefault(ppid, []).append(pid)
        groups[pid] = pgid
    found, todo = set(), [root]
    while todo:
        pid = todo.pop()
        if pid in groups:
            found.add(groups[pid])
        todo.extend(children.get(pid, []))
    return found


def main():
    limit, log_path, command = float(sys.argv[1]), sys.argv[2], sys.argv[3:]
    state = {"child": None, "groups": set()}
    stopping = threading.Event()

    def signal_all(sig):
        child = state["child"]
        if child is None:
            return
        if child.poll() is None:
            state["groups"] |= descendant_groups(child.pid)
        state["groups"].add(child.pid)  # the session's own group
        for group in state["groups"]:
            if group > 1:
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

    # Groups are recorded while the run goes, so one whose parent has already exited is still known at the stop.
    deadline = time.monotonic() + limit
    while child.poll() is None and time.monotonic() < deadline:
        state["groups"] |= descendant_groups(child.pid)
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
