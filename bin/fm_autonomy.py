"""Read-only autonomy view and the budget sampler's persisted observations."""
import datetime
import os
from pathlib import Path
import runpy
import shutil

import fm_governor
from fm_owned_wait import bound, read, snapshot
from fm_wait_sources import observed_waits
import fm_test_progress


def mtime(path):
    try:
        return path.stat().st_mtime
    except OSError:
        return None


def epoch(event):
    try:
        return datetime.datetime.fromisoformat(event["t"].replace("Z", "+00:00")).timestamp()
    except (KeyError, ValueError):
        return 0


def line_fields(path):
    try:
        return dict(line.split("=", 1) for line in path.read_text(errors="replace").splitlines() if "=" in line)
    except OSError:
        return {}


def closed_scopes(state):
    # The process ownership adapter excludes event sources that intentionally
    # outlive parked workers, and matches the exact home and spawn generation.
    adapter = runpy.run_path(str(Path(__file__).with_name("fm-worker-processes.py")))
    try:
        live = adapter["live_scopes"]()
    except (OSError, RuntimeError):
        return None
    prefix = str(state.resolve()) + "/"
    closed = []
    for scope in sorted(live):
        if not scope.startswith(prefix):
            continue
        task, _, generation = scope[len(prefix):].partition(":")
        if not generation or Path(task).name != task:
            continue
        meta = line_fields(state / f"{task}.meta")
        park = line_fields(state / f"{task}.parked")
        if meta.get("process_scope") != scope or (
                park.get("spawn_gen") == generation and park.get("park_phase") == "parked"):
            closed.append(scope[len(prefix):])
    return closed


def forks():
    try:
        with open("/proc/stat", encoding="ascii") as handle:
            for line in handle:
                if line.startswith("processes "):
                    return int(line.split()[1])
    except (OSError, ValueError):
        pass
    return None


def metric(value, violated, now, since=None, **detail):
    return {"value": value, "status": ("unknown" if violated is None else
                                      "violated" if violated else "ok"),
            "violation_age_s": max(0, int(now - (since or now))) if violated else None, **detail}


def seconds(name, default):
    value = os.environ.get(name, "")
    return int(value) if value.isascii() and value.isdecimal() and len(value) <= 9 else default


def active_work(state, working, live, controller, now, limit):
    """A parked conversation can still own an executing job on this machine."""
    if working:
        return "worker"
    try:
        phase, _, owner, _ = (state / ".primary-turn").read_text().split("\t", 3)
        if owner != (state / ".lock").read_text().strip():
            return "handover"
        if phase == "active":
            return "primary"
    except (ValueError, OSError):
        if (state / ".primary-turn").exists():
            return "unverified primary"
    stamp = controller.get("at")
    fresh = isinstance(stamp, (int, float)) and 0 <= now - stamp < limit
    idle = set((controller.get("sample") or {}).get("idle_units", [])) if fresh else set()
    for unit in live:
        if (unit.get("kind") in fm_governor.HEAVY and unit.get("state") == "active"
                and unit.get("pid") and not unit.get("paused") and unit.get("id") not in idle):
            return unit["kind"]
    return None


def idle_workers(state, now):
    """Count idle episodes only for a worker whose current pane is still present."""
    idle, unknown = {}, []
    for marker in state.glob(".worker-idle-*"):
        task = marker.name.removeprefix(".worker-idle-")
        meta = line_fields(state / f"{task}.meta")
        stamp = mtime(marker)
        if stamp is None or not meta:
            continue
        generation, target = meta.get("spawn_gen"), meta.get("window")
        park = line_fields(state / f"{task}.parked")
        if generation and park.get("spawn_gen") == generation and park.get("park_phase") == "parked":
            continue
        try:
            fields = marker.read_text().rstrip("\n").split("\t")
            if fields != [""]:
                since, marked_generation, marked_target = fields
                if not generation or not target or (marked_generation, marked_target) != (generation, target):
                    unknown.append(task)
                    continue
                stamp = int(since)
        except (OSError, ValueError):
            unknown.append(task)
            continue
        if meta.get("backend") == "tmux" and not meta.get("remote_host") and fields != [""]:
            visited = mtime(state / "worker-visited" / task)
            if visited is not None and 0 <= now - visited <= 900:
                idle[task] = stamp
            else:
                unknown.append(task)
            continue
        try:
            observation = state / "worker-inventory" / task
            when, observed_generation, observed_target, presence, *_ = observation.read_text().split("\t")
            current = (generation and target and (observed_generation, observed_target) == (generation, target)
                       and 0 <= now - int(when) <= 900)
        except (OSError, ValueError):
            current = False
        if not current or presence not in ("present", "dead"):
            unknown.append(task)
        elif presence == "present":
            idle[task] = stamp
    return idle, unknown


def inspect(state, config, now, cache, events, working):
    locks = Path(os.environ.get("FM_TEST_LOCK_DIR", "/tmp"))
    remote = list(fm_test_progress.remote_attempts(state, locks))
    root = fm_governor.governor_dir()
    controller = read(root / "state.json", {}) or {}
    live = list(fm_governor.live_unit_records(root, now))
    waits = snapshot(state, observed_waits(state, now, remote, live), now)
    cache = cache or {}
    latest_observation = cache.get("observed") or {}
    previous = latest_observation
    if now - latest_observation.get("at", now) < 30:
        previous = cache.get("baseline") or previous
    prior = cache.get("violations") or {}

    def wait_metric(*kinds):
        items = [wait for wait in waits if wait["kind"] in kinds]
        ages = [wait["age_s"] - wait["bound_s"] for wait in items if wait["overdue"]]
        return metric(len(items), bool(ages), now, now - max(ages) if ages else None,
                      bound_s=min(map(bound, kinds)), waits=items)

    def tracked(name, value, violation, **detail):
        return metric(value, violation, now, prior.get(name), **detail)

    result = {
        "eligible_work_unattended": wait_metric("dispatch", "dispatch-view"),
        "parked_work_ready": wait_metric("resume"),
        "governor_queue_age": wait_metric("governor"),
        "home_git_index": wait_metric("git-index"),
    }

    idle, unknown = idle_workers(state, now)
    idle_limit = 1800  # worker_completion_tick's unworked idle notice
    idle_since = min(idle.values(), default=now) + idle_limit
    overdue = bool(idle) and idle_since <= now
    result["idle_panes"] = metric(len(idle), overdue if overdue or not unknown else None,
                                  now, idle_since, tasks=sorted(idle), unverified=sorted(unknown),
                                  limit_s=idle_limit, source="worker idle markers and pane inventory")

    closed = closed_scopes(state)
    result["closed_workers_with_processes"] = tracked(
        "closed_workers_with_processes", len(closed) if closed is not None else None,
        bool(closed) if closed is not None else None, scopes=closed)

    free = shutil.disk_usage(state).free if state.is_dir() else None
    dt = now - previous.get("at", now)
    comparable = 30 <= dt <= 1800
    before = previous.get("disk_free")
    trend = int((free - before) * 86400 / dt) if comparable and free is not None and before is not None else None
    floor = 2 << 30
    exhausted = free is not None and (free <= floor or (trend is not None and trend <= -free))
    result["disk_trend"] = tracked("disk_trend", trend, exhausted if free is not None and
                                   (exhausted or trend is not None) else None, free_bytes=free,
                                   unit="bytes/day", free_floor_bytes=floor)

    beat = mtime(state / ".last-watcher-beat")
    watcher_limit = bound()
    rounds = [event for event in events if event.get("operation") == "watcher-round"
              and event.get("stage") == "complete"]
    try:
        watcher_pid = (state / ".last-watcher-beat").read_text().partition(":")[0]
    except OSError:
        watcher_pid = ""
    latest = max((event for event in rounds if str(event.get("run")) == watcher_pid), default={}, key=epoch)
    result["watcher_round"] = metric(
        max(0, int(now - beat)) if beat is not None else None,
        now - beat >= watcher_limit if beat is not None else None, now,
        beat + watcher_limit if beat is not None else None, unit="seconds since watcher beat",
        limit_s=watcher_limit, last_completed_ms=latest.get("ms"))

    counter = forks()
    last = previous.get("forks")
    observed_rate = (round((counter - last) / dt, 2) if comparable
                     and last is not None and counter is not None and counter >= last else None)
    controller_limit = max(30, int(4 * fm_governor.timing("tick")))
    activity = active_work(state, working, live, controller, now, controller_limit)
    # A whole turn or heavy operation can fit between two quiet samples.
    # Keep the raw rate available even when an interval cannot establish rest.
    crossed = comparable and any(previous["at"] < (mtime(path) or 0) <= now
                                 for path in (state / ".primary-turn", root / "costs.json"))
    quiet = (not activity and not crossed and previous.get("working") is False
             and previous.get("activity_checked") is True)
    rate = observed_rate if quiet else None
    rate_limit = seconds("FM_AUTONOMY_IDLE_PROCESSES_PER_SEC", 60)
    result["processes_per_second_at_rest"] = tracked(
        "processes_per_second_at_rest", rate, rate > rate_limit if rate is not None else None,
        limit=rate_limit, scope="machine", counter_available=counter is not None, at_rest=not activity,
        activity=activity, observed_rate=observed_rate, activity_between_samples=crossed)

    timeouts = sorted(epoch(event) for event in events if event.get("e") in ("hook.run", "session.start")
                      and str(event.get("rc")) == "124" and epoch(event) >= now - 3600)
    has_hooks = any(event.get("e") in ("hook.run", "session.start") for event in events)
    result["hook_timeouts"] = metric(len(timeouts) if has_hooks else None,
                                     bool(timeouts) if has_hooks else None, now,
                                     timeouts[0] if timeouts else None, window_s=3600, scope="machine")

    sample = controller.get("at")
    try:
        enabled = fm_governor.profile_source()[0] is not None
    except ValueError:
        enabled = None
    result["governor_freshness"] = metric(
        max(0, int(now - sample)) if sample is not None else None,
        (now - sample >= controller_limit if sample is not None else None) if enabled and live else
        False if enabled is not None and not live else None, now,
        sample + controller_limit if sample is not None else None,
        limit_s=controller_limit, enabled=enabled, live_units=len(live))
    queue = result["governor_queue_age"]
    queue.update(waiting_units=queue["value"], value=max((item["age_s"] for item in queue["waits"]), default=0),
                 unit="seconds")
    remote_metric = wait_metric("remote-test")
    configured = (config / "test-remote").is_file() or (
        Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config") / "firstmate/test-remote"
    ).is_file()
    remote_metric.update(value={phase: sum(item["phase"] == phase for item in remote)
                                for phase in ("connecting", "queued", "admitted")},
                         configured=configured, scope="this home's attached test attempts")
    result["remote_host_use"] = remote_metric
    observed = {"at": now, "disk_free": free, "forks": counter, "working": bool(activity),
                "activity_checked": True}
    violations = {name: now - item["violation_age_s"] for name, item in result.items()
                  if item["status"] == "violated"}
    return result, {"observed": observed, "baseline": latest_observation, "violations": violations}
