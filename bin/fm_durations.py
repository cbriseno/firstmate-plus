"""Local Firstmate timings. Writers run only at state changes or on an existing tick."""
import datetime
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import sys
import time

# Only structural values can enter the new event types, including during export.
ENUM = {
    "operation": "spawn park resume relaunch interrupt exit teardown suite test lint lab job task-job replacement session remote-lint",
    "stage": ("entry admission validate task-lock preflight capacity reservation checkout reclaim endpoint "
              "wiring publish launch confirm commit control-lock prepare checkpoint park-check stop-jobs "
              "stop-agent resume-check restore resolve quiesce worktree records queue remote host-slot "
              "remote-connect remote-queue remote-run remote-return local requeue fallback executing "
              "pending starting running stopping stopped done failed"),
    "phase": "begin step end",
    "outcome": "ok failed timeout deferred interrupted",
    "reason": ("checkout-timeout capacity memory contention cpu queue paused launch transport "
               "remote-timeout remote-unavailable pressure cancelled control-busy session-busy disk quota"),
    "state": "created starting working paused blocked resolved needs-decision captain-held ready done failed",
    "level": "ok high critical",
    "profile": "dedicated agents-first occasional",
    "area": "data repository worktrees temporary",
}
ENUM["previous"] = ENUM["stage"]
FIELDS = {
    "operation.flow": ("operation stage previous phase outcome reason run task item ms step_ms rc "
                       "wait_ms exec_ms paused_ms cpu_ms peak_kib"),
    "task.state": "task state",
    "host.sample": "level profile busy_milli pool_milli cores_milli available_mib load_milli active queued paused",
    "disk.sample": "total_kib free_kib",
    "disk.inventory": "item area roots size_kib ms",
}
ID = re.compile(r"live-[0-9a-f]{16}")
RUN = re.compile(r"(?:f[0-9]{1,12}-[0-9]{1,16}-[0-9]{1,6}|r[0-9a-f]{16,32})")
UTC = datetime.timezone.utc


def structural(event, row):
    clean = {}
    for key in FIELDS[event].split():
        value = row.get(key)
        if key in ("task", "item", "run"):
            if isinstance(value, str) and (RUN if key == "run" else ID).fullmatch(value):
                clean[key] = value
        elif key in ENUM:
            if isinstance(value, str) and value in ENUM[key].split():
                clean[key] = value
        elif type(value) is int and (0 <= value < 10**15 or key == "rc" and -255 <= value < 0):
            clean[key] = value
    return clean


def directory():
    if os.getenv("FM_DIAGNOSTICS_HOME"):
        return Path(os.environ["FM_DIAGNOSTICS_HOME"]) / "firstmate"
    if sys.platform == "darwin":
        return Path.home() / "Library/Logs/Firstmate/Diagnostics/firstmate"
    return Path(os.getenv("XDG_STATE_HOME") or Path.home() / ".local/state") / "firstmate/diagnostics/firstmate"


def regular(path, flags):
    fd = os.open(path, flags | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise OSError("invalid diagnostic file")
        return fd
    except BaseException:
        os.close(fd)
        raise


def identity(root, value, create=True):
    path = root / ".salt"
    if create and not path.exists():
        import tempfile
        root.mkdir(mode=0o700, parents=True, exist_ok=True)
        with tempfile.NamedTemporaryFile(dir=root, prefix=".salt.") as stage:
            stage.write(os.urandom(32).hex().encode("ascii"))
            stage.flush()
            try:
                os.link(stage.name, path)
            except FileExistsError:
                pass
    with os.fdopen(regular(path, os.O_RDONLY), "rb") as stream:
        salt = stream.read(256).split(b"\n", 1)[0]
    if not salt:
        raise ValueError("missing salt")
    return "live-" + hashlib.sha256(salt + value.encode()).hexdigest()[:16]


def emit(event, **fields):
    if os.getenv("FM_DIAGNOSTICS") == "0":
        return
    root = directory()
    root.mkdir(mode=0o700, parents=True, exist_ok=True)
    row = dict(t=datetime.datetime.now(UTC).isoformat(timespec="milliseconds"),
               c="firstmate", e=event, v="unknown", r="unknown", **structural(event, fields))
    line = (json.dumps(row, separators=(",", ":")) + "\n").encode("ascii")
    path = root / "events.jsonl"
    if os.urandom(1)[0] < 4:
        try:
            if path.lstat().st_size > 10 * 1024 * 1024:
                path.replace(root / "events.1.jsonl")
        except FileNotFoundError:
            pass
    fd = regular(path, os.O_APPEND | os.O_CREAT | os.O_WRONLY)
    try:
        os.write(fd, line)
    finally:
        os.close(fd)


def outcome(rc):
    if rc == 0:
        return "ok"
    if rc == 124:
        return "timeout"
    if rc in (75, 76, 78):
        return "deferred"
    return "interrupted" if rc < 0 or rc in (129, 130, 137, 143) else "failed"


def wait_kind(cause):
    for text, kind in (("memory", "memory"), ("CPU", "cpu"), ("paused", "paused"),
                       ("contention", "contention"), ("queued", "queue")):
        if text in cause:
            return kind
    return "capacity"


def governed(unit, phase, rc=None, started=None, paused=0, usage=None, peak=0):
    # Keep the monotonic clock out of the durable admission protocol.
    if os.getenv("FM_DIAGNOSTICS") == "0":
        return
    now = time.monotonic()
    if phase == "begin":
        _active[unit["id"]] = now
    start = _active.get(unit["id"], now)
    if phase == "end":
        _active.pop(unit["id"], None)
    wait = max(0, int(((started if started is not None else now) - start) * 1000))
    span = max(0, int((now - start) * 1000))
    task = unit.get("owner", "")
    data = dict(operation=unit["kind"], phase=phase, stage="queue" if started is None else "executing",
                run="r" + hashlib.sha256(unit["id"].encode()).hexdigest()[:24], ms=span, wait_ms=wait)
    if task and re.fullmatch(r"[a-zA-Z0-9_.-]+", task):
        data["task"] = identity(directory(), task)
    if unit.get("wait"):
        data["reason"] = wait_kind(unit["wait"].get("cause", ""))
    if phase == "step" and started is not None:
        data.update(previous="queue", step_ms=wait)
    if rc is not None:
        held = max(0, int(paused * 1000))
        data.update(rc=rc, outcome=outcome(rc), paused_ms=held,
                    exec_ms=max(0, span - wait - held), step_ms=span - wait if started is not None else span)
        if usage is not None:
            peak = max(peak, usage.ru_maxrss * (1 if sys.platform == "darwin" else 1024))
            data["cpu_ms"] = round((usage.ru_utime + usage.ru_stime) * 1000)
        if peak:
            data["peak_kib"] = int(peak // 1024)
    emit("operation.flow", **data)


_active = {}


def host(profile, hw, sample, live, state, now):
    last = state.get("diagnostic_at", 0)
    if os.getenv("FM_DIAGNOSTICS") == "0" or last and 0 <= now - last < 60:
        return
    state["diagnostic_at"] = now
    emit("host.sample", level=state["level"], profile=profile,
         busy_milli=round(sample["busy"] * 1000), cores_milli=round(hw["cores"] * 1000),
         pool_milli=round(sample["pool"] * 1000), load_milli=round(sample["load1"] * 1000),
         available_mib=int(sample["available"] // (1 << 20)),
         active=sum(u["state"] == "active" and not u.get("paused") for u in live),
         queued=sum(u["state"] == "queued" for u in live), paused=sum(bool(u.get("paused")) for u in live))


def job(path, value, submitted=False):
    if os.getenv("FM_DIAGNOSTICS") == "0":
        return
    stage = value["state"]
    task = identity(directory(), path.parent.name[:-5])
    item = identity(directory(), "job:" + path.stem)
    # Names must be unique within a task. No job record, argv or log is copied.
    data = dict(operation="task-job", task=task, item=item, stage=stage,
                run="r" + task[5:] + item[5:], phase="begin" if submitted else "step")
    if stage in ("done", "failed", "stopped"):
        rc = value.get("exit_code")
        data.update(phase="end", rc=rc, outcome="interrupted" if stage == "stopped" else
                    outcome(rc) if type(rc) is int else "failed")
        if "error" in value:
            data["reason"] = "launch"
    emit("operation.flow", **data)


def records(root):
    """Read both generations without blocking on special files or a partial last line."""
    seen = set()
    for name in ("events.1.jsonl", "events.jsonl"):
        try:
            with os.fdopen(regular(root / name, os.O_RDONLY), "rb") as stream:
                info = os.fstat(stream.fileno())
                key = (info.st_dev, info.st_ino)
                if key in seen:
                    continue
                seen.add(key)
                for line in stream:
                    if len(line) > 8192 or not line.endswith(b"\n"):
                        continue
                    try:
                        row = json.loads(line)
                        if row["c"] != "firstmate" or not isinstance(row["e"], str):
                            continue
                        stamp = datetime.datetime.fromisoformat(row["t"].replace("Z", "+00:00"))
                        if stamp.tzinfo is None:
                            continue
                        event = row["e"]
                        if event in FIELDS:
                            row = dict(e=event, **structural(event, row))
                        row["t"] = stamp.astimezone(UTC).isoformat(timespec="milliseconds")
                        yield round(stamp.timestamp() * 1000), row
                    except (ValueError, TypeError, OverflowError, KeyError, AttributeError, RecursionError):
                        continue
        except OSError:
            continue


def number(value):
    return type(value) is int and 0 <= value < 10**15


def token(value):
    return value if isinstance(value, str) and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,39}", value) else "unknown"


def describe(values):
    values.sort()
    count = len(values)
    return dict(count=count, total_ms=sum(values), p50_ms=values[(count - 1) // 2],
                p95_ms=values[(count * 95 - 1) // 100], max_ms=values[-1])


def report(root, hours=24, stalled_after=900, limit=12, task=None, now=None):
    from collections import Counter, defaultdict, deque
    now = round(time.time() * 1000) if now is None else now
    since = now - hours * 3600000
    metrics, tasks, flows = defaultdict(list), {}, {}
    completed_suites = set()
    failures, recent = deque(maxlen=limit), deque(maxlen=limit)
    results, levels = Counter(), Counter()
    host = disk = None
    storage = {}
    first = None
    count = 0

    def timing(name, value):
        if number(value):
            metrics[name].append(value)

    def transition(worker, state, at):
        # Do not invent a start predating the retained window or charge an
        # unobserved tail as work. The open interval has its own age.
        previous = worker.get("worker_state")
        if previous == state:
            return
        if previous:
            key = previous + "_ms"
            worker[key] = worker.get(key, 0) + max(0, at - worker["_edge"])
        worker.update(worker_state=state, _edge=at)

    for at, row in records(root):
        if not since <= at <= now or (task and task != row.get("task")):
            continue
        event = row["e"]
        if event not in FIELDS and event not in (
                "session.start", "operation.stage", "session.stage", "hook.run", "work.snapshot",
                "work.lock", "worker.procs", "session.link", "wake.ack", "wake.present"):
            continue
        count += 1
        if first is None or at < first:
            first = at
        owner = row.get("task")
        worker = None
        if isinstance(owner, str) and ID.fullmatch(owner):
            worker = tasks.setdefault(owner, dict(task=owner, _first=at))
            worker.update(last_at=row["t"], observed_ms=max(0, at - worker["_first"]))
        if event == "disk.inventory":
            item, area = row.get("item"), row.get("area")
            if not item or not area or not all(number(row.get(k)) for k in ("size_kib", "roots", "ms")):
                continue
            sample = storage.setdefault((item, area), dict(item=item, area=area, first_at=row["t"],
                                                          start_kib=row["size_kib"], samples=0))
            sample.update(size_kib=row["size_kib"], change_kib=row["size_kib"] - sample["start_kib"],
                          roots=row["roots"], last_at=row["t"], samples=sample["samples"] + 1)
            timing("inventory." + area, row["ms"])
        elif event == "disk.sample":
            free, size = row.get("free_kib"), row.get("total_kib")
            if number(free) and number(size) and 0 <= free <= size and size:
                # Reset the comparison after a volume change. This is free
                # space for the account, not an attribution to Firstmate.
                if disk is None or disk["total_kib"] != size:
                    disk = dict(total_kib=size, start_free_kib=free, min_free_kib=free,
                                first_at=row["t"], samples=0)
                disk.update(last_at=row["t"], free_kib=free,
                            min_free_kib=min(free, disk["min_free_kib"]),
                            change_kib=free - disk["start_free_kib"], samples=disk["samples"] + 1)
        elif event == "host.sample":
            host = row
            levels[row.get("level", "unknown")] += 1
        elif event == "task.state" and worker is not None and "state" in row:
            state = row["state"]
            worker.update(state=state)
            if state == "created":
                worker["_created"] = at
                worker.pop("duration_ms", None)
            if state in ("done", "failed") and "_created" in worker:
                span = at - worker.pop("_created")
                if span >= 0:
                    worker["duration_ms"] = span
                    timing("task.total", span)
            if state in ("failed", "blocked", "needs-decision"):
                failures.append(row)
        elif event == "worker.procs" and worker is not None:
            for key in ("rss_mb", "zombies", "procs"):
                if number(row.get(key)):
                    worker["max_" + key] = max(row[key], worker.get("max_" + key, 0))
        elif event == "session.link" and worker is not None:
            worker["link"] = token(row.get("result"))
        elif event == "operation.flow":
            if not all(row.get(key) for key in ("run", "operation", "stage", "phase")):
                continue
            op, phase, stage = row["operation"], row["phase"], row["stage"]
            key = (op, row["run"], owner)
            # The SSH stderr reader can deliver the final phase after the
            # parent has recorded its verdict. Never reopen that suite.
            if op == "suite" and phase == "step" and key in completed_suites:
                continue
            prior = flows.get(key) if phase != "begin" else None
            start = prior["_start"] if prior else at - row.get("ms", 0) if phase == "begin" or "ms" in row else None
            if op == "task-job" and prior:
                row["previous"] = prior["stage"]
                row["step_ms"] = max(0, at - prior["_at"])
                if start is not None:
                    row["ms"] = max(0, at - start)
            if "step_ms" in row:
                timing(op + "." + row.get("previous", stage), row["step_ms"])
            if op in ("suite", "remote-lint") and stage in ("remote-queue", "remote-run", "remote-return", "remote"):
                for field in ("wait_ms", "exec_ms"):
                    if prior and field in prior:
                        row[field] = prior[field]
                if row.get("previous") == "remote-queue" and "step_ms" in row:
                    row["wait_ms"] = row["step_ms"]
                if row.get("previous") == "remote-run" and "step_ms" in row:
                    row["exec_ms"] = row["step_ms"]
                if op == "remote-lint" and phase == "end" and prior and prior["stage"] == "remote-run":
                    row["exec_ms"] = max(0, at - prior["_at"])
            if phase != "end":
                flows[key] = dict(row, _start=start, _at=at)
                continue
            if op == "suite":
                completed_suites.add(key)
            flows.pop(key, None)
            result = row.get("outcome", "unknown")
            results[result] += 1
            timing(op + ".total", row.get("ms"))
            for field in ("wait_ms", "exec_ms", "paused_ms", "cpu_ms"):
                if field in row:
                    timing(op + "." + field[:-3], row[field])
            recent.append(row)
            if result != "ok":
                failures.append(row)
            elif worker is not None:
                if (op == "spawn" and stage in ("launch", "confirm", "commit")) or op in ("resume", "relaunch"):
                    transition(worker, "launched", at)
                elif op == "park":
                    transition(worker, "parked", at)
                elif op in ("teardown", "exit"):
                    transition(worker, "closed", at)
        else:
            name = event
            if event == "operation.stage":
                name = token(row.get("operation")) + "." + token(row.get("stage"))
            elif event == "session.stage":
                name = "load." + token(row.get("stage"))
            elif event == "hook.run":
                name = "hook." + token(row.get("hook"))
            elif event == "work.lock":
                timing("work.lock.wait", row.get("wait_ms"))
                timing("work.lock.hold", row.get("hold_ms"))
            elif event in ("wake.present", "wake.ack"):
                seconds = row.get("eligible_age_s", row.get("age_s"))
                if number(seconds):
                    timing(name, seconds * 1000)
            timing(name, row.get("ms"))
            rc, outcome_code = row.get("rc"), row.get("outcome")
            if (type(rc) is int and rc != 0) or outcome_code in ("timeout", "failed"):
                failures.append(dict(t=row["t"], e=event, stage=token(row.get("last_stage", name)),
                                     outcome=token(outcome_code or (outcome(rc) if type(rc) is int else "failed")),
                                     rc=rc if type(rc) is int else None))
    pending = []
    for flow in flows.values():
        age = now - flow.pop("_at")
        start = flow.pop("_start")
        flow.update(quiet_ms=age)
        if start is not None:
            flow["elapsed_ms"] = max(0, now - start)
        if flow["stage"] in ("queue", "host-slot", "remote-queue", "pending", "requeue"):
            flow["status"] = "waiting"
        elif age >= stalled_after * 1000:
            flow["status"] = "completion-missing"
        else:
            flow["status"] = "open"
        pending.append(flow)
    for worker in tasks.values():
        worker.pop("_first")
        if "_created" in worker:
            worker["open_ms"] = max(0, now - worker.pop("_created"))
        if "_edge" in worker:
            edge = worker.pop("_edge")
            if worker["worker_state"] != "closed":
                worker["worker_state_age_ms"] = max(0, now - edge)
    summaries = {k: describe(v) for k, v in metrics.items()}
    order = sorted(summaries, key=lambda k: (-summaries[k]["max_ms"], k))
    return dict(hours=hours, stalled_after_s=stalled_after, events=count, observed_since_ms=now-first if first is not None else None,
                timings={k: summaries[k] for k in order}, outcomes=dict(results), host=host, disk=disk, pressure=dict(levels),
                storage=sorted(storage.values(), key=lambda s: s["last_at"], reverse=True)[:limit],
                tasks=sorted(tasks.values(), key=lambda r: r["last_at"], reverse=True)[:limit],
                task_count=len(tasks), open_count=len(pending), open=sorted(pending, key=lambda r: -r["quiet_ms"])[:limit],
                issues=list(reversed(failures)), recent=list(reversed(recent)))


def main():
    import argparse

    def positive(value):
        result = int(value)
        if not 1 <= result <= 1000000:
            raise argparse.ArgumentTypeError("expected a positive integer up to 1000000")
        return result

    parser = argparse.ArgumentParser(prog="fm-diag.sh report", description="Summarize retained Firstmate diagnostics.")
    parser.add_argument("directory", type=Path, help=argparse.SUPPRESS)
    parser.add_argument("--task", help="task name or local live- identifier")
    parser.add_argument("--hours", type=positive, default=24)
    parser.add_argument("--stalled-after", type=positive, default=900, metavar="SECONDS")
    parser.add_argument("--limit", type=positive, default=12)
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()
    task = args.task
    if task is not None and not ID.fullmatch(task):
        try:
            task = identity(args.directory, task, create=False)
        except (OSError, ValueError):
            task = "unavailable"
    data = report(args.directory, args.hours, args.stalled_after, args.limit, task)
    if args.json:
        print(json.dumps(data, separators=(",", ":")))
        return
    print(f"Firstmate | {data['events']} retained events in the last {args.hours}h | {data['task_count']} tasks")
    if not data["events"]:
        return
    if data["host"]:
        print("Host samples", data["pressure"])
    disk = data["disk"]
    if disk:
        print(f"Volume | {disk['free_kib']/1048576:.2f} GiB free | {disk['min_free_kib']/1048576:.2f} GiB minimum "
              f"| change {disk['change_kib']/1048576:+.2f} GiB over {disk['samples']} samples")
    for sample in data["storage"]:
        growth = f"{sample['change_kib']/1024:+.1f} MiB" if sample["samples"] > 1 else "baseline"
        print(f"Storage | {sample['item']} | {sample['area']} | {sample['size_kib']/1048576:.2f} GiB "
              f"| {growth} | {sample['samples']} samples")
    if data["timings"]:
        print(f"{'Operation or stage':38} {'Count':>7} {'p50 ms':>11} {'p95 ms':>11} {'Max ms':>11}")
        for name, stats in list(data["timings"].items())[:args.limit]:
            print(f"{name:38} {stats['count']:7} {stats['p50_ms']:11} {stats['p95_ms']:11} {stats['max_ms']:11}")
    for key, heading in (("host", "Last host sample"), ("open", "Open operations (missing completion is not proof of a hang)"),
                         ("issues", "Recent issues"), ("tasks", "Tasks and worker intervals"), ("recent", "Recent completions")):
        if data[key]:
            print(heading)
            for row in ([data[key]] if key == "host" else data[key]):
                print("  " + " ".join(f"{k}={v}" for k, v in row.items() if k not in ("run", "phase") and v is not None))


if __name__ == "__main__":
    main()
