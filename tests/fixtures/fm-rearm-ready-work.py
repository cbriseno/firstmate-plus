"""Exercise two ordinary, acknowledged wakes against one local ready task."""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time


def main():
    root, home = map(Path, sys.argv[1:3])
    harness, capacity = sys.argv[3:5]
    change_detail = len(sys.argv) > 5 and sys.argv[5] == "change-detail"
    mixed_notices = len(sys.argv) > 5 and sys.argv[5] == "mixed-notices"
    code, state, config, data = (home / name for name in ("bin", "state", "config", "data"))
    tools = home / "tools"
    product = data / "count" / "product.txt"
    shutil.copytree(root / "bin", code)
    for directory in (state, config, product.parent, tools, home / "tmp", home / "user"):
        directory.mkdir(parents=True)
    env = {
        "PATH": f"{tools}:{Path(sys.executable).parent}:/usr/bin:/bin",
        "HOME": str(home / "user"), "TMPDIR": str(home / "tmp"), "FM_HOME": str(home),
        "FM_ROOT_OVERRIDE": str(home), "FM_STATE_OVERRIDE": str(state),
        "FM_CONFIG_OVERRIDE": str(config), "FM_DATA_OVERRIDE": str(data),
        "FM_DIAGNOSTICS": "0", "FM_LIVE": "0", "FM_POLL": "1", "FM_SIGNAL_GRACE": "0",
        "FM_CHECK_INTERVAL": "600", "FM_TEST_REARM_HARNESS": harness,
        # The suite already holds a host grant. Keep its isolation settings
        # across the clean environment shared by both wakes and dispatch.
        "FM_USAGE_PROFILE": os.environ.get("FM_USAGE_PROFILE", "off"),
        "FM_GOVERNOR_DIR": str(home / "tmp" / "governor"),
        "FM_CLEANUP_AUTO": "0", "FM_BUDGETS": "0", "FM_TEST_REMOTE": "0",
    }
    if change_detail:
        env["FM_TEST_CHANGE_DETAIL"] = "1"
    if mixed_notices:
        env.update(FM_DIAGNOSTICS="1", FM_DIAGNOSTICS_HOME=str(home / "diagnostics"))
    env["CLAUDECODE" if harness == "claude" else "CODEX_THREAD_ID"] = "1"
    for binary in ("tasks-axi", "jq", "node"):
        executable = shutil.which(binary)
        assert executable, f"required fixture executable missing: {binary}"
        (tools / binary).symlink_to(executable)
    for binary in ("gh", "gh-axi", "ssh", "herdr", "tmux", "treehouse", "codex",
                   "claude", "curl", "no-mistakes"):
        command = tools / binary
        command.write_text("#!/bin/sh\nexit 1\n")
        command.chmod(0o700)

    def run(*args, check=True):
        result = subprocess.run(list(map(str, args)), cwd=home, env=env, text=True,
                                capture_output=True, timeout=120, check=False)
        if check and result.returncode:
            raise RuntimeError(f"{args[1:]}: {result.returncode}\n{result.stdout}\n{result.stderr}")
        return result

    # Check before the watcher can start a resource controller. A capacity
    # override on the last command alone would leave the watcher unprotected.
    profile = run(sys.executable, "-B", code / "fm-governor.py", "profile").stdout.strip()
    assert profile == "off FM_USAGE_PROFILE", f"rearm lost the suite profile: {profile}"

    def append_wake(kind, key, payload):
        run("bash", "-c", '. "$1"; fm_wake_append "$2" "$3" "$4"',
            "_", code / "fm-wake-lib.sh", kind, key, payload)

    def wrap(name, body):
        path = code / name
        path.rename(code / (name + ".original"))
        path.write_text("#!/bin/bash\n" + body)
        path.chmod(0o700)

    wrap("fm-capacity.sh", r"""touch "$FM_HOME/beat.json"
printf 'capacity %s\n' "$*" >> "$FM_HOME/trace"
# Exercise max-load1 against the supplied beat under the watcher's profile.
bash "$FM_HOME/bin/fm-capacity.sh.original" "$@"
rc=$?
printf 'capacity-rc %s\n' "$rc" >> "$FM_HOME/trace"
exit "$rc"
""")
    wrap("fm-autodispatch.sh", r"""set -eu
SCRIPT_DIR="$FM_HOME/bin"
STATE="$FM_STATE_OVERRIDE"
. "$SCRIPT_DIR/fm-wake-lib.sh"
. "$SCRIPT_DIR/fm-dispatch-wait-lib.sh"
if [ "${FM_TEST_CHANGE_DETAIL:-0}" = 1 ] && [ "$1" = a-first ]; then
  fm_dispatch_wait_record a-first dependency intake-project 'Registry entry is unresolved.'
  exit 3
fi
test "$1" = count
lock=$(fm_task_set_lock_path "$STATE")
fm_lock_try_acquire "$lock"
trap 'fm_lock_release "$lock"' EXIT
printf '%s\n' reserved >> "$FM_HOME/trace"
rc=0
bash "$SCRIPT_DIR/fm-capacity.sh" --admit --task-brief "$FM_HOME/data/count/brief.md" || rc=$?
if [ "$rc" -ne 0 ]; then
  [ "$rc" = 75 ]
  printf '%s\n%s\0%s\0' "$FM_HOME" count "$FM_TEST_REARM_HARNESS" > "$STATE/count.spawn-deferred"
  fm_dispatch_wait_record count capacity lane-capacity 'Fixture denied under reservation.'
  exit 75
fi
wc -l < "$FM_HOME/data/count/input.txt" > "$FM_HOME/data/count/product.txt"
printf '%s\n' product >> "$FM_HOME/trace"
""")
    (home / "trace").touch()
    (home / ".tasks.toml").write_text('backend = "markdown"\n[markdown]\npath = "data/backlog.md"\n')
    backlog = data / "backlog.md"
    backlog.write_text("## In flight\n\n## Queued\n\n## Done\n")
    for task, title in (("a-first", "Review denied scope"), ("count", "Count lines")):
        run("bash", code / "fm-tasks-axi.sh", "add", task, title, "--kind", "scout")
    original_request = backlog.read_bytes()
    (product.parent / "brief.md").write_text("Count the three local input lines.\n")
    (product.parent / "input.txt").write_text("one\ntwo\nthree\n")
    (state / ".pause-general").write_text("123\nFixture pause\na-first\ncount\n")
    original_pause = (state / ".pause-general").read_bytes()
    if mixed_notices:
        append_wake("check", "worker-idle:parked", "check: parked worker")
        append_wake("check", "branch-owned", "check: reserved for the branch")
        owner = state / ".branch-eligible-owner"
        grant = state / ".branch-eligible-rows"
        reserved = (state / ".wake-queue").read_text().splitlines()[-1]
        run("bash", code / "fm-wake-grant.sh", "activate", os.getpid(), "fixture-mixed")
        run("bash", code / "fm-wake-grant.sh", "publish", "fixture-mixed", reserved.split("\t")[1])
        owner_before, grant_before = owner.read_bytes(), grant.read_bytes()
    (config / "lane-capacity").write_text(f"2\npressure-file {home / 'beat.json'}\nmax-load1 8\n")
    (home / "beat.json").write_text(json.dumps({
        "schema": "lookout.beat", "schema_version": "1.0", "host": "fixture", "interval_s": 60,
        "machine": {"pressure": {"level": "ok", "why": []},
                    "load": {"l1": 2 if capacity == "allow" else 12},
                    "mem": {"avail_gb": 14, "total_gb": 26}, "on_battery": False},
    }))
    (state / ".last-watcher-beat").write_text("1022833:1\n")
    os.utime(state / ".last-watcher-beat", (time.time() - 1000, time.time() - 1000))
    (data / "a-first" / "brief.md").write_text("A reviewed profile awaits an applicable decision.\n")
    held_request = (str(home) + "\na-first\0--scout\0").encode()
    if not change_detail:
        (state / "a-first.spawn-deferred").write_bytes(held_request)
    kind, fact, reason = ("dependency", "intake-project", "Project directory is missing.") if change_detail else (
        "permission", "profile", "Denied by the profile owner.")
    run("bash", "-c", '. "$1"; . "$2"; fm_dispatch_wait_record a-first "$3" "$4" "$5"',
        "_", code / "fm-wake-lib.sh", code / "fm-dispatch-wait-lib.sh", kind, fact, reason)
    sequences = []
    for index, key in enumerate(("notice-one", "notice-two")):
        notices = [("check", key, f"check: {key}")]
        if mixed_notices:
            status = state / "urgent.status"
            status.write_text(f"blocked [at={int(time.time())}]: fixture status for {key}\n")
            notices.append(("signal", "urgent.status", f"blocked: {key}"))
            if index == 1:
                notices.reverse()
        for kind, row_key, payload in notices:
            append_wake(kind, row_key, payload)
        wake = run("bash", code / "fm-watch.sh")
        assert "check: rearm-resurface" in wake.stdout, wake.stdout
        if index == 0:
            assert not (state / ".spawn-retry.pid").exists(), "dispatched before the first acknowledgement"
        else:
            # Rearm may surface the notice while dispatch is still running.
            # A refusal persists its wait before any optional capacity recheck.
            outcome = ".ready-launch-result-count" if capacity == "allow" else "count.dispatch-wait"
            result = state / outcome
            for _ in range(600):
                if result.is_file():
                    break
                time.sleep(0.1)
            assert result.is_file(), f"dispatch did not finish at {key}: {(home / 'trace').read_text()}"
        assert product.exists() == (capacity == "allow" and index == 1), f"wrong product at {key}"
        presented = run("bash", code / "fm-wake-drain.sh")
        found = [row.split("\t") for row in presented.stdout.splitlines() if f"\tcheck\t{key}\t" in row]
        generation = re.search(r"--recovery-generation ([\w.-]+)", presented.stderr)
        assert len(found) == 1 and generation, (presented.stdout, presented.stderr)
        sequence = found[0][1]
        handled = [sequence]
        if mixed_notices:
            assert reserved not in presented.stdout.splitlines(), presented.stdout
            rows = [row.split("\t", 5) for row in presented.stdout.splitlines()]
            presented_notices = [row for row in rows if tuple(row[2:5]) in notices]
            assert [tuple(row[2:5]) for row in presented_notices] == notices, presented.stdout
            handled = [row[1] for row in presented_notices]
        run("bash", code / "fm-wake-drain.sh", "--ack", ",".join(handled), "--recovery-generation", generation[1])
        queue = (state / ".wake-queue").read_text().splitlines()
        assert all(row.split("\t")[1] not in handled for row in queue if "\t" in row)
        sequences.append(int(sequence))
    assert sequences[0] < sequences[1]
    if mixed_notices:
        assert "\tcheck\tworker-idle:parked\t" in (state / ".wake-queue").read_text()
        assert reserved in queue
        assert (owner.read_bytes(), grant.read_bytes()) == (owner_before, grant_before)
        diagnostic = home / "diagnostics/firstmate/events.jsonl"
        events = [json.loads(line) for line in diagnostic.read_text().splitlines()]
        assert any(event.get("operation") == "worker-completion" and event.get("stage") == "pass"
                   for event in events), "the ordinary mixed wake bypassed worker completion"
    trace = (home / "trace").read_text()
    assert trace.count("reserved\n") == 1, trace
    assert (state / ".pause-general").read_bytes() == original_pause
    if change_detail:
        actions = state / "primary-actions" / "a-first"
        notices = list(actions.glob(".check-published-dispatch-dependency-*"))
        current = list(actions.glob("dispatch-dependency-*"))
        assert len(notices) == 2 and len(current) == 1
        assert "Registry entry is unresolved." in current[0].read_text()
    else:
        assert (state / "a-first.spawn-deferred").read_bytes() == held_request
        assert (state / ".wake-queue").read_text().count("primary-action:a-first:dispatch-permission-") == 1
    if capacity == "allow":
        assert product.read_text().strip() == "3" and trace.count("product\n") == 1, trace
    else:
        assert not product.exists() and "capacity-rc 75" in trace, trace
        assert backlog.read_bytes() == original_request
        assert (state / "count.spawn-deferred").read_bytes().endswith(f"count\0{harness}\0".encode())
        assert (state / "count.dispatch-wait").read_text().startswith("capacity\tcapacity\t")
    print(f"ok - {harness} {capacity}: reserved outcome and ordered acknowledgements {sequences}")


if __name__ == "__main__":
    main()
