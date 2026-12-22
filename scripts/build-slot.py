#!/usr/bin/env -S python3 -I
"""The host-wide build slot (rule 33, #1528): one holder at a time for a full-suite gate or a timing run.

Outside sessions and the devs Iris hosts both take it here. It lives in the user's own temporary directory,
`$(getconf DARWIN_USER_TEMP_DIR)build-slot/`, which a judged run's sandbox may write (`JudgedSandbox.profile`), never
`$TMPDIR` (Iris gives each run its own). `BUILD_SLOT_DIR` overrides it, for tests.

Two files: `slot.json` names the holder, and `slot.lock` is flocked around every read-modify-write of it. The kernel
drops a flock when its process dies, so that lock never goes stale; the holder record can, and is reclaimed when:
- its pid is gone (for `run`, when its process group is empty as well);
- its pid was reused (the process's start time differs from the one recorded);
- a claim's expiry has passed, or a `run`'s ceiling (`--max-minutes`, or a day, plus slack) has.

Exit codes: 0 ok (for `status`, free); 75 held, by someone else for `acquire` and `run`, by anyone for `status` (its
record on stdout either way, so `status && <build>` is a gate, #1830); 1 renew or release of a slot you don't hold; 2 usage;
3 the slot can't be reached (its directory
can't be made or written, as in a sandbox that denies it): never "held" or "free". `run` exits with its command's
status, or 124 when `--max-minutes` stopped it.
"""

import argparse
import fcntl
import json
import math
import os
import signal
import stat
import subprocess
import sys
import time

VERSION = 1
HELD, USAGE, UNREACHABLE, TIMED_OUT = 75, 2, 3, 124
RUN_CEILING_MINUTES = 24 * 60  # a run without --max-minutes
SLACK_SECONDS = 30 * 60  # a run's ceiling is judged on the wall clock, which counts the Mac's sleep
UNREADABLE_STALE_SECONDS = 4 * 3600  # a record that doesn't parse, or a later version's, after this long
# A test sets how long a minute is, so --max-minutes and --minutes run in seconds; nothing else reads it.
MINUTE = float(os.environ.get("BUILD_SLOT_TEST_MINUTE_SECONDS") or 60)
KILL_GRACE_SECONDS = 15 * MINUTE / 60
SESSIONS = os.path.expanduser("~/.claude/sessions")


class Unreachable(Exception):
    pass


def slot_dir():
    override = os.environ.get("BUILD_SLOT_DIR")
    if override:
        return override
    try:
        base = subprocess.run(["/usr/bin/getconf", "DARWIN_USER_TEMP_DIR"], capture_output=True, text=True,
                              check=True).stdout.strip()
    except (OSError, subprocess.CalledProcessError) as error:
        raise Unreachable(f"getconf DARWIN_USER_TEMP_DIR: {error}")
    if not base:
        raise Unreachable("getconf DARWIN_USER_TEMP_DIR printed nothing")
    return os.path.join(base, "build-slot")


def ensure_dir(path):
    """Makes the directory (mode 700) if it is gone, as the system prunes its parent; refuses one that isn't ours."""
    try:
        os.mkdir(path, 0o700)
    except FileExistsError:
        pass
    except OSError as error:
        raise Unreachable(f"{path}: {error.strerror}")
    try:
        info = os.lstat(path)
    except OSError as error:  # a sandbox that denies reading it (#1830, dev-2's review)
        raise Unreachable(f"{path}: {error.strerror}")
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid():
        raise Unreachable(f"{path}: not a directory of this user's")


class Locked:
    """`flock` on `slot.lock`, retaken if the file was unlinked or replaced while we waited: a lock on an inode the path
    no longer names excludes nobody who opens the path afresh. `valid()` asks again just before a write, which narrows
    an unlink during the read-modify-write itself (the system pruning the directory) to the write's own instant."""

    def __init__(self, directory):
        self.directory = directory
        self.path = os.path.join(directory, "slot.lock")
        self.fd = -1

    def valid(self):
        held = os.fstat(self.fd)
        try:
            named = os.stat(self.path, follow_symlinks=False)
        except FileNotFoundError:
            return False
        return (named.st_ino, named.st_dev) == (held.st_ino, held.st_dev)

    def __enter__(self):
        while True:
            ensure_dir(self.directory)
            try:
                self.fd = os.open(self.path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
            except OSError as error:
                raise Unreachable(f"{self.path}: {error.strerror}")
            fcntl.flock(self.fd, fcntl.LOCK_EX)
            if self.valid():
                return self
            os.close(self.fd)

    def __exit__(self, *_):
        os.close(self.fd)


def record_path(directory):
    return os.path.join(directory, "slot.json")


def read(directory):
    """The record, None when free, or {"unreadable": reason, "age": seconds} for one this version can't judge."""
    path = record_path(directory)
    try:
        with open(path) as fh:
            raw = fh.read()
        age = time.time() - os.stat(path).st_mtime
    except FileNotFoundError:
        return None
    except OSError as error:
        raise Unreachable(f"{path}: {error.strerror}")
    try:
        record = json.loads(raw)
    except ValueError:
        return {"unreadable": "does not parse", "age": age}
    if not isinstance(record, dict) or record.get("v") != VERSION:
        return {"unreadable": f"version {record.get('v') if isinstance(record, dict) else '?'}", "age": age}
    return record


def write(directory, record):
    path = record_path(directory)
    temporary = f"{path}.{os.getpid()}.tmp"
    try:
        with open(temporary, "w") as fh:
            fh.write(json.dumps(record, indent=2) + "\n")
        os.replace(temporary, path)
    except OSError as error:
        raise Unreachable(f"{path}: {error.strerror}")


def remove(directory):
    try:
        os.unlink(record_path(directory))
    except FileNotFoundError:
        pass
    except OSError as error:
        raise Unreachable(f"{record_path(directory)}: {error.strerror}")


def start_time(pid):
    """The process's start time as `ps` prints it, or None when it isn't running or can't be read."""
    try:
        out = subprocess.run(["/bin/ps", "-o", "lstart=", "-p", str(pid)], capture_output=True, text=True,
                             env={"LC_ALL": "C", "PATH": "/usr/bin:/bin"}).stdout.strip()
    except OSError:
        return None
    return out or None


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def group_alive(pgid):
    try:
        os.killpg(pgid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def stale(record):
    """Why `record` may be reclaimed, or None while it holds."""
    now = time.time()
    if "unreadable" in record:
        return f"record {record['unreadable']}, untouched for {int(record['age'])}s" \
            if record["age"] >= UNREADABLE_STALE_SECONDS else None
    holder = record["holder"]
    if record["mode"] == "run":
        ceiling = record["acquired_at"] + MINUTE * (record.get("max_minutes") or RUN_CEILING_MINUTES) + SLACK_SECONDS
        if now >= ceiling:
            return "run passed its ceiling"
        # A reused pid only means the wrapper is gone: its command's group may still be running (dev-1's review).
        gone = holder_gone(holder)
        if gone and not group_alive(holder["pgid"]):
            return f"{gone}, and its group is gone"
        return None
    if now >= record["expires_at"]:
        return "claim expired"
    return holder_gone(holder)


def holder_gone(holder):
    """Why the recorded holder process no longer runs, or None while it does."""
    if not alive(holder["pid"]):
        return "holder process is gone"
    started = start_time(holder["pid"])
    if started and holder.get("start") and started != holder["start"]:
        return "holder pid was reused"
    return None


def is_mine(record, holder):
    return record and "unreadable" not in record and record["holder"]["pid"] == holder["pid"] \
        and record["holder"].get("start") == holder.get("start")


def described(record):
    if not record:
        return "free"
    if "unreadable" in record:
        return f"held by an unreadable record ({record['unreadable']})"
    holder = record["holder"]
    who = holder.get("name") or f"pid {holder['pid']}"
    return f"held by {who} for {age(time.time() - record['acquired_at'])}: {record.get('purpose')}"


def age(seconds):
    seconds = max(0, int(seconds))
    return f"{seconds // 3600}h{seconds % 3600 // 60:02d}m" if seconds >= 3600 else f"{seconds // 60}m{seconds % 60:02d}s"


def show(payload):
    print(json.dumps(payload, indent=2))


def try_take(directory, record):
    """Takes the slot for `record`, or returns the live record that holds it."""
    while True:
        with Locked(directory) as lock:
            current = read(directory)
            if current and is_mine(current, record["holder"]):
                return False, current
            if current:
                why = stale(current)
                if why is None:
                    return False, current
                record["reclaimed_from"] = {"record": current, "reason": why}
            if lock.valid():
                write(directory, record)
                return True, record


def take(directory, record, wait):
    deadline = time.monotonic() + wait
    while True:
        taken, current = try_take(directory, record)
        if taken or time.monotonic() >= deadline:
            return taken, current
        time.sleep(min(15, max(1, deadline - time.monotonic())))


def release(directory, holder):
    while True:
        with Locked(directory) as lock:
            current = read(directory)
            if not is_mine(current, holder):
                return False, current
            if lock.valid():
                remove(directory)
                return True, current


def claimant(args):
    pid = args.holder_pid or os.environ.get("CLAUDE_PID")
    if not pid:
        print("build-slot: no holder: set CLAUDE_PID (a Claude Code session sets it) or pass --holder-pid", file=sys.stderr)
        sys.exit(USAGE)
    pid = int(pid)
    if not alive(pid):
        print(f"build-slot: holder pid {pid} isn't running", file=sys.stderr)
        sys.exit(USAGE)
    name = None
    try:
        with open(os.path.join(SESSIONS, f"{pid}.json")) as fh:
            name = json.load(fh).get("name")
    except (OSError, ValueError):
        pass
    return {"pid": pid, "start": start_time(pid), "name": args.name or name, "cwd": os.getcwd()}


def new_record(mode, holder, purpose, minutes):
    now = time.time()
    record = {"v": VERSION, "mode": mode, "holder": holder, "purpose": purpose, "acquired_at": now,
              "acquired_at_iso": time.strftime("%Y-%m-%dT%H:%M:%S%z", time.localtime(now))}
    if mode == "claim":
        record["expires_at"] = now + MINUTE * minutes
    else:
        record["max_minutes"] = minutes
    return record


def held(current):
    print(f"build-slot: {described(current)}", file=sys.stderr)
    show({"held": True, "age_seconds": int(time.time() - current["acquired_at"]) if "acquired_at" in current else None,
          "record": current})
    return HELD


def cmd_status(args, directory):
    # As acquire does: a directory that can't be made, or isn't this user's, is unreachable, never free, so
    # `status && <build>` fails closed where a sandbox can't reach the slot (#1830).
    ensure_dir(directory)
    current = read(directory)
    if not current:
        show({"free": True})
        return 0
    why = stale(current)
    payload = {"free": why is not None, "summary": described(current), "record": current}
    if "acquired_at" in current:
        payload["age_seconds"] = int(time.time() - current["acquired_at"])
    if why:
        payload["reclaimable_because"] = why
    show(payload)
    return 0 if why else HELD


def cmd_acquire(args, directory):
    record = new_record("claim", claimant(args), args.purpose, args.minutes)
    taken, current = take(directory, record, args.wait)
    if not taken:
        if is_mine(current, record["holder"]):
            print("build-slot: you already hold it; use renew", file=sys.stderr)
            show({"error": "already held by you", "record": current})
            return USAGE
        return held(current)
    show({"acquired": True, "record": current})
    return 0


def cmd_renew(args, directory):
    holder = claimant(args)
    while True:
        with Locked(directory) as lock:
            current = read(directory)
            if not is_mine(current, holder) or current["mode"] != "claim":
                show({"error": "you do not hold a claim", "record": current})
                return 1
            current["expires_at"] = time.time() + MINUTE * args.minutes
            if lock.valid():
                write(directory, current)
                break
    show({"renewed": True, "record": current})
    return 0


def cmd_release(args, directory):
    released, current = release(directory, claimant(args))
    if not released:
        show({"error": "you do not hold the slot", "record": current})
        return 1
    show({"released": True})
    return 0


def test_spawn_delay():
    """`BUILD_SLOT_TEST_SPAWN_DELAY`, the tests' gap before the command starts: seconds, and nothing when unset,
    negative, not a number or not finite (#1614, dev-3's review: `inf` overflowed `time.sleep`), never a traceback."""
    try:
        delay = float(os.environ.get("BUILD_SLOT_TEST_SPAWN_DELAY", "0"))
    except ValueError:
        return 0.0
    return delay if math.isfinite(delay) and delay > 0 else 0.0


def cmd_run(args, directory):
    """Holds the slot for exactly the life of the command, which runs in a process group of its own: a stop that
    signals this process (Iris's Stop signals its run's group, a terminal's ^C its foreground group) is forwarded to
    that group, and --max-minutes ends that group alone, never the caller's. The record names that group, so a command
    that outlives this process (this one SIGKILLed) still holds the slot until it ends."""
    command = args.command[1:] if args.command[:1] == ["--"] else args.command
    if not command:
        print("build-slot: run needs a command after --", file=sys.stderr)
        return USAGE
    holder = {"pid": os.getpid(), "pgid": os.getpgrp(), "start": start_time(os.getpid()), "name": args.name,
              "cwd": os.getcwd()}
    group = {"pgid": None}
    # A stop that arrives before the command's group exists is kept, not dropped: it ends the run before it starts,
    # or reaches the group the moment there is one. Dropped, the command ran to its end and answered 0 (main, 12-07).
    pending = []

    def signal_group(signum):
        if group["pgid"] is not None:
            try:
                os.killpg(group["pgid"], signum)
            except (ProcessLookupError, PermissionError):
                # macOS answers EPERM, not ESRCH, for a group left holding only a zombie: nothing to stop (#1603).
                pass

    def forward(signum, _frame):
        if group["pgid"] is None:
            pending.append(signum)
        else:
            signal_group(signum)

    taken, current = take(directory, new_record("run", holder, args.purpose, args.max_minutes), args.wait)
    if not taken:
        return held(current)
    print(f"build-slot: taken for: {args.purpose}", file=sys.stderr)
    # After the slot is taken, so a ^C while --wait waits still ends the wait at once.
    for signum in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(signum, forward)
    timed_out = False
    try:
        # Tests only: widens the gap between taking the slot and starting the command.
        time.sleep(test_spawn_delay())
        if pending:
            print("build-slot: stopped before the command started", file=sys.stderr)
            return 128 + pending[0]
        try:
            # A session of its own makes it a group of its own (`process_group=` needs 3.11, and /usr/bin/python3 is 3.9).
            child = subprocess.Popen(command, env={**os.environ, "BUILD_SLOT_HELD": "1"}, start_new_session=True)
        except OSError as error:
            print(f"build-slot: {command[0]}: {error.strerror}", file=sys.stderr)
            return 127
        group["pgid"] = child.pid
        # A stop that landed while the command was being started reaches its group now.
        for signum in pending:
            signal_group(signum)
        name_group(directory, holder, child.pid)
        bound = None if args.max_minutes is None else time.monotonic() + MINUTE * args.max_minutes
        try:
            status = child.wait(timeout=None if bound is None else max(0, bound - time.monotonic()))
        except subprocess.TimeoutExpired:
            timed_out = True
            print(f"build-slot: {args.max_minutes} min passed; stopping the command", file=sys.stderr)
            signal_group(signal.SIGTERM)
            try:
                child.wait(timeout=KILL_GRACE_SECONDS)
            except subprocess.TimeoutExpired:
                pass
            signal_group(signal.SIGKILL)  # what the command started, too, whether or not it has exited
            status = child.wait()
        else:
            signal_group(signal.SIGKILL)  # anything the command left running in its group would outlive the slot
    finally:
        release(directory, holder)
    if timed_out:
        return TIMED_OUT
    return 128 - status if status < 0 else status


def name_group(directory, holder, pgid):
    """Records the command's group in this run's record, so the slot is judged held while that group lives."""
    while True:
        with Locked(directory) as lock:
            current = read(directory)
            if not is_mine(current, holder):
                return
            current["holder"]["pgid"] = pgid
            if lock.valid():
                write(directory, current)
                return


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="cmd", required=True)
    sub.add_parser("status", help="who holds the slot, for what, and for how long; exits 75 while it's held")
    for name, text in (("acquire", "claim the slot until release or expiry"), ("renew", "extend your claim"),
                       ("release", "drop your claim")):
        command = sub.add_parser(name, help=text)
        command.add_argument("--holder-pid", type=int, help="the process the claim belongs to (default: $CLAUDE_PID)")
        command.add_argument("--name", help="your name, as peers address you")
        if name in ("acquire", "renew"):
            command.add_argument("--minutes", type=int, required=True, help="how long the claim lasts, from now")
        if name == "acquire":
            command.add_argument("--purpose", required=True, help="who and what, e.g. 'iris-dev-2: #1528 gate'")
            command.add_argument("--wait", type=int, default=0, help="keep retrying for up to this many seconds")
    run = sub.add_parser("run", help="hold the slot while a command runs")
    run.add_argument("--purpose", required=True, help="who and what, e.g. 'pilot-dev-1: gate'")
    run.add_argument("--name", help="your name, as peers address you")
    run.add_argument("--wait", type=int, default=0, help="keep retrying for up to this many seconds")
    run.add_argument("--max-minutes", type=int, help="stop the command and release once it has run this long")
    run.add_argument("command", nargs=argparse.REMAINDER, help="-- then the command")
    args = parser.parse_args()
    for bound in ("minutes", "max_minutes"):
        if getattr(args, bound, None) is not None and getattr(args, bound) <= 0:
            parser.error(f"--{bound.replace('_', '-')} must be positive")
    if getattr(args, "wait", 0) < 0:
        parser.error("--wait must not be negative")
    try:
        directory = slot_dir()
        return {"status": cmd_status, "acquire": cmd_acquire, "renew": cmd_renew, "release": cmd_release,
                "run": cmd_run}[args.cmd](args, directory)
    except Unreachable as error:
        print(f"build-slot: slot unreachable: {error}", file=sys.stderr)
        return UNREACHABLE


if __name__ == "__main__":
    sys.exit(main())
