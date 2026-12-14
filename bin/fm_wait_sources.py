"""Read the current admission queues without refreshing or pruning them."""
import os
from pathlib import Path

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


def observed_waits(state, now, remote=None, live=None):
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
