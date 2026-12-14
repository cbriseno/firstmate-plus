#!/usr/bin/env python3
"""Check a pause's [wait-job=NAME] or [wait-pid=PID] references.

Exit 0 when a referenced job has stopped, is missing or needs its parked
worker to resume before dispatch, 1 when the wait is still pending,
2 without an actionable process reference, and 3 when an explicit job
wait has only verified running references. Durable job names appearing
in old declarations are recognized without migration.

--running STATE lists exact, currently verified job-only waits for one
watcher pass. Absence from that list never means a job is finished.
"""
import json
import os
from pathlib import Path
import re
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


def check(state, task, line):
    directory = Path(state) / (task + '.jobs')
    names = re.findall(r'\[wait-job=([A-Za-z0-9_.-]+)\]', line)
    pids = re.findall(r'\[wait-pid=([1-9][0-9]*)\]', line)
    verified = bool(names) and line.count('[wait-job=') == len(names) and line.count('[wait-pid=') == len(pids)
    if not names and not pids and directory.is_dir():
        names = [p.stem for p in directory.glob('*.json') if p.stem in line]
    if not names and not pids:
        return 2

    for name in names:
        try:
            path = directory / (name + '.json')
            item = json.loads(path.read_text())
            if not isinstance(item, dict):
                return 0
            status = item.get('state')
            # Registration age cannot settle a wait for a job that has yet to start.
            if status == 'pending':
                if (Path(state) / (task + '.parked')).is_file():
                    return 0
                verified = False
                continue
            if status in ('starting', 'stopping'):
                if time.time() - path.stat().st_mtime < 60:
                    verified = False
                    continue
                return 0
            if status != 'running' or not live(item.get('pid')):
                return 0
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
    else:
        sys.exit(check(*sys.argv[1:]))
