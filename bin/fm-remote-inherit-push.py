#!/usr/bin/env python3
"""Run and replay the private plan staged by fm-remote-inherit-push.sh."""

from collections import deque
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys


def send(on, mate, generation, stage, number, fields):
    verb, rel, size, digest = fields
    put = verb in ("put", "managed-put")
    command = [on]
    if put:
        command.append("--stdin")
    command.extend((mate, "fm-remote-inherit.sh", verb, rel, size, digest, generation))
    source = stage / f"item.{number}.snapshot" if put else os.devnull
    with open(source, "rb") as stdin, (stage / f"item.{number}.out").open("wb") as stdout, (
        stage / f"item.{number}.err"
    ).open("wb") as stderr:
        try:
            return subprocess.Popen(command, stdin=stdin, stdout=stdout, stderr=stderr)
        except OSError as exc:
            stderr.write(f"error: cannot start inheritance of {rel}: {exc}\n".encode())
            return None


def replay(stage, launched, results):
    status = 0
    for number, fields in launched:
        verb, rel, *_ = fields
        if verb == "skip":
            print(f"unchanged: {rel}", flush=True)
            continue
        with (stage / f"item.{number}.out").open("rb") as stream:
            shutil.copyfileobj(stream, sys.stdout.buffer)
        sys.stdout.buffer.flush()
        rc = results[number]
        if rc == 2 and verb.startswith("managed-"):
            print(f"error: remote config receiver needs an update before syncing {rel}", file=sys.stderr)
        else:
            with (stage / f"item.{number}.err").open("rb") as stream:
                shutil.copyfileobj(stream, sys.stderr.buffer)
            sys.stderr.buffer.flush()
        if rc and (status == 0 or rc == 255):
            status = rc
    return status


def main(stage, on, mate, generation, jobs):
    plan = deque(enumerate((line.split("\t") for line in (stage / "plan").read_text().splitlines()), 1))
    running = {}
    launched = []
    results = {}
    failed = False
    try:
        while running or (plan and not failed):
            if running:
                # With no slot to fill, block for a child exit. Before using
                # any free slot, reap completions already available.
                block = failed or not plan or len(running) >= jobs
                pid, status = os.waitpid(-1, 0 if block else os.WNOHANG)
                if pid:
                    number, process = running.pop(pid)
                    process.returncode = os.waitstatus_to_exitcode(status)
                    rc = process.returncode
                    results[number] = 128 - rc if rc < 0 else rc
                    failed |= rc != 0
                    continue
            item = plan.popleft()
            number, fields = item
            launched.append(item)
            if fields[0] == "skip":
                continue
            process = send(on, mate, generation, stage, number, fields)
            if process is None:
                results[number] = 127
                failed = True
            else:
                running[process.pid] = number, process
    finally:
        for _, process in running.values():
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
    return replay(stage, launched, results)


if __name__ == "__main__":
    stage, on, mate, generation, jobs = sys.argv[1:]
    # Unwind the pool before the shell removes the private staging directory.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    sys.exit(main(Path(stage), on, mate, generation, int(jobs)))
