"""Read the current admission queues without refreshing or pruning them."""
import os
from pathlib import Path
import stat

import fm_governor
from fm_owned_wait import rows
import fm_test_progress


def governor_waits(state, now, live=None):
    if live is None:
        live = fm_governor.live_unit_records(fm_governor.governor_dir(), now)
    for unit in live:
        if unit.get("state") != "queued":
            continue
        owner_state = unit.get("owner_state")
        owner = unit.get("owner")
        # Older, already queued units have the task owner but no home field.
        if owner_state:
            if Path(owner_state) != state.resolve():
                continue
        elif not owner or Path(owner).name != owner or not (state / f"{owner}.meta").is_file():
            continue
        begin = unit["queued_at"]
        wait = unit.get("wait") or {
            "since": begin, "cause_since": begin, "revision": unit["id"],
            "cause": "queued for machine governor admission (no verdict recorded yet)",
        }
        # Interpret the same records even when the holder predates this watcher.
        action = fm_governor.wait_notification_action(wait["cause"])
        if action:
            wait = dict(wait, notification_action=action)
        yield "governor", unit["id"], wait


def home_index_wait(home):
    # A linked worktree owns the index in its own admin directory. Inspect
    # only metadata, never the pending index contents or a lock's target.
    admin = home / ".git"
    try:
        mode = admin.lstat().st_mode
        if stat.S_ISREG(mode):
            with admin.open("rb") as f:
                pointer = f.readline(8193).rstrip(b"\r\n")
            if not pointer.startswith(b"gitdir: ") or not 8 < len(pointer) <= 8192:
                return
            admin = home / os.fsdecode(pointer[8:])
        elif not stat.S_ISDIR(mode):
            return
        lock = (admin / "index.lock").lstat()
    except (OSError, ValueError):
        return
    # Age indicates a blockage, not abandonment. Git may still be running.
    # The same lock survives a watcher restart. A replacement gets a new page.
    yield "git-index", "home", {
        "since": lock.st_mtime, "cause_since": lock.st_mtime,
        "revision": f"{lock.st_dev}:{lock.st_ino}:{lock.st_ctime_ns}",
        "cause": ("home index.lock is still present, owner=firstmate. "
                  "Check for a live Git writer and retry the home update after the lock clears. "
                  "Preserve the lock if ownership is uncertain"),
    }


def observed_waits(state, now, remote=None, live=None):
    yield from home_index_wait(Path(os.environ.get("FM_HOME") or state.parent))
    yield from rows(state)
    yield from governor_waits(state, now, live)
    if remote is None:
        locks = Path(os.environ.get("FM_TEST_LOCK_DIR", "/tmp"))
        remote = fm_test_progress.remote_attempts(state, locks)
    for item in remote:
        if item["phase"] in ("connecting", "queued"):
            yield "remote-test", item["label"], {
                "since": item["attached_since"], "cause_since": item["phase_since"],
                "revision": item["identity"] + ":" + item["phase"],
                "cause": {"connecting": "waiting for the remote test host to attach",
                          "queued": "remote test host: all CPU slots are occupied"}[item["phase"]],
            }
