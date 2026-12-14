#!/usr/bin/env python3
"""Retire orphaned watcher state during the obligations sweep.

Usage: fm-watch-state-sweep.py STATE QUEUE (live window keys, one per stdin line)
The singleton watcher supplies its recorded window keys. The sweep owns only
the file families below. Queue rows, capture receipts and lock directories
remain with their existing owners.
"""

import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import time


# The per-window bookkeeping written by fm-watch.sh via window_key.
WINDOW_PREFIXES = tuple(f".{name}-" for name in (
    "hash", "count", "stale", "stale-since", "churn-since", "paused",
    "paused-rechecked", "paused-resurfaced", "paused-resumed", "dead-reported",
    "wedge-escalations", "wedge-permanent", "wedge-terminal-queued",
    "wedge-rollback-failed", "writing-since", "writing-resurfaced",
    "validating-since", "validating-resurfaced", "waiting-resurfaced",
    "guard-deferrals",
))
SEEN_PREFIX = ".seen-procevent-"
# Superseded by the ordinary ready-work selection. These files are watcher
# bookkeeping; the hold and its date belong to the backlog.
RETIRED_PREFIXES = (".future-hold-", ".obligation-future-", ".deadline-pending-future-")
EVENT_KEY = re.compile(rb"procevent:[A-Za-z0-9_-][A-Za-z0-9._-]{0,63}:[A-Za-z0-9._:-]+")
RESULT_KEY = re.compile(rb"procevent:([^:]+):([0-9]+)")
HEX = re.compile(r"(?:[0-9a-f]{2})+")
TEMP_AGE = 86400
TEMP_WRITERS = {
    ".inactive-outcome-reconcile": b"fm-inactive-reconcile.sh",
    ".watch-arm-output": b"fm-watch-arm.sh",
    ".status-presentation.prepared": b"fm-wake-drain.sh",
    ".claude-autoarm-output": b"fm-claude-stop-autoarm.sh",
}
DOWNTIME_TEMP = ".watcher-down.tmp"
CURSOR_TEMP = ".status-presentation-cursor.tmp"
TEMP_NAME = re.compile(
    r"(" + "|".join(map(re.escape, (*TEMP_WRITERS, DOWNTIME_TEMP, CURSOR_TEMP)))
    + r")\.([A-Za-z0-9]{6}|[1-9][0-9]{0,9}(?:\.[A-Za-z0-9]{6})?)"
)


def queued_events(queue):
    """Read one snapshot. An unreadable queue cannot prove a receipt obsolete."""
    try:
        with queue.open("rb") as stream:
            return {fields[3] for line in stream
                    if len(fields := line.split(b"\t", 4)) == 5 and fields[2] == b"check"}
    except FileNotFoundError:
        return set()


def file_info(path):
    try:
        return path.lstat()
    except FileNotFoundError:
        return None


def receipt_expired(name, state, queued):
    encoded = name[len(SEEN_PREFIX):]
    if not HEX.fullmatch(encoded):
        return False
    key = bytes.fromhex(encoded)
    if not EVENT_KEY.fullmatch(key) or key in queued:
        return False
    result = RESULT_KEY.fullmatch(key)
    if result is None:
        # Diagnostic episodes have a separate producer-side receipt. This
        # receipt prevents repeat surfacing only while their row is queued.
        return True
    inbox = state / "procevent-inbox"
    basename = b".".join(result.groups()).decode("ascii")
    capture = file_info(inbox / f"{basename}.result")
    if capture is None:
        return True
    handled = file_info(inbox / f"{basename}.handled")
    # A pending capture can be announced again even with no queued row yet.
    return handled is not None and stat.S_ISREG(handled.st_mode)


def legacy_writer_starts():
    """Find the oldest possible live owner of each legacy random name.

    The old name has no PID. A producer started after a file's last write
    cannot have created it. An unavailable process snapshot defers this
    class until the next sweep. Both BSD and procps expose [[days-]hh:]mm:ss.
    """
    now = time.time()
    scan = subprocess.run(["ps", "-A", "-ww", "-o", "etime=", "-o", "args="],
                          stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                          check=True, timeout=0.75)
    starts = dict.fromkeys(TEMP_WRITERS.values(), now)
    for line in scan.stdout.splitlines():
        fields = line.split(None, 1)
        if len(fields) != 2:
            continue
        elapsed, command = fields
        for writer in starts:
            if writer not in command:
                continue
            if not re.fullmatch(rb"(?:[0-9]+-)?(?:[0-9]+:)?[0-9]+:[0-9]+", elapsed):
                starts[writer] = float("-inf")
                continue
            days, sep, clock = elapsed.partition(b"-")
            seconds = int(days) * 86400 if sep else 0
            seconds += sum(int(part) * 60 ** index for index, part in
                           enumerate(reversed((clock if sep else days).split(b":"))))
            starts[writer] = min(starts[writer], now - seconds - 2)
    return starts


def pid_gone(pid):
    try:
        os.kill(int(pid), 0)
    except ProcessLookupError:
        return True
    except (PermissionError, OverflowError):
        pass
    return False


def temp_expired(state, family, token, mtime, legacy_starts):
    if family == CURSOR_TEMP:
        return token.isascii() and token.isdecimal() and not token.startswith("0") and pid_gone(token)
    if "." in token:
        return pid_gone(token.split(".", 1)[0])
    if len(token) != 6:
        return False
    if family == DOWNTIME_TEMP:
        # All legacy writes of this name hold the recovery-marker lock.
        return file_info(state / ".watcher-down.lock") is None
    return mtime < legacy_starts.get(TEMP_WRITERS[family], float("-inf"))


def sweep(state, queue, live_windows):
    cutoff = time.time() - TEMP_AGE
    queued = None
    legacy_starts = None
    with os.scandir(state) as entries:
        for entry in entries:
            name = entry.name
            temp = TEMP_NAME.fullmatch(name)
            if not (temp or name.startswith((SEEN_PREFIX, *RETIRED_PREFIXES, *WINDOW_PREFIXES))):
                continue
            path = Path(entry.path)
            try:
                if not entry.is_file(follow_symlinks=False):
                    continue
                if temp:
                    info = entry.stat(follow_symlinks=False)
                    if info.st_mtime > cutoff:
                        continue
                    family, token = temp.groups()
                    if family in TEMP_WRITERS and "." not in token and legacy_starts is None:
                        try:
                            legacy_starts = legacy_writer_starts()
                        except (OSError, subprocess.SubprocessError):
                            legacy_starts = {}
                    if not temp_expired(state, family, token, info.st_mtime, legacy_starts):
                        continue
                    # A concurrent writer may have replaced or refreshed the
                    # pathname while we checked ownership.
                    if (current := path.lstat()) != info or current.st_ctime_ns != info.st_ctime_ns:
                        continue
                elif name.startswith(SEEN_PREFIX):
                    if queued is None:
                        queued = queued_events(queue)
                    if not receipt_expired(name, state, queued):
                        continue
                elif any(name.startswith(prefix) and name[len(prefix):] in live_windows
                         for prefix in WINDOW_PREFIXES):
                    continue
                path.unlink()
            except FileNotFoundError:
                continue


if __name__ == "__main__":
    sweep(Path(sys.argv[1]), Path(sys.argv[2]), set(sys.stdin.read().splitlines()))
