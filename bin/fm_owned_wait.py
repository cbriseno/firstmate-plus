"""Time Firstmate-owned waits independently of admission and retries.

Each producer identifies its waiting episode, records the observed cause, and
clears it on recovery. Queue age survives cause changes. A confirmed resume
deferral must itself reach the deadline before it can page. Other waits still
use the episode age. A page identifies the current notification action,
defaulting to the cause revision within the episode. Receipts survive restarts.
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


def observe(state, kind, key, identity, cause, since=None, exit_status=None):
    path = state / "owned-waits" / kind / key
    previous = read(path)
    if kind == "resume" and since is not None:
        try:
            since = max(since, (state / f"{key}.parked").stat().st_mtime)
        except OSError:
            return
    now = time.time()
    current = recorded(previous, identity, cause, now, since)
    if exit_status is not None:
        current = dict(current, exit_status=exit_status)
        if previous and previous["identity"] == identity:
            old_reason = resume_deferral(key, previous)
            new_reason = resume_deferral(key, current)
            if new_reason and new_reason == old_reason:
                # The inbox sender adds a delivery receipt. Direct retries
                # keep the cause clock and page from the same admission gate.
                current.update(cause_since=previous["cause_since"], revision=previous["revision"])
            elif new_reason != old_reason and current["revision"] == previous["revision"]:
                current.update(cause_since=now, revision=uuid.uuid4().hex)
    elif current is not previous:
        current.pop("exit_status", None)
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


def _worker_identity(path):
    """Read the current park phase and the unique fields that bind its worker."""
    if path.is_symlink() or not path.is_file():
        return {}
    fields = {}
    try:
        with path.open(encoding="utf-8") as stream:
            for line in stream:
                name, sep, value = line.rstrip("\n").partition("=")
                if not sep or name not in ("park_phase", "spawn_gen", "window", "worktree"):
                    continue
                # The controller appends the final phase to the checkpoint.
                if name != "park_phase" and name in fields:
                    return {}
                fields[name] = value
    except (OSError, UnicodeError):
        return {}
    return fields


def resume_diagnostic(task, cause):
    """Extract the single control verdict through the send and preflight output."""
    lines = cause.splitlines()
    if lines and re.fullmatch(
        rf"deferred: {re.escape(task)} will resume when capacity is available; "
        rf"response saved at /[^\r\n]*/{re.escape(task)}\.inbox/[^/\r\n]+\.msg", lines[-1]
    ):
        lines.pop()
    if lines and all(line == '{"allowed": true}' or line.startswith(
            (f"resume {task} chat=", f"resume-fallback {task}: ")) for line in lines[:-1]):
        return lines[-1]
    return ""


def resume_machine_deferral(task, item):
    # Older records lack a status and carry only the exact controller verdict.
    if item.get("exit_status", 75) != 75:
        return None
    match = re.fullmatch(r"deferred: machine: ([^;\r\n]+); task " + re.escape(task)
                         + r" stays parked and will be retried", resume_diagnostic(task, item["cause"]))
    return match[1] if match else None


def resume_deferral(task, item):
    """Recognize a controller verdict that leaves a confirmed park retryable."""
    if item.get("exit_status", 75) != 75:
        return None
    reason = resume_machine_deferral(task, item)
    if reason:
        from fm_governor import wait_notification_action
        if reason in ("memory kept for the owner", "critical memory contention", "desktop CPU budget in use"):
            return reason
        return reason if wait_notification_action(reason) else None
    diagnostic = resume_diagnostic(task, item["cause"])
    if diagnostic in (
        f"deferred: Herdr relaunch could not acquire its presentation lock for {task} "
        "before stopping the agent; another relaunch holds it and the agent keeps running",
        f"deferred: Herdr presentation lock busy; {task} stays parked pending retry",
    ):
        return "another relaunch holds the Herdr presentation lock"
    if diagnostic == f"deferred: general pause covers task {task}":
        return "general pause covers the task"
    if diagnostic == f"deferred: task {task} waits for a fresh Codex weekly balance above the floor":
        return "Codex weekly quota is reserved"
    return None


def capacity_action(kind, task, item):
    """Identify admission verdicts that call for the same response."""
    reason = None
    if kind == "resume":
        reason = resume_machine_deferral(task, item)
    elif kind == "dispatch":
        match = re.fullmatch(r"(?:deferred: lane capacity of this home \([^\r\n]+\) "
                             r"does not admit another lane: )?machine: ([^;\r\n]+)", item["cause"])
        reason = match[1] if match else None
    if reason:
        from fm_governor import wait_notification_action
        action = wait_notification_action(reason)
        if action:
            # One task ID can have multiple launch or resume episodes.
            return f"{item['identity']}:{item['since']}:{action}"
    return None


_RESUME_STEPS = {
    "another relaunch holds the Herdr presentation lock": "presentation",
    "memory kept for the owner": "owner-memory",
    "general pause covers the task": "general-pause",
}
_RETRY_ACTIONS = {
    "dispatch": ("resume-first", "check-admission", "check-quota", "task-set", "owner-memory", "launching",
                 "ready-read", "slot-allocation"),
    "resume": tuple(_RESUME_STEPS.values()),
}


def retry_notice(kind, task, cause):
    """Recognize a retry step, preserving the full latest diagnostic on disk."""
    if kind == "dispatch":
        if cause == "waiting for the general-pause resume already in progress":
            return "resume-first", cause
        if cause == "no recorded launch verdict":
            return "check-admission", cause
        if cause == "could not read ready work":
            return "ready-read", cause
        if cause == "exit 76; deferred: another Treehouse slot allocation or return is in progress for " + task:
            return "slot-allocation", cause
        if cause == "launch attempt is in progress":
            return "launching", cause
        if cause == "machine: memory kept for the owner":
            return "owner-memory", cause
        if cause == "exit 76; deferred: another process holds this home's task-set lock":
            return "task-set", cause
        if re.fullmatch(r"(?:waiting behind [A-Za-z0-9._-]+: )?(?:exit 75; deferred: )?"
                        r"Codex weekly quota is at or below [0-9]{1,3}% remaining", cause):
            return "check-quota", "the last launch reported a Codex quota floor; verify current quota before retry"
    return None, cause


def retry_action(item, action):
    return f"retry:{item['identity']}:{item['since']}:{action}"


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
                    park = _worker_identity(state / f"{task}.parked")
                    if item["identity"].partition(":")[0] != park.get("spawn_gen", ""):
                        continue
                    if park.get("park_phase") == "stopping":
                        # Resume can fail its preflight before an interrupted
                        # park reaches the final phase. Keep the refusal visible
                        # only for the worker the controller could still resume.
                        meta = _worker_identity(state / f"{task}.meta")
                        if not all(park.get(key) and park[key] == meta.get(key)
                                   for key in ("spawn_gen", "window", "worktree")):
                            continue
                        item = dict(item, cause="park incomplete, resume pending: " + item["cause"])
                    elif park.get("park_phase") != "parked":
                        continue
                action = capacity_action(kind, task, item)
                step, _ = retry_notice(kind, task, item["cause"])
                if kind == "resume":
                    reason = resume_deferral(task, item)
                    if reason:
                        item = dict(item, resume_capacity=reason)
                        step = _RESUME_STEPS.get(reason)
                if step:
                    action = retry_action(item, step)
                if action:
                    item = dict(item, notification_action=action)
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
        if item.get("resume_capacity"):
            result[-1]["resume_capacity"] = item["resume_capacity"]
    # The watcher propagates one exact blocking verdict to later rows.
    # Preserve every task's own age and cause. Share the receipt only
    # while the named head and that same verdict are both present.
    owners = {row["id"]: row for row in result if row["kind"] == "dispatch"}
    for item in owners.values():
        held = re.fullmatch(r"waiting behind ([A-Za-z0-9_][A-Za-z0-9._-]*): (.+)", item["cause"])
        if held and held[1] != item["id"] and not held[2].startswith("waiting behind "):
            owner = owners.get(held[1])
            if owner and owner["cause"] == held[2]:
                item.update(page_key=owner["page_key"], paged=owner["paged"])
    return result


def notifications(waits):
    groups = {}
    for index, item in enumerate(waits):
        key = item["page_key"] if item["kind"] == "dispatch" else index
        groups.setdefault(key, []).append(item)
    for group in groups.values():
        if not any(item["overdue"] and not item["paged"] for item in group):
            continue
        if len(group) == 1:
            yield group[0], ""
            continue
        # If the head changed recently, an older follower can still be
        # due. Describe both clocks instead of moving either deadline.
        head = next((item for item in group if not item["cause"].startswith("waiting behind ")), group[0])
        oldest = max(group, key=lambda item: item["age_s"])
        detail = (f'; blocking {len(group) - 1} other queued task(s), longest wait '
                  f'{oldest["age_s"]}s for {oldest["id"]}')
        yield head, detail


def desktop_resume_notices(waits):
    """One alert for one host constraint. Preserve each worker's own ledger and clock."""
    group = [row for row in waits if row.get("resume_capacity") == "desktop CPU budget in use" and row["overdue"]]
    if len(group) < 2:
        return waits
    head = min(group, key=lambda row: (-row["age_s"], row["id"]))
    others = {row["page_key"] for row in group if row is not head}
    summary = dict(head, grouped_resumes=len(others))
    return [summary if row is head else row for row in waits if row["page_key"] not in others]


def main():
    state = Path(sys.argv[1])
    action, *args = sys.argv[2:]
    if action == "observe":
        kind, key, identity, cause, *stamp = args
        if kind == "resume" and stamp[:1] == ["--exit-status"]:
            observe(state, kind, key, identity, cause, exit_status=int(stamp[1]))
        else:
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
            observed = list(observed_waits(state, now))
            waits = snapshot(state, observed, now, previous_keys=previous_keys)
            current = {item["page_key"] for item in waits}
            # Retain only this live episode's bounded set of retry receipts.
            # A change in cause still updates the ledger and its cause clock.
            # Ending the wait or changing the worker releases every old key.
            for kind, task, item in observed:
                for step in _RETRY_ACTIONS.get(kind, ()):
                    current.add(page_key(kind, task, "action:" + retry_action(item, step)))
            upgraded = {previous: key for key, previous in previous_keys.items()}
            for path in (state / "owned-waits" / "paged").glob("firstmate-fault:*"):
                if path.name in upgraded:
                    path.replace(path.with_name(upgraded[path.name]))
                elif path.name not in current:
                    path.unlink(missing_ok=True)
        due = [item for item in waits if not item.get("resume_capacity") or item["cause_age_s"] >= item["bound_s"]]
        for item, blocked in notifications(desktop_resume_notices(due)):
            _, detail = retry_notice(item["kind"], item["id"], item["cause"])
            if item["kind"] == "dispatch":
                reason = (f'ready work has not launched: {item["id"]} '
                          f'({item["age_s"] // 60} min; {detail}{blocked})')
            elif item["kind"] == "dispatch-view":
                reason = f'ready-work view has failed: {item["cause"]}'
            elif item.get("resume_capacity"):
                reason = f'resume capacity wait for {item["id"]}: {item["resume_capacity"]}'
                if others := item.get("grouped_resumes"):
                    reason += f' ({others} more parked worker(s) share the desktop CPU limit)'
            else:
                reason = f'{item["kind"]} wait for {item["id"]}: {detail}'
            reason += f' (wait {item["age_s"]}s; current cause {item["cause_age_s"]}s)'
            key = item["page_key"]
            fields = [key, " ".join(reason.splitlines()).replace("\t", " ")]
            if item.get("resume_capacity"):
                fields.extend((previous_keys.get(key, "-"), "capacity"))
            elif key in previous_keys:
                fields.append(previous_keys[key])
            print(*fields, sep="\t")
    else:
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
