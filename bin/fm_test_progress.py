"""Find live test attempts that need the checkout owner's intervention.

The runner's capture directory is published next to its checkout registration.
For in-flight runners from before that publication, their live host-slot holder
already names the same directory. A checkout match restricts results to this
home's workers. A local PID receipt exists only after admission. A remote PID
receipt starts at attachment, so its separately reported phase distinguishes
connecting, queued, admitted and finished. Recent phase or capture updates
verify an attached attempt even when the suite's output is buffered.

A locally stopped process or a remote attempt whose verification went stale
can require intervention. Silence from a live local process is inconclusive.
Older remote receipts lack phase evidence and keep their runner timeout and
fallback. Old silence-only wakes cannot prove a current actionable attempt.
This probe never reads suite output or changes runner state.
"""
import calendar
from dataclasses import dataclass
from email.utils import parsedate
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import time


def owned_file(path):
    info = path.lstat()
    if info.st_uid != os.getuid() or not stat.S_ISREG(info.st_mode):
        raise OSError(f"not an owned regular file: {path}")
    return info


def read_record(path):
    owned_file(path)
    return path.read_text().splitlines()


def checkouts(state):
    owners = {}
    for meta in state.glob("*.meta"):
        if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]*", meta.stem):
            continue
        try:
            for line in read_record(meta):
                if line.startswith("worktree=/"):
                    path = Path(line.removeprefix("worktree=")).resolve()
                    owners.setdefault(path, []).append(meta.stem)
                    break
        except (OSError, RuntimeError, ValueError):
            continue
    # A shared checkout gives no unique task owner.
    return {path: tasks[0] for path, tasks in owners.items() if len(tasks) == 1}


def registered_runs(locks, owners, runner=None):
    prefix = f"firstmate-testrun-{os.getuid()}-"
    records = locks.glob(prefix + "*.root") if runner is None else [locks / f"{prefix}{runner}.root"]
    for record in records:
        suffix = record.stem.removeprefix(prefix)
        if not suffix.isascii() or not suffix.isdecimal():
            continue
        try:
            root, = read_record(record)
        except (OSError, ValueError):
            continue
        checkout = Path(root)
        if checkout in owners:
            yield int(suffix), checkout, owners[checkout], record.with_suffix(".activity")


def process_snapshot(pids=None):
    columns = "pid=,stat=,lstart="
    if pids is None:
        probe = ["-axo", columns + ",command="]
    else:
        probe = ["-p", ",".join(map(str, sorted(pids))), "-o", columns]
    result = subprocess.run(["ps", "-ww", *probe],
                            capture_output=True, text=True, timeout=5,
                            env={**os.environ, "LC_ALL": "C", "TZ": "UTC0"}, errors="replace")
    if result.returncode and (result.returncode != 1 or result.stderr):
        raise subprocess.CalledProcessError(result.returncode, "ps")
    processes, holders = {}, {}
    for line in result.stdout.splitlines():
        fields = line.split(None, 7)
        if len(fields) < 7 or not fields[0].isdecimal() or fields[1].startswith("Z"):
            continue
        pid = int(fields[0])
        processes[pid] = (fields[1], " ".join(fields[2:7]))
        if len(fields) != 8:
            continue
        # Format is the slot holder's actual argv, including the ready and notice
        # paths, both under the same per-run directory even for parallel suites.
        holder = re.fullmatch(
            r"\S+ -B (/.+)/bin/fm_test_slots\.py [0-9]+ (/.+)/(?:slot\.serial|w[0-9]+/slot) "
            r"\2/slot-wait-noticed ([0-9]+) [0-9]+ [01]", fields[7])
        if holder:
            checkout, scratch, runner = holder.groups()
            try:
                holders[(int(runner), Path(checkout).resolve())] = Path(scratch)
            except (OSError, RuntimeError):
                continue
    return processes, holders


@dataclass(frozen=True)
class Attempt:
    receipt: Path
    pid: int
    stamp: int

    @property
    def output(self):
        return self.receipt.with_suffix("")

    @property
    def marker(self):
        return self.receipt.with_suffix(f".intervention-{self.stamp}")

    def key(self, task, runner, scratch, limit):
        return f"test-run-stall:{task}:{runner}:{scratch.name}:{self.receipt.relative_to(scratch)}:{self.pid}:{self.stamp}:{limit}"

    def issue(self, processes, now, limit):
        status, started = processes.get(self.pid, ("", ""))
        began = parsedate(started)
        if began is None or calendar.timegm(began) > self.stamp // 1_000_000_000:
            return None
        remote = self.output.with_suffix(self.output.suffix + ".remote")
        capture = file_time(remote)
        last = self.stamp / 1e9
        if capture is not None:
            phase_path = remote.with_name(remote.name + "-phase")
            observed = file_time(phase_path)
            if observed is None:
                return None  # The pre-upgrade SSH PID never attested admission.
            try:
                phase = phase_path.read_text().strip()
            except OSError:
                return None
            # There is no remote observation to lose until the host has
            # acknowledged the attempt. Setup and reconnect time remain
            # bounded by the runner's transport and timeout.
            if phase not in ("queued", "admitted"):
                return None
            # The attachment emits every five seconds. Give a heartbeat a
            # second interval to arrive even when the local stop limit is lower.
            limit = max(10, limit)
            last = max(last, observed, capture)
            condition = f"remote {phase} attempt lost verification"
        else:
            if not status.startswith("T"):
                return None
            last = max(last, file_time(self.output) or last)
            condition = "local suite process is stopped"
        seconds = int(now - last)
        try:
            if seconds >= limit and owned_file(self.receipt).st_mtime_ns == self.stamp:
                return f"{condition} ({seconds}s since the last evidence)"
        except OSError:
            pass
        return None


def file_time(path):
    try:
        return owned_file(path).st_mtime
    except OSError:
        return None


def attempts(scratch, receipt_name):
    if receipt_name is None:
        paths = (*scratch.glob("out.*.pid"), *scratch.glob("w*/output.pid"))
    else:
        paths = [scratch / receipt_name]
    for path in paths:
        try:
            stamp = owned_file(path).st_mtime_ns
            pid, = read_record(path)
            if not re.fullmatch(r"[1-9][0-9]{0,9}", pid):
                continue
            yield Attempt(path, int(pid), stamp)
        except (OSError, ValueError):
            continue


def live_attempts(state, locks, requested=None, limit=None, remote_only=False):
    if requested:
        task_id, runner_id, scratch_name, receipt_name = requested.split(":")[1:5]
    else:
        task_id = runner_id = scratch_name = receipt_name = None
    runs = list(registered_runs(locks, checkouts(state), runner_id))
    if not runs:
        return
    legacy = any(not activity.exists() for _, _, _, activity in runs)
    processes, holders = process_snapshot() if legacy else ({}, {})
    ready = []
    identities = {}
    for runner, checkout, task, activity in runs:
        if task_id is not None and task != task_id:
            continue
        try:
            directory, identity = read_record(activity)
            identities[runner] = " ".join(identity.split())
            scratch = Path(directory)
        except FileNotFoundError:
            scratch = holders.get((runner, checkout))
        except (OSError, ValueError):
            continue
        if not scratch or not scratch.is_absolute() or not scratch.name.startswith("fm-test-run."):
            continue
        if scratch_name is not None and scratch.name != scratch_name:
            continue
        try:
            info = scratch.lstat()
        except OSError:
            continue
        if info.st_uid != os.getuid() or not stat.S_ISDIR(info.st_mode):
            continue
        for attempt in attempts(scratch, receipt_name):
            if remote_only and file_time(attempt.output.with_suffix(attempt.output.suffix + ".remote")) is None:
                continue
            if limit is not None:
                key = attempt.key(task, runner, scratch, limit)
                if (requested and requested != key) or (not requested and attempt.marker.exists()):
                    continue
            ready.append((runner, task, attempt, scratch))
    if not ready:
        return
    if not legacy:
        pids = {pid for runner, _, attempt, _ in ready for pid in (runner, attempt.pid)}
        processes, _ = process_snapshot(pids)
    for runner, task, attempt, scratch in ready:
        _, started = processes.get(runner, ("", ""))
        if not started or identities.get(runner, started) != started:
            continue
        try:
            suite, = read_record(attempt.output.with_suffix(attempt.output.suffix + ".suite"))
        except (OSError, ValueError):
            suite = "active suite"
        if attempt.pid in processes:
            yield runner, task, attempt, scratch, suite.replace("\t", " "), processes


def scan(state, locks, limit, requested=None):
    now = time.time()
    for runner, task, attempt, scratch, suite, processes in live_attempts(state, locks, requested, limit):
        key = attempt.key(task, runner, scratch, limit)
        if (issue := attempt.issue(processes, now, limit)):
            yield key, attempt.marker, task, runner, suite, issue


def remote_attempts(state, locks):
    for runner, task, attempt, scratch, suite, processes in live_attempts(state, locks, remote_only=True):
        phase_path = attempt.output.with_suffix(attempt.output.suffix + ".remote-phase")
        try:
            phase, = read_record(phase_path)
        except (OSError, ValueError):
            continue
        if phase not in ("connecting", "queued", "admitted"):
            continue
        began = parsedate(processes[attempt.pid][1])
        if began is None or calendar.timegm(began) > attempt.stamp // 1_000_000_000:
            continue
        stamp_path = phase_path.with_suffix(phase_path.suffix + ".since")
        phase_since = attempt.stamp / 1e9
        try:
            if read_record(stamp_path) == [phase]:
                phase_since = max(phase_since, owned_file(stamp_path).st_mtime)
        except (OSError, ValueError):
            pass
        try:
            if owned_file(attempt.receipt).st_mtime_ns != attempt.stamp:
                continue
        except OSError:
            continue
        yield {"phase": phase, "phase_since": phase_since, "attached_since": attempt.stamp / 1e9,
               "label": f"{task} ({suite})",
               "identity": attempt.key(task, runner, scratch, 0)}


def main():
    state, locks = map(Path, sys.argv[1:3])
    if sys.argv[3] == "eligible":
        key = sys.argv[4]
        if not re.fullmatch(
            r"test-run-stall:[A-Za-z0-9][A-Za-z0-9_.-]*:[1-9][0-9]*:fm-test-run\.[A-Za-z0-9]+:"
            r"(?:out\.[0-9]+\.pid|w[0-9]+/output\.pid):[1-9][0-9]*:[0-9]+:[1-9][0-9]{0,8}",
            key,
        ):
            return 1
        return 0 if next(scan(state, locks, int(key.rsplit(":", 1)[1]), key), None) else 1
    for row in scan(state, locks, int(sys.argv[3])):
        print(*row, sep="\t")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, subprocess.SubprocessError) as error:
        print(f"test progress probe: {error}", file=sys.stderr)
        sys.exit(2)
