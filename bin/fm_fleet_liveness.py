"""Stage worker lifecycle observations and drain them under the fleet ledger lock.

The wrapper records each observed edge without acquiring the ledger lock.
The ledger capture command retries these records and acknowledges only synced
rows. The event id makes a retry after append and before acknowledgement safe.
"""
import datetime as dt
import errno
import hashlib
import json
import os
from pathlib import Path
import re
import sys
import tempfile
import time


def sync_directory(path):
    fd = os.open(path, os.O_RDONLY)
    try:
        os.fsync(fd)
    except OSError as exc:
        if exc.errno not in (errno.EINVAL, errno.ENOTSUP):
            raise
    finally:
        os.close(fd)


def stage(scope, state, started):
    path, gen = scope.rsplit(":", 1)
    task_path = Path(path)
    if not re.fullmatch(r"[A-Za-z0-9_-][A-Za-z0-9._-]*", task_path.name):
        raise ValueError("invalid liveness task")
    folder = task_path.parent / ".fleet-liveness"
    folder.mkdir(mode=0o700, exist_ok=True)
    if folder.is_symlink():
        raise ValueError("invalid liveness directory")
    event_id = hashlib.sha256(f"{scope}\0{state}".encode()).hexdigest()
    value = dict(state=state, source="worker.process",
                 verdict="process_started" if state == "alive" else "process_exited",
                 gen=gen, started_ns=started,
                 observed_at=dt.datetime.now(dt.timezone.utc).isoformat())
    record = dict(v=1, event="agent.liveness", ts=int(time.time()), task=task_path.name,
                  liveness_id=event_id, value=value)
    fd, name = tempfile.mkstemp(dir=folder)
    temporary = Path(name)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as stream:
            json.dump(record, stream, separators=(",", ":"))
            stream.write("\n")
            stream.flush()
            os.fsync(stream.fileno())
        try:
            os.link(temporary, folder / f"{event_id}.json")
        except FileExistsError:
            pass
        sync_directory(folder)
        sync_directory(folder.parent)
    finally:
        temporary.unlink(missing_ok=True)


def drain(folder, ledger, home):
    pending = []
    if folder.is_symlink():
        raise ValueError("invalid liveness directory")
    for path in folder.glob("*.json"):
        if not path.is_file() or path.is_symlink():
            continue
        try:
            record = json.loads(path.read_bytes())
        except FileNotFoundError:
            continue
        if (record.get("liveness_id") != path.stem or record.get("event") != "agent.liveness"
                or record.get("value", {}).get("state") not in ("alive", "dead")
                or not re.fullmatch(r"[A-Za-z0-9_-][A-Za-z0-9._-]*", record.get("task", ""))):
            raise ValueError(f"invalid liveness record {path.name}")
        pending.append((record, path))
    if not pending:
        return
    pending.sort(key=lambda entry: (
        entry[0]["value"]["started_ns"], entry[0]["value"]["state"] == "dead"))
    seen, current, cleanup_at = set(), {}, {}
    with ledger.open("a+b") as stream:
        stream.seek(0)
        complete = 0
        for raw in stream:
            if not raw.endswith(b"\n"):
                stream.truncate(complete)
                break
            complete += len(raw)
            try:
                record = json.loads(raw)
            except ValueError:
                continue
            if not isinstance(record, dict) or record.get("home", home) != home:
                continue
            if record.get("event") == "task.cleaned_up":
                cleanup_at[record["task"]] = record["ts"]
            if record.get("event") != "agent.liveness":
                continue
            seen.add(record.get("liveness_id"))
            if not record.get("superseded"):
                current[record["task"]] = record["value"].get("started_ns", 0)
        for record, _ in pending:
            if record["liveness_id"] in seen:
                continue
            task = record["task"]
            started = record["value"]["started_ns"]
            # Keep every observed edge in the stream. A late death of an
            # earlier incarnation cannot retire its successor's current state.
            if started < current.get(task, 0) or started // 10**9 < cleanup_at.get(task, 0):
                record["superseded"] = True
            else:
                current[task] = started
            record["home"] = home
            stream.write((json.dumps(record, separators=(",", ":")) + "\n").encode())
        stream.flush()
        os.fsync(stream.fileno())
    sync_directory(ledger.parent)
    for _, path in pending:
        path.unlink()
    sync_directory(folder)


if __name__ == "__main__":
    try:
        drain(Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3])
    except (OSError, ValueError, KeyError, TypeError) as exc:
        sys.exit(f"fleet liveness capture: {exc}")
