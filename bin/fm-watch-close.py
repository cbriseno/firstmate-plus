#!/usr/bin/env python3
"""Keep one automatic teardown under supervision across completion handoffs.

The pass's ordinary PID lock cannot cover its own sudden death. A kernel
lock follows the close until its private process group has been stopped.
Only the process that created that group can signal it. The next pass can
probe the lock and defer, including while an orphan is being reaped.
"""

import fcntl
import os
from pathlib import Path
import signal
import stat
import subprocess
import sys
import tempfile
import time


def owns(path, pid):
    try:
        return path.read_text().strip() == str(pid)
    except OSError:
        return False


def run(state, guard, parent, watcher, limit, grace, args):
    if (min(parent, watcher, limit, grace) < 1 or args[-4:-2] != ["--watcher-close", str(watcher)]
            or len(args) not in (5, 6) or args[1:-4] not in ([], ["--landed"])):
        return 125
    interrupted = False

    def stop(*_):
        nonlocal interrupted
        interrupted = True

    for sig in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, stop)
    # A process-group shutdown of the watcher must leave the supervisor
    # alive to finish retiring its child, even if the pass gets SIGKILL.
    if os.getpgrp() != os.getpid():
        os.setsid()
    # Publish the guard before checking the pass again. A successor either
    # sees the guard or has already displaced this pass before it launches.
    os.write(guard, f"{os.getpid()}\n".encode())
    watch = state / ".watch.lock/pid"
    if (os.getppid() != parent or not owns(state / ".watch-worker-completion.lock/pid", parent)
            or not owns(watch, watcher) or interrupted):
        return 75

    # A descendant inheriting stdout must never keep Bash's capture pipe open.
    with tempfile.TemporaryFile() as output:
        child = subprocess.Popen(["bash", Path(__file__).with_name("fm-teardown.sh"), *args],
                                 start_new_session=True, pass_fds=(guard,), stdin=subprocess.DEVNULL,
                                 stdout=output, stderr=subprocess.STDOUT)
        deadline = time.monotonic() + limit
        lost = None
        try:
            while True:
                try:
                    status = child.wait(timeout=0.25)
                    output.seek(max(0, output.tell() - 8192))
                    sys.stdout.buffer.write(output.read(8192))
                    return status if status >= 0 else 128 - status
                except subprocess.TimeoutExpired:
                    now = time.monotonic()
                if os.getppid() != parent or interrupted:
                    reason = "completion owner exited"
                    break
                if lost is None:
                    try:
                        os.kill(watcher, 0)
                    except ProcessLookupError:
                        lost = now
                    if not owns(watch, watcher):
                        lost = now
                # Let an admitted close finish through ordinary watcher turnover.
                if lost is not None and now >= lost + grace:
                    reason = "watcher retired"
                    break
                if now >= deadline:
                    reason = "deadline exceeded"
                    break
            # Retain a fault even if the receiving pass was killed outright.
            with tempfile.NamedTemporaryFile(mode="w", dir=state, delete=False) as record:
                record.write(f"{args[0]} ({reason})\n")
            os.replace(record.name, state / ".watch-worker-close.interrupted")
            return 124
        finally:
            if child.returncode is None:
                # Keep the leader unreaped through escalation so its numeric
                # group ID cannot be recycled while we still intend to signal it.
                for sig in (signal.SIGTERM, signal.SIGKILL):
                    try:
                        os.killpg(child.pid, sig)
                    except ProcessLookupError:
                        break
                    if sig == signal.SIGTERM:
                        time.sleep(grace)
                try:
                    child.wait(timeout=grace)
                except subprocess.TimeoutExpired:
                    # A task in an uninterruptible system call still holds
                    # the inherited guard. A successor must defer to it.
                    pass


def main():
    state = Path(os.environ["FM_STATE_OVERRIDE"])
    guard = os.open(state / ".watch-worker-close.guard", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    try:
        info = os.fstat(guard)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or info.st_nlink != 1:
            return 125
        try:
            fcntl.flock(guard, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return 75
        os.ftruncate(guard, 0)
        if sys.argv[1:] == ["--available"]:
            return 0
        status = run(state, guard, *map(int, sys.argv[1:5]), sys.argv[5:])
        if status != 124:
            os.ftruncate(guard, 0)
            fcntl.flock(guard, fcntl.LOCK_UN)
        # After interruption, close only our descriptor. The kernel drops
        # this lock when the last inheriting teardown process actually exits.
        return status
    finally:
        os.close(guard)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError):
        sys.exit(125)
