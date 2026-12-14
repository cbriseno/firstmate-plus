#!/usr/bin/env python3
"""Fingerprint the file-backed portions of watcher probes in one process.

The watcher owns evaluation and deadlines. These identities only permit it
to reuse an earlier completed evaluation. An absent or unreadable identity
does not authorize a skip.
"""

import hashlib
import os
from pathlib import Path
import re
import stat
import sys


TASK_ID = re.compile(r"[A-Za-z0-9._-]+")


def identity(path):
    try:
        info = path.lstat()
    except FileNotFoundError:
        return ()
    fields = (info.st_dev, info.st_ino, info.st_mode, info.st_size,
              info.st_mtime_ns, info.st_ctime_ns)
    if stat.S_ISLNK(info.st_mode):
        try:
            target = path.stat()
        except FileNotFoundError:
            return fields
        return (*fields, target.st_dev, target.st_ino, target.st_mode,
                target.st_size, target.st_mtime_ns, target.st_ctime_ns)
    return fields


def digest(paths, *inputs):
    snapshot = tuple((str(path), identity(path)) for path in paths)
    return hashlib.sha256(repr((inputs, snapshot)).encode("utf-8", "surrogateescape")).hexdigest()


def children(path):
    try:
        if path.is_symlink():
            return []
        return sorted(path.iterdir())
    except FileNotFoundError:
        return []


def backlog_configuration(data):
    resolved = data.resolve()
    script = Path(__file__).resolve()
    paths = [resolved.parent / ".tasks.toml", script,
             script.with_name("fm-backlog-transition-lib.sh"),
             script.with_name("fm-tasks-axi-lib.sh")]
    if os.environ.get("HOME"):
        paths.append(Path(os.environ["HOME"]) / ".tasks-axi" / "config.toml")
    return digest(paths, resolved.as_posix(), os.environ.get("TASKS_AXI_BACKEND"), os.environ.get("HOME"))


def backlog_identity(data, archive, expected_config):
    # The shell resolves the owning markdown adapter and archive through the
    # backlog library. Other adapters cannot be identified by these two files.
    path = data / "backlog.md"
    config = backlog_configuration(data)
    if (config != expected_config or not archive or not path.is_file()
            or path.is_symlink() or not os.access(path, os.R_OK)):
        return ""
    return digest([path, Path(archive)], config)


def completed_probes(state, scope, now):
    path = state / f".watch-scan-{scope}"
    if path.is_symlink():
        return {}
    try:
        lines = path.read_text(encoding="ascii").splitlines()
    except (FileNotFoundError, UnicodeError):
        return {}
    rows = {}
    for line in lines:
        fields = line.split("\t")
        if len(fields) != 7:
            continue
        task, signature, checked, due, *counts = fields
        if not re.fullmatch(r"[a-f0-9]{64}", signature):
            continue
        if not all(re.fullmatch(r"[0-9]{1,12}", value) for value in (checked, due, *counts)):
            continue
        if int(checked) <= now and (int(due) == 0 or now < int(due)):
            rows[task] = fields[1:]
    return rows


def backlog_wait_states(state, signature):
    path = state / ".backlog-wait-state"
    if path.is_symlink():
        return {}
    try:
        with path.open(encoding="ascii") as stream:
            if stream.readline().rstrip("\n") != signature:
                return {}
            return dict(line.strip().split("=", 1) for line in stream
                        if re.fullmatch(r"[A-Za-z0-9._-]+=[013456]\n?", line))
    except (FileNotFoundError, UnicodeError):
        return {}


def classification_settings():
    return sorted((key, value) for key, value in os.environ.items()
                  if key.startswith(("FM_CLASSIFY_", "FM_STATUS_"))
                  or key in ("FM_CAPTAIN_RE", "LANG", "LC_ALL", "LC_CTYPE"))


def probe_inputs(scope, state, config, data, backlog, now):
    script = Path(__file__).resolve()
    paths = [script, *(script.with_name(f"{name}.sh") for name in (
        "fm-watch", "fm-classify-lib", "fm-wake-lib", "fm-obligation-lib",
        "fm-autodispatch-pause-lib",
    )), state / ".pause-general"]
    if (state / ".pause-general").is_file():
        delegation = data / ".delegations"
        paths.extend([delegation, *children(delegation)])
    settings = classification_settings()
    settings.extend(sorted((key, value) for key, value in os.environ.items()
                           if key.startswith("FM_OBLIGATION_") or key == "FM_PARKED_ORPHAN_SECS"))
    actions = state / "primary-actions"
    if scope == "actions":
        wait_states = backlog_wait_states(state, backlog)
        paths.extend(config / name for name in (
            "obligation-seconds", "obligation-max-seconds",
            "codex-primary-action-repeat-seconds",
        ))
        paths.extend(state / name for name in (
            ".lock", ".obligation-primary-actions.received",
        ))
        tasks = {p.name for p in children(actions) if not p.is_symlink() and p.is_dir()}
        obligations = {}
        for path in state.glob(".obligation-action-*"):
            length, sep, rest = path.name[len(".obligation-action-"):].partition("-")
            if sep and length.isascii() and length.isdigit() and len(length) < 5:
                task = rest[:int(length)]
                obligations.setdefault(task, []).append(path)
    else:
        tasks = {p.stem for suffix in ("*.meta", "*.parked") for p in state.glob(suffix)}
    common = digest(paths, settings)
    completed = completed_probes(state, scope, now)
    for task in sorted(tasks):
        if not TASK_ID.fullmatch(task):
            continue
        paths = [state / f"{task}.{suffix}" for suffix in ("meta", "parked", "status")]
        wait_state = None
        if scope == "actions":
            wait_state = wait_states.get(task)
            if wait_state is None:
                continue
            paths.extend(children(actions / task))
            paths.extend(sorted(obligations.get(task, ())))
        else:
            paths.extend(state / f"{stem}{task}{suffix}" for stem, suffix in (
                ("", ".jobs"), (".parked-orphan-", ""), (".pause-notice-", ""),
                (".pause-retries-", ""), (".pause-legacy-checked-", ""),
                (".obligation-wait-", ""), (".obligation-pause-", ""),
                (".control-", ".lock/pid"), (".spawn-", ".lock/pid"),
                (".watch-pause-", ".lock/pid"),
            ))
            action_dir = actions / task
            if action_dir.is_symlink():
                continue
            paths.extend([action_dir, *children(action_dir)])
        signature = digest(paths, common, wait_state)
        prior = completed.get(task)
        row = prior if prior and prior[0] == signature else [signature]
        print("\t".join([task, *row]))


def queued_decision_statuses(state, queue):
    tasks = set()
    with queue.open(encoding="utf-8", errors="surrogateescape") as stream:
        for line in stream:
            fields = line.split("\t", 4)
            if len(fields) == 5 and fields[2] == "signal" and fields[4].startswith("needs-decision:"):
                key = fields[3]
                if key.endswith(".status") and TASK_ID.fullmatch(key[:-7]):
                    tasks.add(key)
    return (state / key for key in sorted(tasks))


def signal_inputs(scope, state, backlog_or_queue, now):
    # The shell certifies seen signals and spans with no urgent wait. A
    # configured reader can change its verdict without a file change.
    custom_reader = any(os.environ.get(f"FM_STATUS_{kind}_READER")
                        for kind in ("SPAN", "SIZE", "IDENTITY"))
    lib = Path(__file__).resolve().with_name
    common = digest([lib("fm-watch-inputs.py"), lib("fm-watch.sh"),
                     lib("fm-classify-lib.sh"), lib("fm-wake-lib.sh"),
                     lib("fm-push-transition-lib.sh")],
                    os.geteuid(), classification_settings())
    suffix = "turn-ended" if scope == "turns" else "status"
    completed = completed_probes(state, scope, now)
    if scope == "queue-status":
        candidates = queued_decision_statuses(state, Path(backlog_or_queue))
        wait_states = {}
    else:
        candidates = sorted(state.glob(f"*.{suffix}"))
        wait_states = backlog_wait_states(state, backlog_or_queue) if backlog_or_queue else {}
    for path in candidates:
        task = path.stem
        if not TASK_ID.fullmatch(task):
            continue
        meta = state / f"{task}.meta"
        parked = state / f"{task}.parked"
        state_code = wait_states.get(task)
        # An archive row is final. A current Done row may still have a
        # landing or teardown in flight, and unknown rows remain eligible.
        if state_code == "6" or (state_code == "0" and not identity(meta) and not identity(parked)):
            print(f"{task}\tclosed")
            continue
        if custom_reader:
            continue
        if scope == "queue-status":
            paths = [path, meta, state / f".{task}.open-decisions-cursor"]
        elif scope == "heartbeat":
            marker = state / (".hb-surfaced-" + task.replace(".", "_"))
            paths = [path, marker, meta]
        else:
            marker = state / (".seen-" + path.name.replace(".", "_"))
            paths = [path, marker]
        if scope in ("signals", "wait-signals"):
            paths.append(state / f".{task}.home-appends")
        if scope == "wait-signals":
            paths.append(meta)
        signature = digest(paths, common, os.access(path, os.R_OK))
        prior = completed.get(task)
        row = prior if prior and prior[0] == signature else [signature]
        print("\t".join([task, *row]))


def completion_inputs(state, config, data, now):
    # The shell certifies only a completed, nonterminal parked visit. A live
    # worker, stopping park or unknown input never gains a reusable receipt.
    if any(os.environ.get(f"FM_STATUS_{kind}_READER") for kind in ("SPAN", "SIZE", "IDENTITY")):
        return
    script = Path(__file__).resolve()
    common = digest([script, *(script.with_name(name) for name in (
        "fm-watch.sh", "fm-classify-lib.sh", "fm-control-lib.sh",
        "fm-worker-parking-lib.sh", "fm-backend.sh", "fm-obligation-lib.sh")),
        state / ".pause-general", state / ".codex-weekly-notice-park"],
        classification_settings(), str(config))
    completed = completed_probes(state, "completion", now)
    for meta in sorted(state.glob("*.meta")):
        task = meta.stem
        if not TASK_ID.fullmatch(task):
            continue
        if meta.is_symlink() or (state / f"{task}.status").is_symlink() or (state / f"{task}.parked").is_symlink():
            continue
        if not (state / f"{task}.parked").is_file():
            continue
        inbox, jobs = state / f"{task}.inbox", state / f"{task}.jobs"
        sample = state / "worker-inventory" / task
        if inbox.is_symlink() or jobs.is_symlink() or sample.parent.is_symlink() or sample.is_symlink():
            continue
        status_path = state / f"{task}.status"
        if not status_path.is_file() or (sample.exists() and not sample.is_file()):
            continue
        try:
            # Its timestamp is refreshed by the inventory producer. Other fields
            # carry the observed generation, endpoint and verdict.
            sample_fields = sample.read_text().split("\t")[1:]
        except FileNotFoundError:
            sample_fields = []
        try:
            status = status_path.read_text()
        except FileNotFoundError:
            status = ""
        # Remote dependencies may change without any local file changing.
        # Process and load waits are checked on the active declared wait by
        # the shell before it certifies a reusable visit.
        dependencies = re.findall(r"\[wait-task=([A-Za-z0-9_][A-Za-z0-9._:-]*)\]", status)
        if any(":" in dependency for dependency in dependencies):
            continue
        paths = [state / f"{task}.{suffix}" for suffix in
                 ("meta", "status", "parked", "turn-ended", "relay-ready")]
        paths.extend([inbox, *children(inbox), jobs, *children(jobs),
                      state / f".obligation-close-{task}",
                      state / f".deadline-pending-close-{task}",
                      *(state / f"{prefix}{task}" for prefix in (
                          ".pause-notice-", ".pause-retries-", ".pause-legacy-checked-",
                          ".obligation-wait-", ".obligation-pause-"))])
        if dependencies:
            source = state / ".watch-backlog-source"
            if source.is_symlink():
                continue
            try:
                source_lines = source.read_text().splitlines()
                config_signature, archive = source_lines[:2]
            except (FileNotFoundError, ValueError):
                continue
            if archive == "live":
                continue
            backlog = backlog_identity(data, archive, config_signature)
            if not backlog:
                continue
            for dependency in dependencies:
                paths.extend(state / f"{dependency}.{suffix}" for suffix in ("meta", "status", "parked"))
        else:
            backlog = ""
        if "[wait-action=" in status:
            actions = state / "primary-actions" / task
            if actions.is_symlink():
                continue
            paths.extend([actions, *children(actions)])
        signature = digest(paths, common, sample_fields, backlog)
        prior = completed.get(task)
        row = prior if prior and prior[0] == signature else [signature]
        print("\t".join([task, *row]))


def main():
    scope, *arguments = sys.argv[1:]
    try:
        if scope == "backlog-config":
            print(backlog_configuration(Path(arguments[0])))
        elif scope == "backlog":
            print(backlog_identity(Path(arguments[0]), *arguments[1:]))
        elif scope in ("actions", "waits"):
            state, config, data, backlog, now = arguments
            if backlog or scope == "waits":
                probe_inputs(scope, Path(state), Path(config), Path(data), backlog, int(now))
        elif scope in ("signals", "turns", "wait-signals", "heartbeat", "queue-status"):
            state, _, _, backlog, now = arguments
            signal_inputs(scope, Path(state), backlog, int(now))
        elif scope == "completion":
            state, config, data, _, now = arguments
            completion_inputs(Path(state), Path(config), Path(data), int(now))
        else:
            return 1
    except (OSError, RuntimeError):
        # If the tree changes during enumeration or an input cannot be
        # inspected, the shell runs the ordinary probe.
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
