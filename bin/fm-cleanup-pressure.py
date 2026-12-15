#!/usr/bin/env python3
"""Find and contain old, CPU-bound teardown shells in one Firstmate home.

Usage: fm-cleanup-pressure.py inspect|recover HOME

Inspect is read-only. Recovery needs two CPU samples, a matching script
descriptor, birth time, account, home and an unchanged, childless leaf.
Never remove a lock, close a pane, signal a process group, or finalize a
task. A stopped shell is never resumed by a sweep. A busy action with
unrelated children is left alone. The ordinary close path must revalidate
the worktree, inbox and delivery after a failed attempt.
"""

import argparse
from collections import namedtuple
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time

Process = namedtuple("Process", "pid parent uid state age cpu born command")
MIN_AGE = 300
MIN_CPU = 60
SAMPLE_SECONDS = 2.5
MIN_SHARE = 0.4
MAX_TARGETS = 16
SHELL = re.compile(r"^bash(?:[0-9]+(?:\.[0-9]+)*)?$")


def duration(value):
    """Both BSD m:ss.hh and procps [days-]hh:mm:ss."""
    if not re.fullmatch(r"(?:[0-9]+-)?(?:[0-9]+:){1,2}[0-9]+(?:\.[0-9]+)?", value):
        raise ValueError("invalid process duration")
    days, _, remainder = value.rpartition("-")
    seconds = 0.0
    for part in remainder.split(":"):
        seconds = seconds * 60 + float(part)
    return 86400 * int(days or 0) + seconds


def command(argv, absent=False):
    result = subprocess.run(argv, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                            stdin=subprocess.DEVNULL, env=dict(os.environ, LC_ALL="C", TZ="UTC"),
                            timeout=6, check=False)
    if result.returncode and not (absent and result.returncode == 1 and not result.stdout):
        raise ValueError("process observation unavailable")
    return os.fsdecode(result.stdout)


def inventory():
    rows = {}
    for line in command(["/bin/ps", "-axo", "pid=,ppid=,uid=,stat=,etime=,time=,lstart=,comm="]).splitlines():
        fields = line.split(None, 11)
        if len(fields) < 12 or not fields[0].isdecimal():
            raise ValueError("incomplete process table")
        pid, parent, uid = map(int, fields[:3])
        if pid in rows:
            raise ValueError("ambiguous process table")
        rows[pid] = Process(pid, parent, uid, fields[3], duration(fields[4]), duration(fields[5]),
                            " ".join(fields[6:11]), fields[11].strip().rsplit("/", 1)[-1])
    if os.getpid() not in rows:
        raise ValueError("partial process table")
    return rows


def shell(row):
    return bool(row and row.pid > 1 and row.uid == os.geteuid() and SHELL.fullmatch(row.command)
                and row.state[:1] not in ("T", "t", "Z", "X"))


def descriptors(home, script, rows):
    # Only file names for this user's Bash processes. No process arguments
    # or environment, script contents or application logs are requested.
    tool = "/usr/sbin/lsof" if sys.platform == "darwin" else shutil.which("lsof")
    if not tool:
        raise ValueError("lsof unavailable")
    listing = command([tool, "-nP", "-a", "-u", str(os.geteuid()), "-c", "bash", "-d", "cwd,255",
                       "-F", "pfn"], absent=True)
    result = {}
    pid = fd = None
    for field in listing.splitlines():
        if field.startswith("p"):
            pid, fd = int(field[1:]), None
        elif field.startswith("f"):
            fd = field[1:]
        elif field.startswith("n") and shell(rows.get(pid)) and fd in ("cwd", "255"):
            name = field[1:].removesuffix(" (deleted)")
            if name.startswith("/"):
                result.setdefault(pid, {})[fd] = os.path.normpath(name)
    return {pid for pid, paths in result.items()
            if paths.get("255") == str(script) and paths.get("cwd") == str(home)}


def parents(rows):
    result = {}
    for row in rows.values():
        result.setdefault(row.parent, set()).add(row.pid)
    return result


def fingerprint(row):
    return row.pid, row.parent, row.uid, row.born, row.command


def stalled(before, after, elapsed):
    return (shell(before) and shell(after) and fingerprint(before) == fingerprint(after)
            and before.age >= MIN_AGE and before.cpu >= MIN_CPU and after.age >= before.age
            and elapsed >= SAMPLE_SECONDS and after.cpu - before.cpu >= elapsed * MIN_SHARE)


def scope(leaf, rows, opened):
    """Only a linear chain of matching teardown shells with no other work."""
    children = parents(rows)
    if children.get(leaf):
        return ()
    branch = []
    while leaf in opened and len(branch) < 32:
        if leaf in branch or not shell(rows.get(leaf)):
            return ()
        branch.append(leaf)
        parent = rows[leaf].parent
        if parent not in opened:
            return tuple(reversed(branch))
        if children.get(parent) != {leaf}:
            return ()
        leaf = parent
    return ()


def owned(state, branch, rows):
    """Require positive lifecycle ownership or an already orphaned teardown."""
    anchor = branch[0]
    if rows[anchor].parent == 1:
        return True
    locks = [state / ".watch-worker-completion.lock", *state.glob(".control-*.lock")]
    for lock in locks:
        try:
            if lock.resolve().parent != state or not lock.is_dir():
                continue
            path = lock / "pid"
            if not path.is_file() or path.is_symlink() or path.stat().st_size > 32:
                continue
            holder = path.read_bytes().strip()
            if lock.name.startswith(".control-") and holder == str(anchor).encode():
                return True
            if lock.name == ".watch-worker-completion.lock" and holder.isdigit():
                # An old pass can outlive its watcher and keep the completion
                # lock. Match ancestry without ever signalling that owner.
                ancestor = rows[anchor].parent
                for _ in range(8):
                    if not shell(rows.get(ancestor)):
                        break
                    if ancestor == int(holder) and rows[ancestor].parent == 1:
                        return True
                    ancestor = rows[ancestor].parent
        except OSError:
            continue
    return False


def eligible(rows):
    return {p.pid for p in rows.values() if shell(p) and p.age >= MIN_AGE and p.cpu >= MIN_CPU}


def progress(state, process):
    markers = list(state.glob(f".teardown-step.{process.pid}.*"))
    try:
        if len(markers) == 1 and not markers[0].is_symlink() and markers[0].is_file():
            info = markers[0].stat()
            if info.st_size < 40 and info.st_mtime >= time.time() - process.age - 2:
                name = markers[0].read_text().strip()
                if name in ("validate", "owner", "eligibility", "backlog", "delivery",
                            "quiesce", "worktree", "endpoint", "records", "release"):
                    return name, info.st_mtime_ns
    except (OSError, ValueError):
        pass
    return "unknown", None


def sweep(home, act):
    state = home / "state"
    script = home / "bin/fm-teardown.sh"
    if (state.is_symlink() or not state.is_dir() or state.stat().st_uid != os.geteuid()
            or not script.is_file() or script.resolve() != Path(__file__).resolve().with_name("fm-teardown.sh")):
        raise ValueError("not the installed cleanup home")
    before = inventory()
    possible = eligible(before)
    if not possible:
        return []
    start = time.monotonic()
    first = descriptors(home, script, before)
    candidates = {pid: scope(pid, before, first) for pid in possible & first}
    candidates = {pid: chain for pid, chain in candidates.items() if chain}
    if not candidates:
        return []
    stages = {pid: progress(state, before[chain[0]]) for pid, chain in candidates.items()}
    time.sleep(SAMPLE_SECONDS)
    after = inventory()
    elapsed = time.monotonic() - start
    found = []
    for pid, chain in sorted(candidates.items()):
        if len(found) >= MAX_TARGETS:
            break
        if not stalled(before[pid], after.get(pid), elapsed):
            continue
        fresh = inventory()
        opened = descriptors(home, script, fresh)
        if (scope(pid, after, opened) != chain or scope(pid, fresh, opened) != chain
                or any(fingerprint(before[p]) != fingerprint(after[p]) or
                       fingerprint(before[p]) != fingerprint(fresh[p]) for p in chain)):
            continue
        if progress(state, fresh[chain[0]]) != stages[pid]:
            continue
        confirmed = owned(state, chain, fresh)
        outcome = "observed"
        if act:
            # Interrupt the outer command first. A shell waiting for its
            # child then runs its own EXIT cleanup instead of continuing
            # a partly evaluated close. Never force-kill a checkout writer.
            targets = chain if confirmed else (pid,)
            outcome = "interrupted" if confirmed else "suspended"
            for target in targets:
                check = inventory()
                current = check.get(target)
                if (not shell(current) or fingerprint(current) != fingerprint(before[target])
                        or not parents(check).get(target, set()).issubset(chain)):
                    outcome = "changed"
                    break
                try:
                    os.kill(target, signal.SIGTERM if confirmed else signal.SIGSTOP)
                except ProcessLookupError:
                    outcome = "changed"
                    break
        found.append(dict(pid=pid, seconds=int(after[pid].age), cpu_seconds=int(after[pid].cpu),
                          root=chain[0], outcome=outcome, stage=stages[pid][0]))
    if act and found:
        time.sleep(SAMPLE_SECONDS)
        rows = inventory()
        for item in found:
            pid = item["pid"]
            current = rows.get(pid)
            if current is None or current.state[:1] in ("Z", "X") or fingerprint(current) != fingerprint(before[pid]):
                item["outcome"] = "exited"
            elif current.state.startswith("T"):
                item["outcome"] = "suspended"
            elif (stalled(after[pid], current, time.monotonic() - start - elapsed)
                  and not parents(rows).get(pid) and pid in descriptors(home, script, rows)
                  and progress(state, before[item["root"]]) == stages[pid]):
                # A shell which ignored TERM and is still spinning can be
                # stopped reversibly. Never escalate an old close to KILL.
                check = inventory()
                if check.get(pid) and fingerprint(check[pid]) == fingerprint(current) and not parents(check).get(pid):
                    try:
                        os.kill(pid, signal.SIGSTOP)
                    except ProcessLookupError:
                        pass
                seen = inventory().get(pid)
                item["outcome"] = ("exited" if not seen else
                                   "suspended" if seen.state.startswith("T") else "pending")
            else:
                item["outcome"] = "pending"
    return found


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=("inspect", "recover"))
    parser.add_argument("home", type=Path)
    args = parser.parse_args()
    home = args.home.resolve(strict=True)
    try:
        found = sweep(home, args.mode == "recover")
    except (OSError, ValueError, OverflowError, subprocess.SubprocessError):
        sys.exit("Firstmate cleanup pressure could not be verified")
    report = dict(at=int(time.time()), shells=found)
    if found and args.mode == "recover":
        with tempfile.NamedTemporaryFile(dir=home / "state", mode="w", delete=False) as f:
            json.dump(report, f)
            f.write("\n")
        os.replace(f.name, home / "state/.cleanup-pressure.json")
    if args.mode == "inspect" or found:
        print(json.dumps(report))


if __name__ == "__main__":
    main()
