#!/usr/bin/env python3
"""Runs a command for scripts/a2a-live-check.sh under a time bound, writing its output to stdout and a log (#1841).

    a2a-live-bounded.py SECONDS LOG COMMAND...

Exits with the command's status, 124 when the bound stopped it, or 128+N when signal N stopped the check.

The command runs in a session of its own, and its output comes through this process, never a pipe the command's
descendants also hold: an orphan that kept a pipe to `tee` open used to hang the check past its bound (the planner's
#1855 review). SwiftPM starts its test helper as the leader of its own process group, so stopping the session's
group alone misses it. So every descendant is recorded while the run goes, by pid and start time, and a stop
signals each recorded process, and whatever it has started since, by pid: SIGINT first (swift-test's own handler
ends the helper), then TERM, then KILL, each after up to 10 s for all of them to end. A process is signalled only
while its pid still carries the start time recorded for it, so a pid another process has reused since (pids wrap
within the hour on a busy Mac) is never signalled, and nothing is matched by name or by group: another session's
processes on this Mac aren't touched.
"""
import os
import signal
import subprocess
import sys
import threading
import time

GRACE = 10.0  # the longest wait after SIGINT, and again after TERM, for every recorded process to end


def snapshot():
    """Every process now, as {pid: (ppid, start)}, from one `ps`; `start` is its `lstart`, which a reused pid changes.
    In UTC (#1858): a time zone change mid-run (automatic time zone, travelling) would change every recorded start."""
    try:
        out = subprocess.run(["/bin/ps", "-A", "-o", "pid=,ppid=,lstart="], capture_output=True, text=True,
                             env={"LC_ALL": "C", "PATH": "/usr/bin:/bin", "TZ": "UTC0"}).stdout
    except OSError:
        return {}
    return parse(out)


def parse(out):
    rows = {}
    for line in out.splitlines():
        parts = line.split(None, 2)
        if len(parts) == 3 and parts[0].isdigit() and parts[1].isdigit():
            rows[int(parts[0])] = (int(parts[1]), parts[2].strip())
    return rows


def descendants(roots, rows):
    """Each of `roots` still in `rows`, and everything under it, as {pid: start}."""
    children = {}
    for pid, (ppid, _) in rows.items():
        children.setdefault(ppid, []).append(pid)
    found, todo = {}, list(roots)
    while todo:
        pid = todo.pop()
        if pid in rows and pid not in found:
            found[pid] = rows[pid][1]
            todo.extend(children.get(pid, []))
    return found


def live(seen, rows):
    """The recorded processes still running: same pid, same start time. A pid reused by another process since has
    another start time, so it isn't one of ours (the planner's round-2 review: a reused pid leading its own group
    passed a group check)."""
    return {pid for pid, start in seen.items() if pid > 1 and rows.get(pid, (0, None))[1] == start}


def main():
    limit, log_path, command = float(sys.argv[1]), sys.argv[2], sys.argv[3:]
    state = {"child": None, "seen": {}}  # every descendant seen while the run goes, {pid: start}
    stopping = threading.Event()

    def ours(rows):
        # What's ours now: the recorded processes still running, and anything they've started since.
        mine = live(state["seen"], rows)
        state["seen"].update(descendants(mine | {state["child"].pid} if state["child"].poll() is None else mine, rows))
        return live(state["seen"], rows)

    def signal_all(sig):
        if state["child"] is None:
            return
        for pid in ours(snapshot()):
            try:
                os.kill(pid, sig)
            except (ProcessLookupError, PermissionError):
                pass

    def wait(seconds):
        # Until every recorded process has ended, or `seconds` pass.
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            state["child"].poll()  # reaps it, so it leaves the process table
            if not ours(snapshot()):
                return
            time.sleep(0.2)

    def stop_all():
        # INT, then TERM, then KILL, to every process recorded and still running, the helper included.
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
        terminal = True
        for chunk in iter(lambda: os.read(out_fd, 65536), b""):
            if terminal:
                try:
                    sys.stdout.buffer.write(chunk)
                    sys.stdout.buffer.flush()
                except OSError:
                    terminal = False  # a closed terminal: keep draining into the log, so the run never blocks on it
            log.write(chunk)
            log.flush()
            if stopping.is_set():
                break

    reader = threading.Thread(target=copy, daemon=True)
    reader.start()

    # Descendants are recorded while the run goes, so one whose parent has already exited is still known at the stop.
    deadline = time.monotonic() + limit
    while child.poll() is None and time.monotonic() < deadline:
        state["seen"].update(descendants([child.pid], snapshot()))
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
    try:
        sys.stdout.flush()
    except OSError:
        pass  # a stdout closed early (#1858): the log has every byte, and the run's own status stands
    os._exit(status if status >= 0 else 128 - status)


if __name__ == "__main__":
    main()
