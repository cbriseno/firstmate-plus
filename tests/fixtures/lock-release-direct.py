"""Direct harnesses and the real native commands; fake only pane lookup and failure."""

import base64
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time


ROOT, SCRATCH = map(Path, sys.argv[1:])
SESSION = r"""
lock=$ROOT/bin/fm-lock.sh
if [ "$1" = outgoing ]; then "$lock" >/dev/null || exit; fi
echo ready
while read -r step args; do
    case "$step" in
        wait) bin/fm-lock.sh wait-release >/dev/null 2>&1 & ;;
        acquire) "$lock" ;;
        check) "$lock" transfer --check-owner ;;
        transfer) "$lock" transfer "$MARK" "$args" ;;
        interrupt) FAIL_LOCK_SWAP=1 "$lock" transfer "$MARK" "$args" ;;
        proof) "$lock" transfer-ack "$MARK" "$args" ;;
        drained) "$lock" transfer-ack "$MARK" "$args" --drained ;;
        hook) "$ROOT/bin/fm-pretool-check.sh" $args <<<'{"tool_name":"Bash","tool_input":{"command":"pwd"}}' ;;
        probe) "$ROOT/bin/fm-pretool-check.sh" <<<'{"tool_name":"Glob"}' ;;
        owner) bash -c '. "$ROOT/bin/fm-session-lock-lib.sh"; fm_session_lock_owned_by_self "$FM_HOME/state"' ;;
        drain) "$ROOT/bin/fm-wake-drain.sh" $args ;;
        fail-proof) FAIL_ACK_PROOF=1 "$ROOT/bin/fm-wake-drain.sh" $args ;;
        fail-queue) FAIL_ACK_QUEUE=1 "$ROOT/bin/fm-wake-drain.sh" $args ;;
    esac
    echo "result=$?"
done
wait
"""


def invoke(process, command, expected):
    process.stdin.write(command + "\n")
    process.stdin.flush()
    output = []
    for line in process.stdout:
        if line.startswith("result="):
            assert line.strip() == f"result={expected}", (command, line, output)
            return "".join(output)
        output.append(line)
    raise AssertionError((command, process.poll(), output))


def run(outgoing_name, portable, scoped=False):
    home = SCRATCH / (outgoing_name + "-scoped" if scoped else outgoing_name)
    state = home / "state"
    for directory in (state, home / "config", home / "data", home / "bin"):
        directory.mkdir(parents=True)
    mark = state / "relay-start.same"
    for name in ("claude", "codex"):
        (home / "bin" / name).symlink_to(shutil.which("bash"))
    fake_herdr = home / "bin/herdr"
    fake_herdr.write_text("""#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
panes = dict(line.split() for line in (Path(os.environ['FM_HOME']) / 'panes').read_text().splitlines())
if sys.argv[1:3] == ['pane', 'list']:
    result = {'panes': [{'pane_id': pane} for pane in panes]}
elif sys.argv[1:4] == ['pane', 'process-info', '--pane']:
    pane = sys.argv[4]
    result = {'process_info': {'pane_id': pane, 'shell_pid': int(panes[pane])}}
else:
    sys.exit(2)
print(json.dumps({'result': result}))
""")
    fake_herdr.chmod(0o755)
    mv = home / "bin/mv"
    mv.write_text(r"""#!/usr/bin/env bash
case "${!#}" in */.lock) [ "${FAIL_LOCK_SWAP:-0}" = 0 ] || exit 1 ;; esac
case "${!#}" in */.wake-queue) [ "${FAIL_ACK_QUEUE:-0}" = 0 ] || exit 1 ;; esac
if [ "${FAIL_ACK_PROOF:-0}" = 1 ] && [[ ${!#} == */.lock-retired.* ]] &&
    [ "$(sed -n '5p' "${@: -2:1}")" = acknowledged ]; then
    exit 1
fi
exec "$REAL_MV" "$@"
""")
    mv.chmod(0o755)
    ps = home / "bin/ps"
    ps.write_text(r"""#!/usr/bin/env bash
[ "${1:-}" != -A ] || printf 'scan\n' >> "$PS_SCAN_LOG"
if [ "${1:-}" = -o ] && [ "${2:-}" = pid= ] && [ "${3:-}" = -p ]; then
    printf '%s\n' "$4" >> "$PS_PID_PROBE_LOG"
fi
if [ -s "$PS_SCAN_LOG" ] && [ -f "$PS_REUSE_PID" ]; then
    read -r reused_pid < "$PS_REUSE_PID"
    if [ "$*" = "-o lstart= -p $reused_pid" ]; then
        printf '%s\n' 'Thu Jan  1 00:00:00 1970'
        exit 0
    fi
fi
exec "$REAL_PS" "$@"
""")
    ps.chmod(0o755)
    scans = home / "ps-scans"
    probes = home / "ps-pid-probes"
    env = dict(os.environ, ROOT=str(ROOT), FM_HOME=str(home), FM_ROOT_OVERRIDE=str(ROOT),
               FM_BACKEND="herdr", HERDR_SESSION="fixture-lock-transfer", MARK=str(mark),
               FM_DIAGNOSTICS="0", REAL_MV=shutil.which("mv"),
               PS_SCAN_LOG=str(scans), PS_PID_PROBE_LOG=str(probes),
               PS_REUSE_PID=str(home / "ps-reused-pid"),
               REAL_PS=shutil.which("ps"))
    env["PATH"] = f"{home / 'bin'}:{env['PATH']}"
    if portable:
        env["FM_PROC_ROOT_OVERRIDE"] = str(home / "no-proc")

    def launch(name, role):
        process = subprocess.Popen([str(home / "bin" / name), "-c", SESSION, "_", role],
                                   stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                   cwd=ROOT, text=True, env=env)
        ready = process.stdout.readline().strip()
        assert ready == "ready", (role, ready)
        return process

    with launch(outgoing_name, "outgoing") as old, launch("codex", "incoming") as new:
        try:
            exercise(old, new, home, state, mark, env, portable, scoped)
        finally:
            for process in (new, old):
                if process.poll() is None:
                    process.terminate()
                    process.wait(timeout=3)
    retirement = state / f".lock-retired.{old.pid}"
    assert old.poll() is not None and retirement.is_file()
    with launch("codex", "observer") as observer:
        try:
            def no_ancestry_scan(label):
                scans.write_text("")
                assert not invoke(observer, "probe", 0)
                assert not scans.read_text(), f"{label}: scanned the whole process table"

            probes.write_text("")
            no_ancestry_scan("closed outgoing session")
            if sys.platform.startswith("linux"):
                assert str(old.pid) not in probes.read_text().splitlines(), (
                    "closed outgoing session: forked ps after the kernel could confirm the PID was absent"
                )
            archived = retirement.rename(state / "archived-retirement")
            no_ancestry_scan("no retired session")
            reused = state / f".lock-retired.{observer.pid}"
            # Reuse the actual retirement with a different live process at
            # its recorded PID. Its birth identity must reject the old veto.
            shutil.copyfile(archived, reused)
            no_ancestry_scan("reused PID")
        finally:
            observer.terminate()
            observer.wait(timeout=3)
    print(f"ok: {outgoing_name} to Codex, portable identity={portable}, exclusive authority and original ack")


def exercise(old, new, home, state, mark, env, empty, scoped):
    # No pane, launch record, marker or writable claim is needed for admission.
    before = {p: (p.stat().st_ino, p.read_bytes()) for p in state.iterdir() if p.is_file()}
    names = set(state.iterdir())
    assert not invoke(old, "check", 0)
    assert "caller must be inside" in invoke(new, "check", 1)
    assert set(state.iterdir()) == names
    assert all((p.stat().st_ino, p.read_bytes()) == value for p, value in before.items())
    mark.touch()
    (home / "panes").write_text(f"w1:p-old {old.pid}\nw1:p-new {new.pid}\n")
    started = subprocess.check_output(["ps", "-o", "lstart=", "-p", str(old.pid)],
                                      text=True, env=dict(os.environ, LC_ALL="C", TZ="UTC")).rstrip("\n")
    identity = base64.urlsafe_b64encode(f"w1:p-old\0{0}\0{old.pid}\0{started}".encode()).decode().rstrip("=")
    record = state / f"relay-launch.{identity}"
    # Three-line records are already present in installations before the update.
    record.write_text(f"w1:p-new\n{mark}\n{started}\n")
    transfer = f"transfer {new.pid}"
    lock = state / ".lock"
    original = lock.read_bytes()
    assert "marked this attempt started" in invoke(old, transfer, 1)
    mark.write_text("started")
    assert "official lock wait" in invoke(old, transfer, 1)
    assert "caller must be inside" in invoke(new, f"transfer {old.pid}", 1)
    invoke(new, "wait", 0)
    for _ in range(50):
        table = subprocess.check_output(["ps", "-ax", "-o", "ppid=,command="], text=True)
        if any(line.split()[:1] == [str(new.pid)] and line.endswith("fm-lock.sh wait-release")
               for line in table.splitlines()):
            break
        time.sleep(0.02)
    else:
        raise AssertionError("official wait did not start")

    record.write_text(f"another-pane\n{mark}\n{started}\n")
    assert "one existing primary relay" in invoke(old, transfer, 1)
    record.write_text(f"w1:p-new\n{mark}\n{started}\n")
    assert lock.read_bytes() == original

    def enqueue(key):
        subprocess.run(["bash", "-c", '. "$ROOT/bin/fm-wake-lib.sh"; fm_wake_append check "$1" "check: $1"',
                        "_", key], env=env, check=True, timeout=15)
        return queue.read_bytes().splitlines()[-1]

    def ack(process, drained, *rows, result=0, action="drain"):
        generation = re.search(r"--recovery-generation ([A-Za-z0-9._-]+)\b", drained)[1]
        sequences = ",".join(row.split(b"\t")[1].decode() for row in rows)
        return invoke(process, f"{action} --ack {sequences} --recovery-generation {generation}", result)

    queue = state / ".wake-queue"
    handled_by_old = enqueue("handled-by-old")
    ack(old, invoke(old, "drain", 0), handled_by_old)
    (state / "held.status").write_text("paused [key=pausa-capitan]: waiting\n")
    held = enqueue("worker-idle:held")
    if scoped:
        (home / "config/local-operation").touch()
        eligible = [enqueue("existing-notice")]
        deferred = enqueue("procevent:remote-reply-fixture.1")
    else:
        eligible = [] if empty else [enqueue("existing-notice"), enqueue("other-eligible")]
    pending = queue.read_bytes()
    sidecar = state / ".lock-session"
    sidecar.write_text("existing Claude sidecar\n")
    invoke(old, f"interrupt {new.pid}", 1)
    assert (state / f".lock-retired.{old.pid}").exists()
    assert lock.read_bytes() == original
    assert sidecar.read_text() == "existing Claude sidecar\n"
    invoke(old, "owner", 0)
    invoke(new, "owner", 1)
    assert queue.read_bytes() == pending
    assert "lock transferred" in invoke(old, transfer, 0)
    assert old.poll() is None and new.poll() is None
    assert not sidecar.exists()
    assert queue.read_bytes() == pending
    assert "lock already transferred" in invoke(old, transfer, 0)
    assert "already transferred" in invoke(old, "check", 1)
    assert not invoke(new, "check", 0)
    invoke(old, "owner", 1)
    invoke(new, "owner", 0)
    proof = f"proof {new.pid}"
    invoke(new, proof, 1)
    invoke(new, f"proof {old.pid}", 1)
    assert "permissionDecision" in invoke(old, "hook --claude" if "claude" in home.name else "hook", 2)
    if empty:
        # The portable birth-time lookup is for the same PID the snapshot
        # lists. Simulate that PID changing identity as the snapshot is taken.
        scans = Path(env["PS_SCAN_LOG"])
        reused = Path(env["PS_REUSE_PID"])
        scans.write_text("")
        reused.write_text(f"{old.pid}\n")
        try:
            assert not invoke(old, "probe", 0)
            assert scans.read_text() == "scan\n"
        finally:
            reused.unlink()
    assert "transferred authority" in invoke(old, "drain", 1)
    invoke(new, "acquire", 0)
    if scoped:
        exercise_scoped(old, new, state, proof, queue, pending, eligible[0], held, deferred, enqueue)
        new.stdin.close()
        new.wait(timeout=5)
        invoke(old, proof, 1)
        return
    drained = invoke(new, "drain", 0)
    assert "handled-by-old" not in drained and "worker-idle:held" not in drained
    if eligible:
        assert "existing-notice" in drained, drained
        # The drain alone proves the successor runs; its acks are still owed.
        assert invoke(new, f"drained {new.pid}", 0).strip() == "drained"
        invoke(new, proof, 1)
        ack(old, drained, eligible[0], result=1)
        ack(new, drained, eligible[0])
        invoke(new, proof, 1)
        assert "acknowledged wakes could not be consumed safely" in ack(
            new, drained, eligible[1], result=1, action="fail-queue")
        assert queue.read_bytes().splitlines() == [held, eligible[1]]
        invoke(new, proof, 1)
        assert "could not record the relay acknowledgement" in ack(
            new, drained, eligible[1], result=1, action="fail-proof")
        assert queue.read_bytes().splitlines() == [held]
        invoke(new, proof, 1)

        # Another queue can have the same rows without proving our rename.
        committed_queue = state / "committed-queue"
        os.link(queue, committed_queue)
        other_queue = state / "other-queue"
        other_queue.write_bytes(queue.read_bytes())
        other_queue.replace(queue)
        invoke(new, "drain", 0)
        invoke(new, proof, 1)
        committed_queue.replace(queue)
        ack(new, drained, eligible[1])
    assert invoke(new, proof, 0).strip() == ("empty" if empty else "acknowledged")
    assert invoke(new, f"drained {new.pid}", 0).strip() == ("empty" if empty else "acknowledged")
    assert queue.read_bytes().splitlines() == [held] and old.poll() is None
    wrong_attempt = subprocess.run([ROOT / "bin/fm-lock.sh", "transfer-ack", str(mark) + ".other", str(new.pid)],
                                   env=env, capture_output=True, check=False, timeout=10)
    assert wrong_attempt.returncode == 1 and not wrong_attempt.stdout
    new.stdin.close()
    new.wait(timeout=5)
    invoke(old, proof, 1)
    assert "transferred its authority" in invoke(old, "acquire", 1)
    assert lock.read_bytes() == f"{new.pid}\n".encode()


def exercise_scoped(old, new, state, proof, queue, pending, selected, held, deferred, enqueue):
    receipt = state / f".lock-retired.{old.pid}"

    def proof_line():
        lines = receipt.read_text().splitlines()
        return lines[4] if len(lines) > 4 else ""

    sequence = selected.split(b"\t")[1].decode()
    row = f"{sequence} check existing-notice"
    fingerprint = invoke(new, f"drain --fingerprint-row {row}", 0).strip()
    assert re.fullmatch(r"[0-9a-f]{64}", fingerprint)
    forged = "0" * 64
    invoke(new, f"drain --select {row} --fingerprint {forged}", 1)
    assert queue.read_bytes() == pending and proof_line() == ""
    displayed = invoke(new, f"drain --select {row} --fingerprint {fingerprint}", 0)
    assert selected.decode() in displayed and "remote-reply-fixture" not in displayed
    generation = re.search(r"--recovery-generation ([A-Za-z0-9._-]+)\b", displayed)[1]
    ack = f"--ack {sequence} --recovery-generation {generation}"
    valid = f"{ack} --fingerprint {fingerprint}"
    invalid = f"{ack} --fingerprint {forged}"
    invoke(old, f"drain {valid}", 1)
    invoke(new, f"drain {invalid}", 1)
    assert queue.read_bytes() == pending
    assert "acknowledged wakes could not be consumed safely" in invoke(new, f"fail-queue {valid}", 1)
    assert queue.read_bytes() == pending
    invoke(new, proof, 1)
    before_arrival = enqueue("arrived-before-commit") + b"\n"
    assert queue.read_bytes() == pending + before_arrival
    assert "could not record the relay acknowledgement" in invoke(new, f"fail-proof {valid}", 1)
    retained = held + b"\n" + deferred + b"\n" + before_arrival
    assert queue.read_bytes() == retained
    staged = proof_line()
    assert staged.startswith("staged|") and staged.endswith(f"|pending {sequence}|acknowledged")

    # Neither matching bytes in a replacement file nor edited bytes in the
    # same inode prove that the staged queue replacement was committed.
    original = state / "committed-scoped-queue"
    replacement = state / "ambiguous-scoped-queue"
    os.link(queue, original)
    replacement.write_bytes(retained)
    replacement.replace(queue)
    invoke(new, f"drain {valid}", 1)
    assert proof_line() == staged and queue.read_bytes() == retained
    original.replace(queue)
    different = retained.replace(b"worker-idle:held", b"worker-idle:edit", 1)
    assert different != retained and len(different) == len(retained)
    queue.write_bytes(different)
    invoke(new, f"drain {valid}", 1)
    assert proof_line() == staged and queue.read_bytes() == different
    queue.write_bytes(retained)

    after_arrival = enqueue("arrived-after-commit") + b"\n"
    assert queue.read_bytes() == retained + after_arrival
    invoke(new, f"drain {invalid}", 1)
    assert proof_line() == staged
    invoke(new, proof, 1)
    invoke(new, f"drain {valid}", 0)
    assert invoke(new, proof, 0).strip() == "acknowledged"
    invoke(new, f"drain {valid}", 1)
    invoke(new, f"proof {old.pid}", 1)
    assert queue.read_bytes() == retained + after_arrival
    assert proof_line() == "acknowledged"
    print("ok: selective relay ack recovered once across native appends; held and new rows preserved")


run("codex", False)
run("claude", True)
run("codex", False, scoped=True)
