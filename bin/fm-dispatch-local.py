#!/usr/bin/env python3
"""Run pinned local deliveries in a dedicated, isolated Firstmate home.

Use a home with its own backlog, state and task briefs. Do not share it with a
primary. Existing holds, priority, dependencies and admission remain in force.
The operator supplies a trusted JSON file separately from the backlog. Treat
the commands as executable code. Use foreground commands and no credentials.

Example request file

  {"prepare-notes": {
    "project": "notes", "source": "/path/to/local/repo",
    "base": "<full base commit>", "worker": ["./build-and-commit"],
    "check": ["./verify"]
  }}

The task ID must match a queued ship task. Optional steps is an array of
argument arrays which may leave uncommitted edits at safe points before the
worker commits. For a reviewed return replace worker with returned containing
bundle (absolute local path), head (one commit above base) and paths (the
complete list of changed files). The bundle must advertise only HEAD.

To combine independent reviewed contributions on the receiving host, set
returned to an object with parts (an ordered array of the bundle objects
above), name and email (the approved local integration identity). Each
commit must be directly above the same base with disjoint changed paths.
Place complete bundles at their declared paths by atomic rename. The
receiver preserves their order as Git parents, uses the latest parent
timestamp in UTC and verifies the combined tree before switching releases.
The check runs on the combined candidate and again after installation.

To file new local work and its original instructions in the same submit,
add an intake object to each new request. For example

  "intake": {"title": "Check the report", "intent": "Verify all totals.",
             "priority": 1, "blocked_by": ["prepare-report"]}

Title and intent are required. Priority and blocked_by are optional. The
native board owns dependencies and changes of priority after filing. For an
existing queued ship task missing its brief, supply only title, intent and
existing=true. The task and project must match. Existing briefs stay intact.
After an interrupted filing the current or next --until run resumes the
same batch using the pinned file. A partial batch cannot launch. No
instructions are derived from a task title.

For a fully machine-verifiable ship task, use a trusted standalone
executable instead of a check array. For example

  "check": {"evidence_program": "/absolute/verify", "args": ["notes"]}

The optional args are strings. Registration pins the program's bytes and
the existing task brief. Each check runs a private copy with FM_CHECK_TASK,
FM_CHECK_HEAD and FM_CHECK_PHASE (candidate or installed). Only the installed
check receives FM_CHECK_REPORT. Write JSON there with the exact task, head
and requirements array defined by fm-dod-lib.sh. Every original line must
have status fulfilled and its own evidence. Exit zero alone never suffices.
The driver preserves existing acceptance records and uses the native close
gate. Keep the ordinary command array for tasks needing a human decision.

Register once, then run the same file. In a dedicated test home, for example

  bin/fm-dispatch-local.py --home "$LAB" register requests.json
  bin/fm-dispatch-local.py --home "$LAB" run requests.json
  bin/fm-dispatch-local.py --home "$LAB" status --explain --after 0

To add work to a foreground run without restarting it, keep the additional
requests in a separate trusted regular file and submit that file once.

  bin/fm-dispatch-local.py --home "$LAB" run requests.json --until "$LAB/stop"
  bin/fm-dispatch-local.py --home "$LAB" submit urgent.json

Submit pins the new requests for this home's current or next --until run.
If all outstanding work was submitted this way, run --until STOP_FILE
also works without an initial file, including after a restart.
Keep the submitted file available through delivery. The database keeps its
path and digest, never the commands. A lost file can be restored byte for
byte or submitted again from another path with the same task bindings.
Edits alone cannot grant new work. Use the normal holds to pause a task.
Ordinary register and one-shot run still require exclusive driver access.

Without --until, run exits with 0 for delivery, 75 when work must wait, or 1
for a blocked request or failure. To keep serving changes and deadlines,
supply --until with an absent stop file and create it to drain the current
action. Rerunning a registered request resumes its recorded phase. A changed
command or base requires a new task ID. Status needs no request file.

Use status --explain to see current holds, pauses and dependencies alongside
the last recorded wait. A present home Git index lock is reported separately
as home_git_index. Status does not reserve capacity or start workers. Use
status --after 0 to read up to 100 deadline notices. Pass the last notice ID
to read the next page, including past waits which have since cleared.
An occupied or unreadable board produces a shared wait with task null. Its
code distinguishes a busy owner from an unavailable snapshot. The driver
preserves individual deadlines and retries when serving events. If capacity
cannot be read, new launches wait for a successful check.
When the home uses a governor profile, each worker, step and verification
holds one machine job slot for the duration of its command. A busy machine
leaves the prior attempt count and deadline intact. The command's parent
retains the slot across controller loss and releases it even on timeout.
The driver writes JSON lines to stdout and command output to stderr. Keep all
work in the foreground. The timeout and exit receipt for a worker, step or
check stay with its direct parent if the controller exits. A timeout stops
the command's private process group before the driver preserves edits.
If an interrupted read-only verifier left a zero-byte receipt, the next
owner preserves it and can retry that check once on the same clean revision.
Run the same registered file to recover a check blocked by an older driver.
This never retries an uncertain worker or a reported verification failure.
Progress is kept in state/local-dispatch.
Each verified installation is the current link under project-<project>
there. A verified delivery closes its
native task with the installed revision through the normal completion gate.
After delivery the driver releases the final clean worker checkout. Status
reports released or retained. After saving any remaining local files elsewhere,
use reclaim requests.json to retry the same checks without running the work
again. Exit 75 means a checkout still needs attention. Each safe point keeps
its own Git archive. Resuming moves a matching checkout to the new attempt
or restores the archive into a fresh slot if the old copy is gone. Existing
releases stay available. An idle run with the original
registration can finish cleanup after an interruption. A local installation never updates the
original repository, publishes a branch or starts a Firstmate session.
"""
import argparse
from dataclasses import asdict
from functools import partial
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time

# Executing this tool inside a candidate must not create files that force
# custody to retain an otherwise clean checkout.
sys.dont_write_bytecode = True

from fm_dispatch import Dispatch
from fm_dispatch_evidence import Evidence, read_regular
from fm_dispatch_intake import Intake, submit as submit_intake
from fm_dispatch_events import HomeControls, serve
from fm_local_run import CombinedReturn, LocalRun, ReturnedCommit


def unique(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("duplicate request or field")
        result[key] = value
    return result


def command(value):
    if (not isinstance(value, list) or not value or not value[0]
            or not all(isinstance(arg, str) and "\0" not in arg for arg in value)):
        raise ValueError("commands must be nonempty argument arrays")
    return tuple(value)


def contribution(item):
    if not isinstance(item, dict) or set(item) != {"bundle", "head", "paths"} or not isinstance(item["paths"], list):
        raise ValueError("expected a bundle, a head and a list of paths")
    return ReturnedCommit(Path(item["bundle"]), item["head"], tuple(item["paths"]))


def requests(specs, home):
    if not isinstance(specs, dict) or not specs:
        raise ValueError("provide a nonempty task map")
    jobs = {}
    for task, spec in specs.items():
        if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,127}", task) or not isinstance(spec, dict):
            raise ValueError("invalid task or request")
        source = Path(spec.pop("source"))
        if not source.is_absolute() or not source.is_dir():
            raise ValueError(f"missing absolute local source for {task}")
        project = spec.pop("project")
        if not project:
            raise ValueError("each installation needs a project name")
        returned = None
        if "returned" in spec:
            item = spec.pop("returned")
            if isinstance(item, dict) and set(item) == {"parts", "name", "email"} and isinstance(item["parts"], list):
                returned = CombinedReturn(tuple(map(contribution, item["parts"])), item["name"], item["email"])
            else:
                returned = contribution(item)
        worker = command(spec.pop("worker")) if "worker" in spec else ()
        steps = spec.pop("steps", [])
        if not isinstance(steps, list):
            raise ValueError("steps must be an array of commands")
        intake = Intake.parse(home, spec.pop("intake")) if "intake" in spec else None
        base, check = spec.pop("base"), spec.pop("check")
        evidence = None
        if isinstance(check, dict):
            if set(check) - {"evidence_program", "args"} or not isinstance(check.get("args", []), list):
                raise ValueError("expected a verification program and optional arguments")
            check = command([check["evidence_program"], *check.get("args", [])])
            evidence = Evidence.pin(home, task, Path(check[0]), brief=intake.brief if intake else None)
        else:
            check = command(check)
        if set(spec) - {"attempts", "timeout", "retry_exit"} or any(type(n) is not int for n in spec.values()):
            raise ValueError("only integer attempts, timeout and retry_exit options are supported")
        jobs[task] = LocalRun(source.resolve(), base, worker, check, project=project, evidence=evidence, intake=intake,
                              steps=tuple(map(command, steps)), returned=returned, **spec)
    return jobs


def submission(path, expected=None):
    """Validate the same regular file bytes used for the registration digest."""
    payload = read_regular(path)
    digest = hashlib.sha256(payload).hexdigest()
    if expected is not None and digest != expected:
        raise ValueError("submitted request file changed")
    return json.loads(payload, object_pairs_hook=unique), digest


def load_submitted(home, path, digest, tasks):
    specs, _ = submission(path, digest)
    for task in tasks:
        try:
            # One temporarily unavailable source must not strand its siblings.
            yield task, requests({task: specs[task]}, home)[task]
        except (OSError, ValueError, TypeError, KeyError):
            continue


def report(value):
    print(json.dumps(value, sort_keys=True), flush=True)


def changed(decision):
    report(asdict(decision))


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--home", type=Path, required=True)
    ops = parser.add_subparsers(dest="action", required=True)
    status = ops.add_parser("status")
    status.add_argument("--explain", action="store_true", help="Include current board controls for open tasks")
    status.add_argument("--after", type=int, metavar="ID", help="Read deadline notices after this ID")
    ops.add_parser("register").add_argument("requests", type=Path)
    ops.add_parser("submit", help="Add trusted work to the current or next --until run").add_argument(
        "requests", type=Path)
    ops.add_parser("reclaim").add_argument("requests", type=Path)
    run = ops.add_parser("run")
    run.add_argument("requests", type=Path, nargs="?")
    run.add_argument("--until", type=Path, metavar="STOP_FILE")
    args = parser.parse_args()
    home = args.home.resolve(strict=True)
    state = home / "state"
    root = state / "local-dispatch"
    if not state.is_dir() or state.is_symlink() or root.is_symlink():
        parser.error("expected a dedicated home with a local state directory")
    if args.action == "status":
        if args.after is not None and not 0 <= args.after < 2 ** 63:
            parser.error("expected a nonnegative SQLite notice ID")
        result = {"tasks": [], "waits": []}
        if (root / "dispatch.sqlite3").is_file():
            result = Dispatch(root, {}).status(after=args.after)
        elif args.after is not None:
            result["notices"] = []
        if args.explain:
            from fm_owned_wait import snapshot
            from fm_wait_sources import home_index_wait
            pending = [row["task"] for row in result["tasks"] if row["phase"] not in ("delivered", "blocked")]
            result["board"] = HomeControls(home).explain(pending)
            if locks := snapshot(state, home_index_wait(home), time.time()):
                result["home_git_index"] = locks[0]
        report(result)
        return 0
    if os.path.lexists(state / ".lock"):
        parser.error("this home has a primary owner record")
    if args.action == "submit":
        path = args.requests.absolute()
        specs, digest = submission(path)
        jobs = requests(specs, home)
        engine = Dispatch(root, jobs)
        if any(job.intake for job in jobs.values()):
            submit_intake(home, engine, path, digest)
        else:
            engine.submit(path, digest)
        report({"submitted": sorted(jobs)})
        return 0
    if args.requests is None and not args.until:
        parser.error("one-shot run requires a request file")
    jobs = requests(json.loads(args.requests.read_bytes(), object_pairs_hook=unique), home) if args.requests else {}
    controls = HomeControls(home)
    engine = Dispatch(root, jobs, completion=controls)
    with (root / "driver.lock").open("a") as lease:
        fcntl.flock(lease, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if args.action == "register":
            if any(job.intake for job in jobs.values()):
                parser.error("use submit for a request with intake")
            engine.register()
            report({"registered": sorted(jobs)})
            return 0
        if args.action == "reclaim":
            checkouts = engine.reclaim(controls.admission)
            report({"checkouts": checkouts})
            return 0 if all(state == "released" for state in checkouts.values()) else 75
        engine.require_registered(include_submitted=bool(args.until))
        engine.resume_checks(controls.order, controls.admission)
        if args.until:
            serve(engine, controls.order, controls.admission, controls.inputs(jobs), args.until.absolute(),
                  notify=changed, load_submitted=partial(load_submitted, home))
            return 0
        blocked = set()
        while True:
            result = engine.advance(controls.order, controls.admission)
            changed(result)
            if result.state == "blocked" and result.task not in blocked:
                blocked.add(result.task)
                continue
            if result.state not in ("delivered", "reordered"):
                break
        phases = [row["phase"] for row in engine.status()["tasks"] if row["task"] in jobs]
        if "blocked" in phases:
            return 1
        return 0 if all(phase == "delivered" for phase in phases) else 75


if __name__ == "__main__":
    os.umask(0o077)
    try:
        sys.exit(main())
    except BlockingIOError:
        sys.exit("another local dispatch owns this home")
    except (KeyError, TypeError, ValueError, OSError, RuntimeError, subprocess.SubprocessError) as error:
        sys.exit(f"local dispatch failed: {error}")
