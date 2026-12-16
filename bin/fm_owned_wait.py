"""Time Firstmate-owned waits independently of admission and retries.

Each producer identifies its waiting episode, records the observed cause, and
clears it on recovery. Queue age survives cause changes. A page identifies the
current notification action, defaulting to the cause revision within the episode.
Page receipts survive watcher restarts.
FM_OWNED_WAIT_SECS sets the page deadline (default 900 seconds).
"""
import hashlib
import json
import os
from pathlib import Path
import re
import sys
import tempfile
import time
import uuid


def bound(kind=None):
    value = os.environ.get("FM_OWNED_WAIT_SECS", os.environ.get("FM_READY_STALL_SECS", "900"))
    seconds = int(value) if re.fullmatch(r"[0-9]{1,9}", value) else 900
    # A home index lock can block every delivery. Leave time for triage
    # inside the usual 15-minute response window.
    return min(seconds, 600) if kind == "git-index" else seconds


def read(path, default=None):
    try:
        with path.open(encoding="utf-8") as handle:
            return json.load(handle)
    except (OSError, ValueError):
        return default


def write(path, value):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=path.parent,
                                     prefix=".pending-", delete=False) as handle:
        tmp = Path(handle.name)
        try:
            json.dump(value, handle)
            handle.close()
            tmp.replace(path)
        finally:
            tmp.unlink(missing_ok=True)


def cause_identity(cause):
    # Compare the capacity constraint without fluctuating readings, while
    # retaining the exact recorded verdict for the primary.
    capacity = cause.partition("does not admit another lane: ")[2] or cause
    parts = capacity.split("; ")
    measured = ("cpu:", "memory:", "disk:", "load:", "full:")
    if all(part.startswith(measured + ("machine:", "launch:", "pressure", "captain reserve:",
                                        "general pause:")) for part in parts):
        return "; ".join(part.split(":", 1)[0] if part.startswith(measured) else part for part in parts)
    return cause


def recorded(previous, identity, cause, now, since=None):
    if not previous or previous["identity"] != identity:
        previous = {"identity": identity, "since": min(now, since or now)}
    if not cause:
        cause = previous.get("cause", "resume attempt pending")
    if previous.get("cause") is not None and cause_identity(previous["cause"]) == cause_identity(cause):
        return previous
    return dict(previous, cause=cause, cause_since=now, revision=uuid.uuid4().hex)


def observe(state, kind, key, identity, cause, since=None):
    path = state / "owned-waits" / kind / key
    previous = read(path)
    if kind == "resume" and since is not None:
        try:
            since = max(since, (state / f"{key}.parked").stat().st_mtime)
        except OSError:
            return
    current = recorded(previous, identity, cause, time.time(), since)
    if current != previous:
        write(path, current)


def clear(state, kind, key):
    (state / "owned-waits" / kind / key).unlink(missing_ok=True)


def dispatch(state):
    seen = set()
    for line in sys.stdin:
        task, cause = line.rstrip("\n").split("\t", 1)
        seen.add(task)
        legacy = state / f".ready-stall-{task}"
        try:
            since = int(legacy.read_text())
        except (OSError, ValueError):
            since = None
        observe(state, "dispatch", task, task, cause, since)
        legacy.unlink(missing_ok=True)
    for path in (state / "owned-waits" / "dispatch").glob("*"):
        if not path.name.startswith(".") and path.name not in seen:
            path.unlink(missing_ok=True)


def rows(state):
    base = state / "owned-waits"
    for kind in ("dispatch", "resume", "dispatch-view"):
        for path in sorted((base / kind).glob("*")):
            if path.name.startswith("."):
                continue
            task = path.name
            if kind == "dispatch" and (state / f"{task}.meta").is_file():
                continue
            if item := read(path):
                if kind == "resume":
                    try:
                        park = dict(line.split("=", 1) for line in
                                    (state / f"{task}.parked").read_text().splitlines() if "=" in line)
                    except OSError:
                        continue
                    if park.get("park_phase") != "parked" or (
                            item["identity"].partition(":")[0] != park.get("spawn_gen", "")):
                        continue
                yield kind, task, item


def page_key(kind, task, revision):
    fingerprint = hashlib.sha256(f"{task}:{revision}".encode()).hexdigest()[:24]
    label = {'dispatch': 'ready-stall', 'dispatch-view': 'ready-work-view'}.get(kind, kind)
    return f"firstmate-fault:{label}:{fingerprint}"


def snapshot(state, waits, now, *, previous_keys=None):
    receipts = state / "owned-waits" / "paged"
    result = []
    for kind, task, item in waits:
        age = max(0, int(now - item["since"]))
        cause_age = max(0, int(now - item["cause_since"]))
        action = item.get("notification_action")
        key = page_key(kind, task, f"action:{action}" if action else item["revision"])
        paged = (receipts / key).is_file()
        if action and not paged:
            previous_key = page_key(kind, task, item["revision"])
            paged = (receipts / previous_key).is_file()
            if previous_keys is not None:
                previous_keys[key] = previous_key
        limit = bound(kind)
        result.append({"kind": kind, "id": task, "cause": item["cause"], "age_s": age,
                       "cause_age_s": cause_age, "bound_s": limit, "overdue": age >= limit,
                       "page_key": key, "paged": paged})
    return result


def desktop_resume_notices(waits):
    """One alert for one host constraint. Preserve each worker's own ledger and clock."""
    group = [row for row in waits if row["kind"] == "resume" and row["overdue"]
             and row["cause"] == ("deferred: machine: desktop CPU budget in use; task "
                                  + row["id"] + " stays parked and will be retried")]
    if len(group) < 2:
        return waits
    head = min(group, key=lambda row: (-row["age_s"], row["id"]))
    others = {row["page_key"] for row in group if row is not head}
    summary = dict(head, cause=f'{head["cause"]} ({len(others)} more parked workers share the desktop CPU limit)')
    return [summary if row is head else row for row in waits if row["page_key"] not in others]


def main():
    state = Path(sys.argv[1])
    action, *args = sys.argv[2:]
    if action == "observe":
        kind, key, identity, cause, *stamp = args
        observe(state, kind, key, identity, cause, int(stamp[0]) if stamp else None)
    elif action == "clear":
        clear(state, *args)
    elif action == "dispatch":
        dispatch(state)
    elif action == "pages":
        now = time.time()
        previous_keys = {}
        if args == ["dispatch"]:
            waits = snapshot(state, (row for row in rows(state) if row[0].startswith("dispatch")), now)
        elif args:
            return 2
        else:
            # Only the full scan can prove a page receipt is obsolete.
            from fm_wait_sources import observed_waits
            waits = snapshot(state, observed_waits(state, now), now, previous_keys=previous_keys)
            current = {item["page_key"] for item in waits}
            upgraded = {previous: key for key, previous in previous_keys.items()}
            for path in (state / "owned-waits" / "paged").glob("firstmate-fault:*"):
                if path.name in upgraded:
                    path.replace(path.with_name(upgraded[path.name]))
                elif path.name not in current:
                    path.unlink(missing_ok=True)
        for item in desktop_resume_notices(waits):
            if item["overdue"] and not item["paged"]:
                if item["kind"] == "dispatch":
                    reason = (f'ready work has not launched: {item["id"]} '
                              f'({item["age_s"] // 60} min; {item["cause"]})')
                elif item["kind"] == "dispatch-view":
                    reason = f'ready-work view has failed: {item["cause"]}'
                else:
                    reason = f'{item["kind"]} wait for {item["id"]}: {item["cause"]}'
                reason += f' (wait {item["age_s"]}s; current cause {item["cause_age_s"]}s)'
                key = item["page_key"]
                fields = [key, " ".join(reason.splitlines()).replace("\t", " ")]
                if key in previous_keys:
                    fields.append(previous_keys[key])
                print(*fields, sep="\t")
    else:
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
