#!/usr/bin/env python3
"""Lock release mechanics; the shell entrypoint owns usage and the claim lock.

Uses the existing native transport's framing and primary identity proof over a
direct Unix socket. No proxy, signals, load, resume, subscription or input.
Only metadata from initialize, thread/loaded/list and thread/read is consumed.
"""

import hashlib
import importlib.util
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import time
from types import SimpleNamespace


BIN = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("fm_native", BIN / "fm-codex-native-rpc.py")
native = importlib.util.module_from_spec(spec)
spec.loader.exec_module(native)
spec = importlib.util.spec_from_file_location("fm_transfer", BIN / "fm-lock-transfer.py")
transfer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(transfer)


class Refusal(ValueError):
    """A local diagnostic that contains no native response content."""


def regular(path):
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
        raise Refusal("expected an owned regular file")
    return info


def fingerprint(path):
    info = regular(path)
    data = path.read_bytes()
    if len(data) > 4096:
        raise Refusal("oversized lock")
    return {"device": info.st_dev, "inode": info.st_ino,
            "sha256": hashlib.sha256(data).hexdigest()}


def shell_proof(state):
    result = subprocess.run(["bash", "-c", r'''
. "$1/fm-session-lock-lib.sh"
. "$1/fm-wake-lib.sh"
fm_session_lock_owned_by_self "$2" || exit 1
pid=$(cat "$2/.lock") || exit 1
printf '%s\n' "$pid"
fm_pid_identity "$pid" || printf 'unavailable\n'
''', "fm-release-proof", str(BIN), str(state)],
        capture_output=True, text=True, timeout=4)
    if result.returncode:
        raise Refusal("lock does not belong to the outgoing harness")
    return result.stdout.strip().split("\n", 1)


def exclusive_home(client, args):
    """Bounded, complete loaded-session inventory, projected to home and status."""
    client.upgrade()
    client.request("initialize", {
        "clientInfo": {"name": "firstmate_lock_release", "version": "1"},
        "capabilities": {"experimentalApi": True, "requestAttestation": False},
    })
    client.send({"method": "initialized"})
    outgoing = client.request("thread/read", {"threadId": args.thread, "includeTurns": False})
    if Path(outgoing["cwd"]).resolve() != Path(args.home):
        raise Refusal("outgoing session belongs to another home")
    if outgoing["status"] not in ("active", "idle", "notLoaded"):
        raise Refusal("outgoing session status is unproved")
    cursor, seen, cursors = None, set(), set()
    for _ in range(32):
        params = {"limit": 100}
        if cursor is not None:
            params["cursor"] = cursor
        result = client.request("thread/loaded/list", params)
        rows = result["data"]
        if not isinstance(rows, list) or len(rows) > 100:
            raise Refusal("invalid loaded-session inventory")
        for thread in rows:
            native.identifier(thread)
            if thread in seen:
                raise Refusal("changing loaded-session inventory")
            seen.add(thread)
            if thread == args.thread:
                continue
            peer = client.request("thread/read", {"threadId": thread, "includeTurns": False})
            if Path(peer["cwd"]).resolve() == Path(args.home) and peer["status"] != "notLoaded":
                raise Refusal("another live session exists in this home")
        cursor = result.get("nextCursor")
        if cursor is None:
            if (outgoing["status"] == "notLoaded") == (args.thread in seen):
                raise Refusal("outgoing status and loaded inventory disagree")
            return outgoing["status"]
        native.identifier(cursor)
        if cursor in cursors:
            raise Refusal("incomplete loaded-session inventory")
        cursors.add(cursor)
    raise Refusal("loaded-session inventory exceeds bound")


def timestamp():
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())


def sync_directory(path):
    descriptor = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        os.fsync(descriptor)
    finally:
        os.close(descriptor)


def relay_record(state, prior):
    pid, inode = int(prior["former_lock_pid"]), int(prior["lock"]["inode"])
    return state / f".lock-retired.{pid}.{inode}"


def birth_identity(pid, *, require_harness=False):
    result = subprocess.check_output(["bash", "-c", r'''
. "$1/fm-session-lock-lib.sh"
[ "$3" = off ] || fm_harness_pid_alive "$2" || exit 1
fm_session_lock_retirement_identity "$2"
''', "fm-release-relay", str(BIN), str(pid), "on" if require_harness else "off"],
        text=True, timeout=8).rstrip("\n")
    if not result:
        raise Refusal("relay process identity is unavailable")
    return result


def require_caller(thread, pid):
    try:
        native.require_thread_caller(thread, pid)
    except (ValueError, OSError) as error:
        raise Refusal("the caller does not prove the outgoing thread and process ancestry") from error


def relay_binding(args, receipt, prior, *, released):
    if not args.relay_start:
        return
    if any("\n" in value or "\r" in value for value in (args.relay_start, str(receipt))):
        raise Refusal("invalid relay path")
    owner, candidate = int(prior["former_lock_pid"]), int(args.successor)
    if candidate <= 1 or candidate == owner:
        raise Refusal("a different live successor harness is required")
    require_caller(prior["sid"], owner)
    old = birth_identity(owner)
    if old != retirement_identity(prior):
        raise Refusal("the released app-server identity changed")
    state, home = Path(args.state), Path(args.home)
    if state != home / "state":
        raise Refusal("shared relay requires the registered home state directory")
    lock = state / ".lock"
    current = lock.read_text().strip() if lock.exists() or lock.is_symlink() else ""
    expected = prior.get("relay_successor", candidate)
    if args.qualified and "relay_candidate" in prior and prior["relay_candidate"] != candidate:
        raise Refusal("receipt already identifies another relay attempt")
    if released and current not in ("", str(expected)):
        raise Refusal("the released lock belongs to a different successor")
    candidate_identity = birth_identity(candidate, require_harness=True)
    successor = transfer.verify(home, Path(args.relay_start), "", transfer.locate(home, candidate),
                                owner, candidate, thread=prior["sid"],
                                ready=released and current == str(expected), qualified=args.qualified,
                                expected_anchor=prior.get("relay_successor"))
    next_identity = candidate_identity if successor == candidate else birth_identity(successor, require_harness=True)
    if (birth_identity(candidate, require_harness=True) != candidate_identity
            or birth_identity(successor, require_harness=True) != next_identity):
        raise Refusal("the successor changed before binding the receipt")
    record = relay_record(state, prior)
    fields = [old, str(successor), args.relay_start, next_identity, "", str(receipt), prior["sid"]]
    return record, fields


def bind_relay(binding):
    if binding is None:
        return
    record, fields = binding
    if record.exists() or record.is_symlink():
        regular(record)
        existing = record.read_text().splitlines()
        if existing[:4] != fields[:4] or existing[5:] != fields[5:]:
            raise Refusal("receipt already identifies another relay attempt")
        return
    with tempfile.NamedTemporaryFile(mode="w", dir=record.parent, prefix=".lock-ack.", delete=False) as output:
        pending = Path(output.name)
        try:
            output.write("\n".join(fields) + "\n")
            output.flush()
            os.fsync(output.fileno())
            os.replace(pending, record)
            sync_directory(record.parent)
        finally:
            pending.unlink(missing_ok=True)


def verify_relay_receipt(home, receipt, record):
    if (receipt.name != "outgoing-retired.json" or receipt.resolve() != receipt
            or receipt.parent.stat().st_mode & 0o077):
        raise Refusal("invalid relay receipt path")
    prior = native.read_private(receipt)
    if (prior.get("schema") != "fm-outgoing-retired.v2" or prior.get("state") != "released"
            or prior.get("home") != str(home) or record != relay_record(home / "state", prior)
            or fingerprint(receipt.with_name("predecessor.lock.retired")) != prior["lock"]):
        raise Refusal("receipt does not prove this released relay")
    fields = record.read_text().splitlines()
    if (fields[0] != retirement_identity(prior)
            or fields[5:] != [str(receipt), prior["sid"]]):
        raise Refusal("receipt does not prove the recorded outgoing thread")


def retirement_identity(prior):
    return prior.get("process_birth") or prior["process_identity"].split(" cmdline-hex=", 1)[0]


def qualified_guard(args):
    """Authenticate the already-bound Stop owner and its launcher selection."""
    require_caller(args.thread, args.owner_pid)
    if native.selected_owner(Path(args.home) / "state", args.owner_pid) != 0:
        raise Refusal("the app-server is not selected by the qualified launcher")
    try:
        return native.owner_proof(args)
    except (ValueError, OSError) as error:
        raise Refusal("the outgoing process, executable or endpoint is unverified") from error


def release(args):
    home, state, directory = Path(args.home), Path(args.state), Path(args.receipt)
    if (not home.is_absolute() or home.resolve() != home or state.resolve() != state
            or not directory.is_absolute() or directory.resolve() != directory):
        raise Refusal("home, state and receipt must be canonical absolute paths")
    if not args.authority.strip() or len(args.authority) > 4096:
        raise Refusal("handoff authority is required")
    lock, sidecar = state / ".lock", state / ".lock-session"
    receipt, archived = directory / "outgoing-retired.json", directory / "predecessor.lock.retired"
    # A completed receipt authorizes only an idempotent no-op, never a second
    # retirement. In particular, it cannot retire a successor's new lock.
    prior = None
    if directory.exists():
        info = directory.lstat()
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != 0o700:
            raise Refusal("receipt directory is not private")
        prior = native.read_private(receipt)
        if (prior.get("schema") != "fm-outgoing-retired.v2" or prior.get("home") != args.home
                or prior.get("state") not in ("prepared", "released")
                or prior.get("authority") != args.authority
                or prior.get("sid") != os.environ.get("CODEX_THREAD_ID")):
            raise Refusal("receipt does not identify this outgoing session and authority")
        if archived.exists() and fingerprint(archived) == prior["lock"]:
            if prior["state"] == "released":
                bind_relay(relay_binding(args, receipt, prior, released=True))
                return {"state": "already-released", "receipt": str(receipt)}
            if sidecar.exists() and fingerprint(sidecar) == prior.get("sidecar"):
                # Only finish an interrupted sidecar move while no successor
                # lock exists. A successor's files are never touched.
                if lock.exists() or lock.is_symlink():
                    raise Refusal("successor acquired before sidecar retirement completed")
                os.rename(sidecar, directory / "predecessor.lock-session.retired")
            prior["state"] = "released"
            sync_directory(state)
            native.write_private(receipt, prior)
            bind_relay(relay_binding(args, receipt, prior, released=True))
            return {"state": "already-released", "receipt": str(receipt)}
        if prior.get("state") != "prepared" or archived.exists() or archived.is_symlink():
            raise Refusal("receipt archive is missing or changed")
        if fingerprint(lock) != prior["lock"]:
            raise Refusal("lock changed after release preparation")
    original = fingerprint(lock)
    destination = directory if directory.exists() else directory.parent
    if destination.stat().st_dev != original["device"]:
        raise Refusal("receipt must share the session-lock filesystem")
    owner, identity = shell_proof(state)
    if not args.qualified:
        if sys.platform != "linux":
            return {"state": "retained", "reason": "session anchor exits with its harness"}
        argv = (Path("/proc") / owner / "cmdline").read_bytes().split(b"\0")
        # A direct harness keeps its lock until its normal exit.
        if b"app-server" not in argv[1:]:
            return {"state": "retained", "reason": "session anchor exits with its harness"}
    binding_path = Path(args.binding)
    if state != home / "state":
        raise Refusal("shared-runtime release requires the registered home state directory")
    binding = native.read_private(binding_path)
    if args.qualified:
        thread = native.identifier(binding.get("thread_id"))
        if (binding.get("schema") != 2 or binding.get("session_id") != thread
                or binding.get("owner_pid") != owner or binding.get("owner_identity") != identity
                or binding.get("remote") != os.environ.get("FM_CODEX_NATIVE_ENDPOINT")
                or binding.get("executable") != os.environ.get("FM_CODEX_NATIVE_EXE")):
            raise Refusal("the app-server lacks an exact native Stop binding")
        proof = SimpleNamespace(home=args.home, thread=thread, owner_pid=int(owner),
                                remote=binding["remote"], executable=binding["executable"])
        check_guard, registered_guard = qualified_guard, binding["proof"]
    else:
        if (binding.get("schema") != "fm-codex-primary-ingress.v1"
                or binding.get("home") != args.home or str(binding.get("owner_pid")) != owner
                or binding.get("guard", [None])[0] != identity):
            raise Refusal("shared runtime lacks an exact outgoing primary registration")
        proof = SimpleNamespace(**{key: binding[key] for key in
                                ("home", "thread", "executable", "executable_sha256", "remote", "owner_pid")})
        check_guard, registered_guard = native.primary_guard, tuple(binding["guard"])
    if sidecar.exists() or sidecar.is_symlink():
        regular(sidecar)
        if sidecar.read_text().strip() != proof.thread:
            raise Refusal("lock sidecar names another session")
    guard = check_guard(proof)
    if guard != registered_guard:
        raise Refusal("registered primary identity changed")
    outgoing = {"sid": proof.thread, "former_lock_pid": owner, "process_identity": identity, "lock": original}
    if args.qualified:
        outgoing["process_birth"] = birth_identity(owner)
    if args.relay_start and prior and any(prior.get(key) != value for key, value in outgoing.items()):
        raise Refusal("the prepared receipt records a different outgoing identity")
    # Finish pane verification before sampling the server's exclusive-home
    # proof, so it cannot go stale during the slower process lookups.
    relay = relay_binding(args, receipt, prior or outgoing, released=False)
    if args.qualified:
        outgoing.update(relay_candidate=int(args.successor), relay_successor=int(relay[1][1]))
    # Supply socket proof so the shared transport uses its authenticated direct
    # connection and never launches an app-server proxy.
    proof.wait_for_idle = 0
    proof.socket_owner = guard if args.qualified else native.owner_proof(proof)
    diagnostic = {}
    try:
        client = native.Client(proof, diagnostic)
    except (ValueError, OSError) as error:
        raise Refusal("the app-server socket could not authenticate its peer") from error
    try:
        try:
            status = exclusive_home(client, proof)
        except Refusal:
            raise
        except (ValueError, OSError, EOFError) as error:
            operation = diagnostic.get("operation", "initialize")
            phase = diagnostic.get("phase", "connect")
            raise Refusal(f"the app-server could not prove its session inventory ({operation}/{phase})") from error
        if (check_guard(proof) != guard or fingerprint(lock) != original
                or native.read_private(binding_path) != binding):
            raise Refusal("outgoing proof changed before release")
        if prior is None:
            directory.mkdir(mode=0o700)
            prior = {**outgoing, "schema": "fm-outgoing-retired.v2", "state": "prepared", "at": timestamp(),
                     "role": "read-only retired primary", "authority": args.authority,
                     "home": args.home, "session_status": status,
                     "released_by_uid": os.getuid(),
                     "sidecar": fingerprint(sidecar) if sidecar.exists() else None,
                     "daemon_stopped": False, "signals_sent": False}
            native.write_private(receipt, prior)
        # Same-filesystem rename preserves the original inode and its contents.
        if fingerprint(lock) != prior["lock"]:
            raise Refusal("lock changed before archive")
        if prior["sidecar"] is not None and fingerprint(sidecar) != prior["sidecar"]:
            raise Refusal("sidecar changed before archive")
        bind_relay(relay)
        os.rename(lock, archived)
        if prior["sidecar"] is not None:
            os.rename(sidecar, directory / "predecessor.lock-session.retired")
        sync_directory(state)
        prior["state"] = "released"
        native.write_private(receipt, prior)
        return {"state": "released", "receipt": str(receipt)}
    finally:
        client.close()


def main():
    try:
        if len(sys.argv) == 5 and sys.argv[1] == "verify-receipt":
            verify_relay_receipt(*map(Path, sys.argv[2:]))
            return 0
        fields = sys.stdin.buffer.read(32769).decode().split("\0")
        if len(fields) != 8 or fields[-1] or sum(map(len, fields)) > 32768:
            raise Refusal("invalid release input")
        args = SimpleNamespace(**dict(zip(
            ("home", "state", "authority", "receipt", "binding", "relay_start", "successor"), fields)))
        args.qualified = sys.argv[1:] == ["relay-transfer"]
        result = release(args)
        if args.qualified and result["state"] not in ("released", "already-released"):
            raise Refusal("the qualified relay did not release the lock")
        print(json.dumps(result))
    except (OSError, ValueError, KeyError, TypeError, IndexError, AttributeError, RecursionError, EOFError,
            TimeoutError, subprocess.SubprocessError) as error:
        detail = str(error) if isinstance(error, (Refusal, transfer.Refusal)) else f"native identity/protocol proof failed ({type(error).__name__})"
        print("error: " + detail, file=sys.stderr)
        print("error: lock release was not confirmed; preserve lock and receipt evidence and inspect the same receipt", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
