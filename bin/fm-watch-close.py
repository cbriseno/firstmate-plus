#!/usr/bin/env python3
"""Supervise one automatic teardown per home for completion and archive jobs.

The pass's ordinary PID lock cannot cover its own sudden death. A kernel
lock follows the close until its private process group has been stopped.
Only the process that created that group can signal it. The next pass can
probe the lock and defer, including while an orphan is being reaped.

The archive caller supplies --archive ARCHIVER_PID before the direct parent,
optional watcher (0 when unbound), timeout, grace, and exact preserve request.
Exit 76 tells the archiver its guarded attempt could not start, distinct from
the teardown's own exit 75 when a branch save cannot preserve the full state.
"""

import fcntl
import os
from pathlib import Path
import re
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


def exhausted_allocation(state, launcher, limit):
    """Do not renew a full teardown budget for every refused pool slot.

    Only a reclaim launched by the current task-set owner can defer here.
    Never interrupt an admitted close or modify the allocator's lock.
    """
    lock = state / ".task-set.lock"
    owner = lock / "pid"
    if not owns(owner, launcher):
        return False
    try:
        return ((lock / "role").read_text().strip() == "task-spawn"
                and time.time() - owner.stat().st_mtime >= limit and owns(owner, launcher))
    except OSError:
        return False


def run(state, guard, parent, watcher, limit, grace, args, archive):
    if min(parent, limit, grace) < 1 or watcher < 0:
        return 125
    if archive is not None:
        if (archive < 1 or len(args) != 7 or args[1:4] != ["--preserve", "--legacy-record", "--preserve-if"]
                or args[4] not in ("parked", "reconcile") or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]*", args[0])):
            return 125
        # Reconciliation runs in a subshell. Its immediate PID can outlive
        # the archiver, so pin both and the kernel birth identity of the owner.
        from fm_codex_process import process_info
        if parent != archive and process_info(parent)[0] != archive:
            return 76
        identity = process_info(archive)
        if not watcher and exhausted_allocation(state, identity[0], limit):
            print("deferred: the allocation reached its automatic close budget", file=sys.stderr)
            return 76
    elif (not watcher or args[-4:-2] != ["--watcher-close", str(watcher)]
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
    if (os.getppid() != parent or interrupted or (watcher and not owns(watch, watcher))
            or (archive is None and not owns(state / ".watch-worker-completion.lock/pid", parent))):
        return 75 if archive is None else 76

    # A different watcher cannot inherit a turn. Only maintenance started
    # by the waiting watcher yields. An interactive reclaim has no watcher.
    pending = state / ".watch-worker-completion.waiting"
    if (archive is not None and watcher and not pending.is_symlink()
            and pending.is_file() and owns(pending, watcher)):
        return 76

    # A descendant inheriting stdout must never keep Bash's capture pipe open.
    with tempfile.TemporaryFile() as output:
        child = subprocess.Popen(["bash", Path(__file__).with_name("fm-teardown.sh"), *args],
                                 start_new_session=True, pass_fds=(guard,), stdin=subprocess.DEVNULL,
                                 stdout=output, stderr=subprocess.STDOUT)
        deadline = time.monotonic() + limit
        stopped = False
        lost = None
        try:
            while True:
                # Popen.wait ignores a stopped shell. Observe the child we
                # created directly and keep its process group pinned until
                # escalation finishes. A stopped close must never resume a
                # half-finished checkout operation or become a refusal.
                seen, event = os.waitpid(child.pid, os.WUNTRACED | os.WNOHANG)
                if seen:
                    if os.WIFSTOPPED(event):
                        stopped = True
                        reason = "teardown stopped"
                        break
                    status = child.returncode = os.waitstatus_to_exitcode(event)
                    output.seek(max(0, output.tell() - 8192))
                    sys.stdout.buffer.write(output.read(8192))
                    return status if status >= 0 else 128 - status
                now = time.monotonic()
                if os.getppid() != parent or interrupted:
                    reason = "close owner exited"
                    break
                if archive is not None:
                    try:
                        current = process_info(archive)
                    except (ValueError, OSError):
                        current = None
                    if current != identity:
                        reason = "archive owner exited"
                        break
                if watcher and lost is None:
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
                time.sleep(min(0.25, deadline - now))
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
                        time.sleep(min(grace, max(0, deadline - time.monotonic())) if stopped else grace)
                try:
                    child.wait(timeout=grace)
                except subprocess.TimeoutExpired:
                    # A task in an uninterruptible system call still holds
                    # the inherited guard. A successor must defer to it.
                    pass


def main():
    state = Path(os.environ["FM_STATE_OVERRIDE"])
    command = sys.argv[1:]
    archive = None
    if command[:1] == ["--archive"]:
        if len(command) != 13:
            return 125
        archive = int(command[1])
        command = command[2:]
    guard = os.open(state / ".watch-worker-close.guard", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    try:
        info = os.fstat(guard)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or info.st_nlink != 1:
            return 125
        try:
            fcntl.flock(guard, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            # Teardown itself uses 75 for a failed preservation check, which
            # may permit an archive fallback. Guard contention never does.
            return 75 if archive is None else 76
        os.ftruncate(guard, 0)
        if command == ["--available"]:
            return 0
        parent, watcher, bound, grace, *args = command
        limit = int(bound) if re.fullmatch(r"[1-9][0-9]{0,4}", bound) else 300
        status = run(state, guard, int(parent), int(watcher), limit, int(grace), args, archive)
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
    except (ImportError, OSError, ValueError):
        sys.exit(125)
