#!/usr/bin/env python3
"""Check a pause's [wait-job=NAME] or [wait-pid=PID] references.

Exit 0 when a referenced job has stopped or needs verification,
1 when the wait is still pending, including an intentional park,
2 without an actionable process reference, and 3 when an explicit job
wait has only verified running references. Durable job names appearing
in old declarations are recognized without migration.

--running STATE lists exact, currently verified job-only waits for one
watcher pass. Absence from that list never means a job is finished.

--active STATE TASK prints the names of active jobs that still own a wait.
--result STATE TASK LINE describes the specific result or lost proof at
handoff. It prints nothing for a wait that is still pending.
[wait-own-jobs=...] uses that set independent of the status log.
An unreadable job record exits 4 when evaluating the owned set.
"""
import json
import os
from pathlib import Path
import re
import runpy
import subprocess
import sys
import time


def live(pid):
    try:
        number = int(pid)
        if number <= 0:
            return False
        os.kill(number, 0)
        # Avoid a process per job where the kernel exposes process state.
        # The command name in parentheses can itself contain a closing ')'.
        if sys.platform == 'linux' and str(pid) == str(number):
            try:
                status = Path(f"/proc/{number}/stat").read_bytes().rpartition(b") ")[2]
                if len(status) > 1 and status[1:2] == b" ":
                    return status[:1] != b"Z"
            except OSError:
                pass
        result = subprocess.run(['ps', '-o', 'stat=', '-p', str(pid)],
                                capture_output=True, text=True, check=False)
        return result.returncode == 0 and bool(result.stdout.strip()) and not result.stdout.strip().startswith('Z')
    except (OSError, ValueError, TypeError, OverflowError):
        return False


def job_wait_state(path, *, worker_job=None):
    if path.parent.is_symlink() or path.is_symlink() or not path.is_file():
        raise ValueError('job record unavailable')
    marker = path.with_suffix('.no-wait')
    if not marker.is_symlink() and marker.is_file():
        return None
    item = json.loads(path.read_text())
    if not isinstance(item, dict):
        raise ValueError('invalid durable job record')
    if worker_job is not None and worker_job(item) != 'worker':
        return None
    status = item.get('state')
    # Registration age cannot settle a wait for a job that has yet to start.
    if status == 'pending':
        return status
    if status in ('starting', 'stopping'):
        return status if time.time() - path.stat().st_mtime < 60 else None
    if status == 'running':
        if live(item.get('pid')):
            return status
        # The runner still owns the result while the output filter drains.
        # A lost child PID alone cannot prove a terminal transition.
        if runpy.run_path(str(TASK_JOB))['runner_owns_result'](path):
            return 'finishing'
        return None
    if status in ('done', 'failed', 'stopped'):
        return None
    raise ValueError('unrecognized durable job state')


TASK_JOB = Path(__file__).resolve().with_name('fm-task-job.py')


def active_jobs(directory):
    job_kind = runpy.run_path(str(TASK_JOB))['job_kind']
    try:
        return sorted(path.stem for path in directory.iterdir() if path.suffix == '.json'
                      and re.fullmatch(r'[A-Za-z0-9_-][A-Za-z0-9._-]*', path.stem)
                      and job_wait_state(path, worker_job=job_kind))
    except FileNotFoundError:
        if not directory.exists():
            return []
        sys.exit(4)
    except (OSError, ValueError, TypeError, KeyError, AttributeError):
        sys.exit(4)


def check(state, task, line):
    directory = Path(state) / (task + '.jobs')
    if line.startswith('paused: [wait-own-jobs='):
        return 1 if active_jobs(directory) else 0
    names = re.findall(r'\[wait-job=([A-Za-z0-9_.-]+)\]', line)
    pids = re.findall(r'\[wait-pid=([1-9][0-9]*)\]', line)
    verified = bool(names) and line.count('[wait-job=') == len(names) and line.count('[wait-pid=') == len(pids)
    if not names and not pids and directory.is_dir():
        # A finished "check" must never satisfy a wait for "final-check".
        words = set(re.findall(r'[A-Za-z0-9_-][A-Za-z0-9_.-]*', line))
        names = [p.stem for p in directory.glob('*.json') if p.stem in words]
    if not names and not pids:
        return 2

    for name in names:
        try:
            status = job_wait_state(directory / (name + '.json'))
            if status is None:
                return 0
            verified = verified and status == 'running'
        except (OSError, ValueError, TypeError):
            return 0
    for pid in pids:
        # A process that is gone ended its work, whoever owned it: it is outside
        # every scope once it exits, so ownership is asked only of a live one.
        if not live(pid):
            return 0
        # A live process outside this task's own scope cannot show its work ended.
        owner = subprocess.run([sys.executable, str(Path(__file__).with_name('fm-worker-processes.py')),
                                'owns', str(Path(state) / (task + '.meta')), pid], check=False).returncode
        if owner == 1:
            return 2
        verified = verified and owner == 0
    return 3 if verified else 1


def result(state, task, line):
    """A name can release its wait without proving it passed."""
    if not re.fullmatch(r'[A-Za-z0-9_-][A-Za-z0-9._-]*', task) or check(state, task, line) != 0:
        return 1
    directory = Path(state) / (task + '.jobs')
    review = None
    for name in re.findall(r'\[wait-job=([A-Za-z0-9_-][A-Za-z0-9._-]*)\]', line):
        path = directory / (name + '.json')
        try:
            if job_wait_state(path) is not None:
                continue
            marker = path.with_suffix('.no-wait')
            if not marker.is_symlink() and marker.is_file():
                review = f'Job {name} was detached from this wait. Its result is unconfirmed.'
                continue
            item = json.loads(path.read_text())
            code = item.get('exit_code')
            status = item.get('state')
            if status in ('done', 'failed') and type(code) is int:
                verdict = 'passed' if status == 'done' and code == 0 else 'failed'
                print(f'Job {name} {verdict} (exit {code}).')
                return 0
            if status == 'failed':
                print(f'Job {name} failed before an exit code was recorded. Inspect its runner error.')
                return 0
            if status == 'stopped':
                print(f'Job {name} was stopped. No successful result was recorded.')
                return 0
            if status == 'pending':
                continue
        except (OSError, ValueError, TypeError, AttributeError):
            pass
        review = f'Check job {name}. Its terminal result cannot be verified.'
    if review:
        print(review)
        return 0
    if '[wait-pid=' in line and check(state, task, line) == 0:
        print('Recheck the process wait. No job result was confirmed.')
        return 0
    return 1


def running(state):
    for meta in state.glob("*.meta"):
        task = meta.stem
        if not re.fullmatch(r"[A-Za-z0-9_.-]+", task):
            continue
        path = state / (task + ".status")
        if path.is_symlink() or not path.is_file():
            continue
        try:
            # A trailing note, long line or ambiguous record just falls
            # back to the ordinary declaration selected by the shell.
            with path.open("rb") as f:
                length = f.seek(0, os.SEEK_END)
                f.seek(max(0, length - 8192))
                tail = f.read(8192).removesuffix(b"\n")
            _, split, last = tail.rpartition(b"\n")
            if not split and length > 8192:
                continue
            if b"[wait-job=" not in last or b"[wait-pid=" in last or b"\x00" in last:
                continue
            line = last.decode("utf-8")
            if check(state, task, line) == 3:
                print(task, line, sep="\t")
        except (OSError, UnicodeError):
            continue


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--running":
        running(Path(sys.argv[2]))
    elif len(sys.argv) == 5 and sys.argv[1] == '--result':
        sys.exit(result(*sys.argv[2:]))
    elif len(sys.argv) == 4 and sys.argv[1] == '--active':
        directory = Path(sys.argv[2]) / (sys.argv[3] + '.jobs')
        print(','.join(active_jobs(directory)))
    else:
        sys.exit(check(*sys.argv[1:]))
