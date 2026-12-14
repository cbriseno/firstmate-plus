#!/usr/bin/env python3
"""Capture and check focal evidence for fm-task-status.sh local review delivery.

The review scope is data/<task>/review-focus.json, prepared with the task's
approved plan. It maps each focus ID to a positive integer timeout_seconds
and two checks, candidate and control. Each check has an argv array and an
exact output line from the project's executor, for example its named test
verdict. The candidate must exit 0. The control has an exit field (1-123)
and must fail at the named assertion when given the planned counterexample.
The timeout bounds the executor separately from any product deadline it tests.

For each focus and role, use fm-task-status.sh TASK review-evidence SHA
FOCUS ROLE -- COMMAND [ARGS...] from a clean candidate. Supply the exact
approved command explicitly. For a control against a previous version the
command prepares that fixture outside the clean candidate copy. Use explicit
executor arguments for relevant settings and keep secrets out of argv.

The producer saves the native exit, redacted transcript, invocation and
duration in data/<task>/review-evidence/<SHA>/<FOCUS>.<ROLE>.json. The delivery
owner reuses these results without executing project commands. A task with
no focus definition keeps the legacy path with a warning. A defined scope
requires every candidate and control for that scope and SHA.
"""

import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import stat
import subprocess
import sys
import tempfile
import time


BIN = Path(__file__).resolve().parent
ROLES = ("candidate", "control")
FOCUS = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")
SHA = re.compile(r"(?:[0-9a-f]{40}|[0-9a-f]{64})")


def unique_keys(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"duplicate JSON key {key}")
        result[key] = value
    return result


def read_json(path):
    if not stat.S_ISREG(path.lstat().st_mode):
        raise ValueError(f"{path.name} must be a regular file")
    with path.open(encoding="utf-8") as stream:
        return json.load(stream, object_pairs_hook=unique_keys)


def read_scope(path):
    scope = read_json(path)
    if not isinstance(scope, dict) or not scope:
        raise ValueError("review-focus.json must declare at least one focus")
    for name, focus in scope.items():
        if (not FOCUS.fullmatch(name) or not isinstance(focus, dict)
                or focus.keys() != {"timeout_seconds", *ROLES}):
            raise ValueError(f"invalid focus {name!r}")
        bound = focus.get("timeout_seconds")
        if type(bound) is not int or bound < 1:
            raise ValueError(f"{name}: timeout_seconds must be a positive integer")
        for role in ROLES:
            check = focus.get(role)
            fields = {"argv", "line", "exit"} if role == "control" else {"argv", "line"}
            if not isinstance(check, dict) or check.keys() != fields:
                raise ValueError(f"{name}: malformed {role} check")
            argv = check.get("argv")
            line = check.get("line")
            if (not isinstance(argv, list) or not argv or not argv[0]
                    or not all(isinstance(arg, str) and "\x00" not in arg for arg in argv)
                    or not isinstance(line, str) or not line.strip() or line.splitlines() != [line]):
                raise ValueError(f"{name} {role}: expected argv and one exact verdict line")
        control_exit = focus["control"].get("exit")
        if type(control_exit) is not int or not 1 <= control_exit <= 123:
            raise ValueError(f"{name} control: expected a failing assertion exit (1-123)")
    return scope


def scope_digest(scope):
    return hashlib.sha256(json.dumps(scope, sort_keys=True).encode("utf-8")).hexdigest()


def evidence_path(task_data, sha, name, role):
    return task_data / "review-evidence" / sha / f"{name}.{role}.json"


def verdict(check, role, exit_code, output):
    expected_exit = check["exit"] if role == "control" else 0
    return exit_code == expected_exit and check["line"] in output.splitlines()


def require_clean_head(worktree, sha):
    git = ["git", "-C", worktree]
    head = subprocess.check_output([*git, "rev-parse", "--verify", "HEAD^{commit}"], text=True).strip()
    if head != sha:
        raise ValueError(f"assigned copy is at {head}, expected {sha}")
    if subprocess.check_output([*git, "status", "--porcelain=v1", "--untracked-files=all",
                                "--ignore-submodules=none"]):
        raise ValueError("review evidence requires a clean candidate copy")


def capture(task_data, sha, scope, identity, worktree, name, role, command):
    if name not in scope or role not in ROLES:
        raise ValueError(f"{name} {role}: check is outside the declared focus")
    focus = scope[name]
    check = focus[role]
    if command != check["argv"]:
        raise ValueError(f"{name} {role}: command differs from the declared check")
    require_clean_head(worktree, sha)
    executor = [
        "bash", "-c", '. "$1"; shift; fm_run_timed "$@"',
        "fm-review-evidence", str(BIN / "fm-timeout-lib.sh"), str(focus["timeout_seconds"]),
        *command,
    ]
    started = time.monotonic()
    run = subprocess.run(executor, cwd=worktree, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    duration_ms = round((time.monotonic() - started) * 1000)
    output = subprocess.run(
        [sys.executable, str(BIN / "fm-redact-log.py")],
        input=run.stdout.decode("utf-8", errors="replace"), text=True,
        stdout=subprocess.PIPE, check=True,
    ).stdout
    if run.returncode == 124:
        raise ValueError(f"{name} {role}: executor deadline expired ({duration_ms} ms)")
    if not verdict(check, role, run.returncode, output):
        raise ValueError(f"{name} {role}: expected executor verdict absent (exit {run.returncode})")
    require_clean_head(worktree, sha)
    if read_scope(task_data / "review-focus.json") != scope:
        raise ValueError("focus contract changed during the check")
    path = evidence_path(task_data, sha, name, role)
    path.parent.mkdir(parents=True, exist_ok=True)
    record = dict(identity, sha=sha, scope=scope_digest(scope), focus=name, role=role,
                  argv=command, exit=run.returncode, duration_ms=duration_ms, output=output)
    temp = None
    try:
        with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, encoding="utf-8", delete=False) as stream:
            temp = Path(stream.name)
            json.dump(record, stream, ensure_ascii=False)
            stream.write("\n")
        os.replace(temp, path)
    finally:
        if temp is not None:
            temp.unlink(missing_ok=True)
    print(f"{path} ({duration_ms} ms, {shlex.join(command)})")


def verify(task_data, sha, scope, identity):
    digest = scope_digest(scope)
    for name, focus in scope.items():
        for role in ROLES:
            label = f"{name} {role}"
            try:
                record = read_json(evidence_path(task_data, sha, name, role))
            except FileNotFoundError:
                raise ValueError(f"{label}: missing evidence") from None
            except (ValueError, OSError) as error:
                raise ValueError(f"{label}: unreadable evidence ({error})") from None
            fields = {"sha", "scope", "focus", "role", "argv", "exit", "duration_ms", "output", *identity}
            if (not isinstance(record, dict) or not fields <= record.keys()
                    or type(record["exit"]) is not int or type(record["duration_ms"]) is not int
                    or record["duration_ms"] < 0 or not isinstance(record["output"], str)):
                raise ValueError(f"{label}: incomplete evidence")
            if any(record[key] != value for key, value in identity.items()):
                raise ValueError(f"{label}: evidence belongs to another task or project")
            if record["sha"] != sha:
                raise ValueError(f"{label}: evidence belongs to another SHA")
            check = focus[role]
            if (record["scope"], record["focus"], record["role"], record["argv"]) != (
                digest, name, role, check["argv"],
            ):
                raise ValueError(f"{label}: evidence belongs to a different focus contract")
            if not verdict(check, role, record["exit"], record["output"]):
                raise ValueError(f"{label}: expected executor verdict absent in evidence")


def main(args):
    action, data, sha, project, worktree, *rest = args
    if not SHA.fullmatch(sha):
        raise ValueError("expected a full lowercase Git SHA")
    task_data = Path(data).resolve()
    identity = {"task_data": str(task_data), "project": str(Path(project).resolve())}
    try:
        scope = read_scope(task_data / "review-focus.json")
    except FileNotFoundError:
        if action != "verify" or (task_data / "review-evidence").exists():
            raise ValueError("review-focus.json is missing") from None
        print("warning: review-focus.json is undefined; continuing without declared review focuses",
              file=sys.stderr)
        return
    if action == "verify":
        verify(task_data, sha, scope, identity)
    else:
        name, role, separator, *command = rest
        if separator != "--":
            raise ValueError("pass the declared command after --")
        capture(task_data, sha, scope, identity, worktree, name, role, command)


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        print(f"error: review evidence: {error}", file=sys.stderr)
        sys.exit(2)
