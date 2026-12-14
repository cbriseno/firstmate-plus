#!/usr/bin/env python3
"""Preflight the destinations shared by a marked lab's watcher and cleaner."""

import os
from pathlib import Path
import re
import stat
import sys
import time

WAKE_QUEUE_LOCK = "state/.wake-queue.lock"
# fm_lock_owner_dir's mktemp -d suffix: six or more portable filename characters.
OWNER_SUFFIX = re.compile(r"\.owner\.[A-Za-z0-9]{6,}")
SNAPSHOT_ATTEMPTS = 10


def check(home, label, value, expected=None):
    if not value:
        return
    path = Path(value).resolve()
    if home not in path.parents or (expected is not None and path != expected):
        raise ValueError(f"{label} points outside its lab destination: {value}")


def same_entry(left, right):
    return (left.st_dev, left.st_ino, left.st_mode) == (right.st_dev, right.st_ino, right.st_mode)


def read_pid_record(path, expected):
    """Read a regular file without following a link or blocking on a special file."""
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        if not same_entry(os.fstat(fd), expected):
            return None
        return os.read(fd, 64)
    finally:
        os.close(fd)


def held_lock_snapshot(entry):
    """Return True when one consistent snapshot shows the lock unheld or held in
    fm_lock_try_create's layout, None when the record changed while it was read,
    and raise ValueError for any other layout."""
    try:
        link = os.lstat(entry)
    except FileNotFoundError:
        return True
    if not stat.S_ISLNK(link.st_mode):
        raise ValueError
    target = os.readlink(entry)
    owner = Path(target)
    # The producer links the absolute physical sibling `pwd -P` named, so the
    # literal target must already be that path: no relative, alias or `..` form.
    if (str(owner) != target or owner.parent != entry.parent
            or not owner.name.startswith(entry.name)
            or not OWNER_SUFFIX.fullmatch(owner.name[len(entry.name):])):
        raise ValueError
    try:
        ownerdir = os.lstat(owner)
        if (not stat.S_ISDIR(ownerdir.st_mode) or ownerdir.st_uid != os.getuid()
                or ownerdir.st_mode & 0o077):
            raise ValueError
        pid = os.lstat(owner / "pid")
        if not stat.S_ISREG(pid.st_mode) or pid.st_uid != os.getuid():
            raise ValueError
        record = read_pid_record(owner / "pid", pid)
        # Re-read the whole chain so a successor cannot pass on its predecessor's evidence.
        if (record is None or os.readlink(entry) != target
                or not same_entry(os.lstat(entry), link)
                or not same_entry(os.lstat(owner), ownerdir)):
            return None
    except FileNotFoundError:
        return None
    if not re.fullmatch(rb"[1-9][0-9]*\n?", record):
        raise ValueError
    return True


def check_wake_queue_lock(home):
    """A held stock queue lock is a link to its owner directory, not the entry
    itself. Accept only the producer's own record; liveness, contention and
    reclamation stay with the fm_lock_* functions that own them."""
    entry = home / WAKE_QUEUE_LOCK
    if not entry.is_symlink():
        check(home, WAKE_QUEUE_LOCK, entry, entry)
        return
    for _ in range(SNAPSHOT_ATTEMPTS):
        try:
            if held_lock_snapshot(entry):
                return
        except (OSError, ValueError):
            break
        time.sleep(0.05)
    raise ValueError(f"{WAKE_QUEUE_LOCK} points outside its lab destination: {entry}")


def validate(home, code):
    if (home / ".fm-lab-home").is_symlink():
        raise ValueError("the lab marker must be a local file")
    for name in ("state", "config", "data", "projects"):
        expected = home / name
        check(home, name, expected, expected)
        check(home, f"FM_{name.upper()}_OVERRIDE", os.getenv(f"FM_{name.upper()}_OVERRIDE"), expected)
        check(home, name.upper(), os.getenv(name.upper()), expected)
    # The root override names the code or the home itself.
    if os.getenv("FM_ROOT_OVERRIDE") and Path(os.environ["FM_ROOT_OVERRIDE"]).resolve() not in (code, home):
        check(home, "FM_ROOT_OVERRIDE", os.environ["FM_ROOT_OVERRIDE"])
    for name in (
        "FM_WAKE_QUEUE", "FM_WAKE_QUEUE_LOCK", "FM_DIAGNOSTICS_HOME",
        "FM_PROCEVENT_CLAIM_ROOT", "FM_REMOTE_JOB_STATE_ROOT", "FM_NOTIFICATION_COMMAND_FILE",
        "FM_PUBLIC_FOLLOWUP_PRIMARY_HOME", "TASKS_AXI_FILE",
    ):
        check(home, name, os.getenv(name))
    for name in (
        "tmp", ".profile", ".profile/config", ".profile/data", ".profile/state",
        ".profile/cache", ".profile/runtime", "state/diagnostics",
        "state/.wake-queue", "state/procevent-claims",
        "state/.cleanup.lock", "state/cleanup-last.log",
        "config/watch.env", "config/x-mode.env", "config/notification-command.json",
        "config/cleanup-temp-patterns", "data/backlog.md",
    ):
        check(home, name, home / name, home / name)
    check_wake_queue_lock(home)
    for value in os.environ["FM_CLEANUP_TEMP_ROOTS"].split(os.pathsep):
        if not value:
            raise ValueError("FM_CLEANUP_TEMP_ROOTS contains an empty entry")
        check(home, "FM_CLEANUP_TEMP_ROOTS", value)


if __name__ == "__main__":
    try:
        validate(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve())
    except (OSError, RuntimeError, ValueError) as error:
        sys.exit(f"lab isolation: {error}")
