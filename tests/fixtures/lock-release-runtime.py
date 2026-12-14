#!/usr/bin/env python3
"""Real process ancestry and private Unix metadata server for lock release."""

import base64
import hashlib
import json
import os
from pathlib import Path
import re
import socket
import struct
import subprocess
import sys
import threading
import time


ROOT, SCRATCH = map(Path, sys.argv[2:])
SERVER = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
ENDPOINT = SCRATCH / "native.sock"
SERVER.bind(str(ENDPOINT))
SERVER.listen()
META = {}
CALLS = []
ERRORS = []


def take(stream, size):
    data = b""
    while len(data) < size:
        chunk = stream.read(size - len(data))
        if not chunk:
            raise EOFError()
        data += chunk
    return data


def serve():
    while True:
        conn, _ = SERVER.accept()
        try:
            stream = conn.makefile("rb", buffering=0)
            request = b""
            while b"\r\n\r\n" not in request:
                request += take(stream, 1)
            headers = dict(line.split(b": ", 1) for line in request.split(b"\r\n")[1:] if b": " in line)
            key = base64.b64encode(hashlib.sha1(headers[b"Sec-WebSocket-Key"] + b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11").digest())
            conn.sendall(b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " + key + b"\r\n\r\n")
            while True:
                first, second = take(stream, 2)
                assert first == 0x81 and second & 128
                size = second & 127
                if size == 126:
                    size = struct.unpack("!H", take(stream, 2))[0]
                elif size == 127:
                    size = struct.unpack("!Q", take(stream, 8))[0]
                mask, payload = take(stream, 4), take(stream, size)
                request = json.loads(bytes(c ^ mask[i % 4] for i, c in enumerate(payload)))
                method = request["method"]
                CALLS.append(method)
                assert method in ("initialize", "initialized", "thread/read", "thread/loaded/list")
                if "id" not in request:
                    continue
                if method == "initialize":
                    result = {}
                elif method == "thread/loaded/list":
                    result = {"data": list(META.get("loaded", [])), "nextCursor": META.get("cursor")}
                else:
                    sid = request["params"]["threadId"]
                    row = META["threads"][sid]
                    result = {"thread": {"id": sid, "cwd": row[0], "status": {"type": row[1]}}}
                payload = json.dumps({"id": request["id"], "result": result}).encode()
                header = bytes([0x81, len(payload)]) if len(payload) < 126 else b"\x81\x7e" + struct.pack("!H", len(payload))
                conn.sendall(header + payload)
        except (EOFError, BrokenPipeError, ConnectionResetError):
            pass
        except Exception as error:
            ERRORS.append(repr(error))
        finally:
            stream.close()
            conn.close()


threading.Thread(target=serve, daemon=True).start()


def run(command, env, expected=0):
    timeout = 60 if "--relay-start" in command or "transfer" in command else 12
    result = subprocess.run(command, env=env, text=True, capture_output=True, timeout=timeout)
    assert result.returncode == expected, (command, result.returncode, result.stdout, result.stderr)
    return result.stdout


# Every case uses this one private runtime process and executable. Sample their
# invariant identity once; each public release still verifies it independently.
RUNTIME_ENV = dict(os.environ, FM_HOME=str(SCRATCH / "identity-home"), CODEX_THREAD_ID="outgoing", FM_LIVE="0")
for key in ("FM_ROOT_OVERRIDE", "FM_STATE_OVERRIDE", "FM_PROC_ROOT_OVERRIDE", "CLAUDE_PID", "CLAUDE_CODE_SESSION_ID",
            "GIT_DIR", "GIT_COMMON_DIR", "GIT_WORK_TREE"):
    RUNTIME_ENV.pop(key, None)
(SCRATCH / "identity-home/state").mkdir(parents=True)
RUNTIME_IDENTITY = run(["bash", "-c", '. "$1/bin/fm-wake-lib.sh"; fm_pid_identity "$2"',
                        "fixture", str(ROOT), str(os.getpid())], RUNTIME_ENV).strip()
EXECUTABLE = str(Path(sys.executable).resolve())
EXECUTABLE_HASH = hashlib.sha256(Path(EXECUTABLE).read_bytes()).hexdigest()


def fixture(label):
    home = SCRATCH / label
    home.mkdir()
    (home / "state").mkdir()
    (home / "bin").mkdir()
    (home / "AGENTS.md").write_text("fixture\n")
    subprocess.run(["git", "init", "-q", str(home)], check=True)
    state = home / "state"
    (state / ".lock").write_text(str(os.getpid()) + "\n")
    env = dict(RUNTIME_ENV, FM_HOME=str(home))
    binding = {"schema": "fm-codex-primary-ingress.v1", "home": str(home), "thread": "outgoing",
               "owner_pid": os.getpid(), "executable": EXECUTABLE,
               "executable_sha256": EXECUTABLE_HASH,
               "remote": "unix://" + str(ENDPOINT),
               "guard": [RUNTIME_IDENTITY, ENDPOINT.stat().st_dev, ENDPOINT.stat().st_ino, (state / ".lock").stat().st_ino]}
    binding_file = state / ".codex-primary-ingress.json"
    binding_file.write_text(json.dumps(binding))
    binding_file.chmod(0o600)
    META.clear()
    META.update(threads={"outgoing": [str(home), "notLoaded"]}, loaded=[])
    command = ["bash", str(ROOT / "bin/fm-lock.sh"), "release", "--authority", "approved fixture handoff", "--receipt", str(home / "receipt")]
    return home, env, command, binding_file


fake = SCRATCH / "direct/codex"
fake.parent.mkdir()
fake.symlink_to("/bin/bash")
acquire = [str(fake), "-c", 'bash "$1/bin/fm-lock.sh"; rc=$?; exit "$rc"', "successor", str(ROOT)]


def legacy_release():
    home, env, command, binding = fixture("closed-session")
    lock = home / "state/.lock"
    original = lock.stat().st_ino
    assert "held by live harness" in run(["bash", str(ROOT / "bin/fm-lock.sh"), "status"], env)
    # The ordinary acquisition refusal remains intact while the shared daemon lives.
    run(acquire, env, 1)
    (home / "state/.lock-session").write_text("outgoing\n")
    assert json.loads(run(command, env))["state"] == "released"
    receipt = json.loads((home / "receipt/outgoing-retired.json").read_text())
    assert receipt["sid"] == "outgoing" and receipt["authority"] == "approved fixture handoff"
    assert receipt["former_lock_pid"] == str(os.getpid()) and receipt["at"].endswith("Z")
    assert receipt["signals_sent"] is False and receipt["daemon_stopped"] is False
    assert receipt["state"] == "released" and receipt["session_status"] == "notLoaded"
    assert (home / "receipt/predecessor.lock.retired").stat().st_ino == original
    assert (home / "receipt/predecessor.lock-session.retired").read_text() == "outgoing\n"
    assert not lock.exists()
    assert json.loads(run(command, env))["state"] == "already-released"
    run(acquire, env)
    successor = lock.read_bytes()
    assert json.loads(run(command, env))["state"] == "already-released" and lock.read_bytes() == successor
    assert SERVER.fileno() >= 0 and not ERRORS
    print("ok - live shared daemon, closed session, preserved receipt, successor acquisition and idempotent replay")


herdr = SCRATCH / "bin/herdr"
herdr.write_text("""#!/usr/bin/env python3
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
herdr.chmod(0o755)


def shared_relay(legacy=False, automatic=False):
    home, env, command, registration = fixture("relay-automatic" if automatic else
                                               "relay-legacy" if legacy else "relay-bound")
    state = home / "state"
    (home / "bin").rmdir()
    (home / "bin").symlink_to(ROOT / "bin")
    env.update(FM_BACKEND="herdr", HERDR_SESSION="fixture-release-relay",
               PATH=f"{herdr.parent}:{env['PATH']}", FM_DIAGNOSTICS="0")
    incoming_env = dict(env)
    incoming_env.pop("CODEX_THREAD_ID")
    script = r"""
wait_pid=
trap '[ -z "$wait_pid" ] || kill "$wait_pid" 2>/dev/null || true' EXIT
echo "ready $$"
while IFS= read -r command; do
    case "$command" in
        wait) bin/fm-lock.sh wait-release >/dev/null 2>"$FM_HOME/wait.err" & wait_pid=$! ;;
        take) wait; wait_pid=; bin/fm-lock.sh ;;
        snapshot)
            . bin/fm-wake-lib.sh
            fm_wake_delivery_snapshot main > "$FM_HOME/attempt.jsonl" ;;
        received)
            compare_received() { cmp -s "$2" "$3"; }
            fm_wake_delivery_retire main "$FM_HOME/attempt.jsonl" "$FM_HOME/received.jsonl" compare_received ;;
        *) bin/fm-wake-drain.sh $command ;;
    esac
    printf 'result=%s\n' "$?"
done
"""
    incoming_command = [str(fake), "-c", script]
    if automatic:
        incoming_command = [str(fake), "-c", '"$1" -c "$2"; exit "$?"', "launcher", str(fake), script]
    with subprocess.Popen(["bash", "-c", "read -r _"], stdin=subprocess.PIPE) as outgoing, \
            subprocess.Popen(incoming_command, cwd=home, env=incoming_env,
                             stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                             stderr=subprocess.STDOUT, text=True) as incoming:
        def ask(command):
            incoming.stdin.write(command + "\n")
            incoming.stdin.flush()
            output = []
            for line in incoming.stdout:
                if line.startswith("result="):
                    assert line.strip() == "result=0", (command, line, output)
                    return "".join(output)
                output.append(line)
            raise AssertionError(command)

        def start_wait():
            ask("wait")
            diagnostic = home / "wait.err"
            for _ in range(300):
                if diagnostic.is_file() and "waiting up to " in diagnostic.read_text():
                    return
                time.sleep(0.1)
            raise AssertionError("the successor did not enter the official lock wait")

        try:
            ready, anchor = incoming.stdout.readline().split()
            assert ready == "ready"
            anchor = int(anchor)
            assert (anchor != incoming.pid) == automatic
            (home / "panes").write_text(f"w1:p-old {outgoing.pid}\nw1:p-new {incoming.pid}\n")
            mark = state / "relay-start.shared"
            mark.write_text("started")
            started = run(["env", "LC_ALL=C", "TZ=UTC", "ps", "-o", "lstart=", "-p", str(outgoing.pid)], env).rstrip("\n")
            identity = base64.urlsafe_b64encode(f"w1:p-old\0{0}\0{outgoing.pid}\0{started}".encode()).decode().rstrip("=")
            launch = state / f"relay-launch.{identity}"
            entry = f"w1:p-new\n{mark}\n{started}\n"
            launch.write_text(entry if legacy else entry + "thread=outgoing\n")
            relay = [*command, "--relay-start", str(mark), "--successor-pid", str(incoming.pid)]
            receipt = home / "receipt/outgoing-retired.json"
            proof = [*command[:2], "transfer-ack", str(mark), str(anchor)]
            if automatic:
                sys.path.insert(0, str(ROOT / "bin"))
                from fm_codex_process import record_selection
                record_selection(state, os.getpid())
                record_selection(state, anchor)
                registration.unlink()
                remote = "unix://" + str(ENDPOINT)
                env.update(FM_CODEX_NATIVE_ENDPOINT=remote, FM_CODEX_NATIVE_EXE=EXECUTABLE)
                owner_proof = json.loads(run(["python3", "-B", str(ROOT / "bin/fm-codex-native-rpc.py"),
                                              "owner", "--owner-pid", str(os.getpid()), "--executable",
                                              EXECUTABLE, "--remote", remote], env))
                binding = state / ".codex-native-binding.json"
                binding.write_text(json.dumps({"schema": 2, "thread_id": "outgoing", "session_id": "outgoing",
                                               "owner_pid": str(os.getpid()), "owner_identity": RUNTIME_IDENTITY,
                                               "executable": EXECUTABLE, "remote": remote, "proof": owner_proof}))
                binding.chmod(0o600)
                transfer = [*command[:2], "transfer", str(mark), str(incoming.pid)]
                run([*command[:2], "transfer", "--check-owner"], env)
                queue = state / ".wake-queue"
                queue.write_text("original bytes\n")
                original = (state / ".lock").stat().st_ino
                run(transfer, env, 1)  # No running wait.
                start_wait()
                run(transfer, dict(env, CODEX_THREAD_ID="foreign"), 1)
                META.update(threads={"outgoing": [str(home), "idle"], "peer": [str(home), "idle"]},
                            loaded=["outgoing", "peer"])
                run(transfer, env, 1)  # The same runtime still serves a second session.
                assert (state / ".lock").stat().st_ino == original
                assert queue.read_text() == "original bytes\n"
                META["loaded"] = ["outgoing"]
                config = home / "config"
                config.mkdir()
                (config / "relay-lite.json").write_text("{}")
                checker = home / "checker"
                checker.write_text('#!/bin/bash\ncat >/dev/null\n'
                                   'bash "$FM_HOME/bin/fm-lock.sh" transfer "$START" "$SUCCESSOR" '
                                   '> "$FM_HOME/transfer.out" 2>&1\n'
                                   'exit "$?"\n')
                checker.chmod(0o700)
                stop_env = dict(env, FM_ROOT_OVERRIDE=str(home), FM_CONFIG_OVERRIDE=str(config),
                                FM_RELAY_CHECK=str(checker), START=str(mark), SUCCESSOR=str(incoming.pid))
                del stop_env["CODEX_THREAD_ID"]
                stop = subprocess.run(["bash", str(ROOT / "bin/fm-codex-stop-autoarm.sh")],
                                      input=json.dumps({"hook_event_name": "Stop", "session_id": "outgoing",
                                                        "turn_id": "outgoing-stop"}),
                                      env=stop_env, text=True, capture_output=True, timeout=60)
                assert stop.returncode == 0 and not stop.stderr, (stop.stdout, stop.stderr)
                assert queue.read_text() == "original bytes\n"
                receipt = state / f".lock-release.{mark.name}/outgoing-retired.json"
                transfer_output = home / "transfer.out"
                assert receipt.is_file(), transfer_output.read_text() if transfer_output.exists() else stop.stdout
                assert json.loads(receipt.read_text())["state"] == "released"
                assert receipt.with_name("predecessor.lock.retired").stat().st_ino == original
                ask("take")
                run(transfer, env)  # Replay cannot retire the new owner.
            shared_proof = [*proof, "--release-receipt", str(receipt)]
            if automatic:
                shared_proof = proof
            elif legacy:
                assert json.loads(run(command, env))["state"] == "released"
                ask("take")
                run(shared_proof, env, 1)
                launch.write_text(entry + "thread=another-thread\n")
                run(relay, env, 1)
                launch.write_text(entry)
                assert json.loads(run(relay, env))["state"] == "already-released"
            else:
                run(relay, env, 1)  # A marker alone is no consent.
                start_wait()
                assert json.loads(run(relay, env))["state"] == "released"
                ask("take")
            assert (state / ".lock").read_text().strip() == str(anchor)
            run(shared_proof, env, 1)
            now = int(time.time())
            queue = state / ".wake-queue"
            paused = f"{now}\t2\tcheck\tworker-idle:held\theld\n"
            queue.write_text(f"{now}\t1\tcheck\tshared-ack\thandle this\n" + paused)
            (state / "held.status").write_text("paused [key=pausa-capitan]: waiting\n")
            if automatic:
                # The selected successor reserves delivery for its native
                # adapter. Exercise the adapter's snapshot and receipt API.
                assert "pending for the primary native receiver" in ask("")
                ask("snapshot")
                offered = (home / "attempt.jsonl").read_text()
                assert [json.loads(row)["sequence"] for row in offered.splitlines()] == ["1"]
                assert "shared-ack" in offered and "worker-idle:held" not in offered
                (home / "received.jsonl").write_text(offered)
                ask("received")
            else:
                presented = ask("")
                generation = re.search(r"--recovery-generation ([A-Za-z0-9._-]+)\b", presented)[1]
                assert "shared-ack" in presented and "worker-idle:held" not in presented
                ask(f"--ack 1 --recovery-generation {generation}")
            assert run(shared_proof, env) == "acknowledged\n" and queue.read_text() == paused
            run([*proof, "--release-receipt", str(receipt.with_name("other.json"))], env, 1)
            if automatic:
                moved = receipt.with_name("moved.json")
                receipt.rename(moved)
                run(proof, env, 1)
                moved.rename(receipt)
            else:
                run(proof, env, 1)
                assert json.loads(run(relay, env))["state"] == "already-released"
            assert run(shared_proof, env) == "acknowledged\n"
            assert outgoing.poll() is None and incoming.poll() is None and not ERRORS
        finally:
            incoming.stdin.close()
            outgoing.stdin.close()
    print(f"ok - shared release relay legacy={legacy} automatic={automatic}: exact receipt and successor proof with paused queue")


shared_relay(automatic=True)
if os.environ.get("FM_LOCK_RELEASE_CASE") == "qualified":
    sys.exit(0)
if sys.platform != "linux":
    print("ok - manual ingress release remains Linux-only")
    sys.exit(0)
legacy_release()
shared_relay()
shared_relay(legacy=True)

for label, mutate in (
    ("foreign-owner", lambda h, e, b: (h / "state/.lock").write_text("1\n")),
    ("foreign-session", lambda h, e, b: e.update(CODEX_THREAD_ID="other")),
    ("changed-process", lambda h, e, b: b.update(guard=["changed", *b["guard"][1:]])),
    ("foreign-sidecar", lambda h, e, b: (h / "state/.lock-session").write_text("other\n")),
    ("missing-registration", lambda h, e, b: b.update(schema="unregistered")),
    ("foreign-home", lambda h, e, b: META.update(threads={"outgoing": [str(SCRATCH), "idle"]})),
    ("changed-binary", lambda h, e, b: b.update(executable_sha256="0" * 64)),
    ("active-peer", lambda h, e, b: META.update(threads={"outgoing": [str(h), "active"], "peer": [str(h), "active"]}, loaded=["outgoing", "peer"])),
    ("idle-peer", lambda h, e, b: META.update(threads={"outgoing": [str(h), "idle"], "peer": [str(h), "idle"]}, loaded=["peer"])),
    ("incomplete-list", lambda h, e, b: META.update(cursor="repeated")),
    ("missing-live-outgoing", lambda h, e, b: META.update(threads={"outgoing": [str(h), "idle"]}, loaded=[])),
):
    home, env, command, path = fixture(label)
    binding = json.loads(path.read_text())
    mutate(home, env, binding)
    path.write_text(json.dumps(binding))
    before = (home / "state/.lock").read_bytes()
    run(command, env, 1)
    assert (home / "state/.lock").read_bytes() == before and not (home / "receipt").exists()
    print("ok - refuses " + label + " without retiring the lock")

home, env, command, path = fixture("other-home")
META.update(threads={"outgoing": [str(home), "active"], "peer": [str(SCRATCH), "active"]}, loaded=["outgoing", "peer"])
assert json.loads(run(command, env))["state"] == "released"
print("ok - unrelated loaded home does not block the outgoing home")

home, env, command, path = fixture("interrupted-receipt")
assert json.loads(run(command, env))["state"] == "released"
receipt_path = home / "receipt/outgoing-retired.json"
receipt = json.loads(receipt_path.read_text())
receipt["state"] = "prepared"
receipt_path.write_text(json.dumps(receipt))
assert json.loads(run(command, env))["state"] == "already-released"
assert json.loads(receipt_path.read_text())["state"] == "released"
assert not (home / "state/.lock").exists()
print("ok - interrupted final receipt converges without reacquiring or retiring another lock")

home, env, command, path = fixture("prepared-archive")
assert json.loads(run(command, env))["state"] == "released"
receipt_path = home / "receipt/outgoing-retired.json"
receipt = json.loads(receipt_path.read_text())
receipt["state"] = "prepared"
receipt_path.write_text(json.dumps(receipt))
(home / "receipt/predecessor.lock.retired").rename(home / "state/.lock")
assert json.loads(run(command, env))["state"] == "released"
print("ok - interrupted preparation revalidates the outgoing proof before completing")

for harness in ("claude", "codex"):
    # Retaining a direct anchor requires no primary receiver or Git checkout.
    home = SCRATCH / ("direct-" + harness)
    (home / "state").mkdir(parents=True)
    env = dict(RUNTIME_ENV, FM_HOME=str(home))
    launcher = fake.parent / harness
    if not launcher.exists():
        launcher.symlink_to("/bin/bash")
    script = 'printf "%s\\n" "$$" > "$FM_HOME/state/.lock"; bash "$1/bin/fm-lock.sh" release --authority direct --receipt "$FM_HOME/receipt"; test "$(cat "$FM_HOME/state/.lock")" = "$$"'
    output = run([str(launcher), "-c", script, "direct", str(ROOT)], env)
    assert '"state": "retained"' in output, (harness, output)
    assert not (home / "receipt").exists()
    print("ok - direct " + harness + " anchor is left byte-identical")
assert not ERRORS, ERRORS
