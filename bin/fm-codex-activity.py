#!/usr/bin/env python3
"""Codex activity for a task-owned native TUI or a private local app-server.

launch STATE ID GEN WORKSPACE CODEX [ARGS...] binds a local worker to its native
process. Newer native clients can start with a task-owned local app-server.
The observer checks its socket peer and polls every loaded thread. In direct
CLI mode the observer checks the worker's rollout and matching writer lock.
A distinct WORKSPACE/.claude/skills root uses skills/extraRoots/set on an
owned server when the client can attach. Permission-sensitive resumes use
the local client with the caller's approval arguments. Repositories
with CLAUDE.md and no native AGENTS file use project_doc_fallback_filenames.
Workers keep the native skill trigger descriptions on clients that can hide them.
skill-setting CODEX WORKSPACE prints the supported local catalog override for
the primary launcher, or nothing if the selected client does not advertise it.

classify STATE ID prints the shared busy classifier's two-field result.
observe STATE ID adds tab-separated identity, class and message fields when
the current worker turn has a verified failure. It reports that failure
separately from verified idleness.
closing-usage STATE ID asks only the verified private worker server for its
bound thread's credit estimate at shutdown. No meter runs on activity polls.
The client may consult its usage service. An unavailable reading is a no-op.
On a new, private server launch the session binder also collects the native
worker's synchronous hook results. FM_DIAGNOSTICS=0 disables this observation.
The generation-specific ID.codex-owner.GEN.json binding is immutable after launch;
busy-gen selects it, so an old launcher cannot overwrite a replacement. The
first validated session is pinned in ID.codex-session.GEN.json; an in-process
conversation switch is unsupported until a new launch generation. Only
the bound process's open primary rollout and matching writer-lock are read;
extra open rollouts are accepted only for its explicit native guardian children.
The private server uses source vscode. Its notify callback forwards the original
program and payload only for a verified idle primary, never a guardian turn.
The ordinary CLI callback forwards only a persisted CLI thread in this workspace;
ephemeral title-generation turns have no such rollout and cannot end the worker.
Notifications also accept a parent-owned primary rollout on a newer runtime.
On supported systems an in-place upgrade can recover a running owner from its
native executable, launch record, process scope and matching open transcript.
Durable session discovery likewise does not require activity qualification.
For activity classification, the native executable,
boot/start identity, workspace, CLI version, session ID,
and generation must all agree before and after the read. A partial last line
or a size change triggers one reread from the same descriptor. A missing
descriptor, conflicting lifecycle, unsupported version, or evidence still
unreadable means unknown. A numbered release after every qualified one is
classified only while its rollout keeps to the qualified event types. The fold streams complete records and rejects a record larger than 32 MiB.

primary-turn-end PID WORKSPACE prints when a Codex primary's last turn ended,
from the rollout its live process holds open, and nothing while a turn is open.

turn-backstop STATE marks a turn end Codex did not report: a live direct-launch
worker whose rollout reads idle, with a task_complete newer than its
ID.turn-ended marker, gets that marker touched, as its notify callback would.
With --failures, it also streams verified failure rows (task and observation).

Direct launches use the rollout's task_started / task_complete / turn_aborted
events. The private observer uses the native thread status. An error without a verified
terminal event stays unknown. API consumers retain the busy|idle|unknown SOURCE
interface. Endpoint death remains the caller's responsibility.
"""

import datetime as dt
import json
import os
from pathlib import Path
import re
import runpy
import shutil
import socket
import stat
import struct
import subprocess
import sys
import tempfile
import threading
import time
from types import SimpleNamespace

from fm_codex_process import native_image, peer_identity, worker_identity as identity
from fm_task_sessions import bind, metadata, record_closing_credits, unbound


QUALIFIED_VERSIONS = {"0.166.0", "0.169.0", "0.172.0"}
# Every rollout event type the qualified releases write. A later release is
# classified from its own rollout while that rollout keeps to these types and
# its turns pair as fold requires: a renamed, added or dropped turn event
# leaves its verdict unknown. Codex updates itself, so an exact-version pin
# alone left every later worker unverified until someone re-qualified it.
QUALIFIED_EVENTS = {"task_started", "task_complete", "turn_aborted", "error", "item_completed",
                    "token_count", "thread_settings_applied", "thread_goal_updated"}
LIMIT = 32 * 1024 * 1024
TURN_TAIL = 1 << 20
BIND_SECONDS = 120
BIND_POLL_SECONDS = .5
TOKEN = re.compile(r"[A-Za-z0-9._-]+\Z")
UUID = r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}"
ROLLOUT = re.compile(r"rollout-.+-(" + UUID + r")\.jsonl\Z")


class RolloutChanged(ValueError):
    """The snapshot may have overlapped a rollout write."""


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("duplicate JSON field")
        result[key] = value
    return result


def decode(data):
    return json.loads(data, object_pairs_hook=unique_object)


def generation(state, task):
    value = (state / (task + ".busy-gen")).read_text().strip()
    if not TOKEN.fullmatch(value):
        raise ValueError("invalid generation")
    return value


def owner_path(state, task, gen):
    return state / (task + ".codex-owner." + gen + ".json")


def configured_codex_home():
    return Path(os.environ.get("CODEX_HOME") or (Path.home() / ".codex")).resolve()


def resume_header(command, workspace):
    if "resume" not in command[1:]:
        return None
    remaining = command[command.index("resume") + 1:]
    if not remaining or not re.fullmatch(UUID, remaining[0]):
        return None
    session = remaining[0]
    directory = configured_codex_home() / "sessions"
    files = list(directory.glob("*/*/*/rollout-*-" + session + ".jsonl"))
    if len(files) != 1 or files[0].is_symlink() or directory not in files[0].resolve(strict=True).parents:
        return None
    with files[0].open("rb") as stream:
        row = decode(stream.readline(LIMIT + 1))
    meta = row["payload"]
    if (row["type"] != "session_meta" or meta.get("id") != session
            or meta.get("cwd") != str(Path(workspace).resolve(strict=True))
            or meta.get("source") not in ("cli", "vscode") or meta.get("thread_source") not in (None, "user")):
        return None
    return meta


def release(version):
    return tuple(int(part) for part in version.split(".")) if re.fullmatch(r"[0-9]+(\.[0-9]+)*", version) else None


def activity_qualified(version):
    """A qualified release, or a numbered release after every qualified one
    whose rollout fold also checks against QUALIFIED_EVENTS."""
    if version in QUALIFIED_VERSIONS:
        return True
    later = release(version) if isinstance(version, str) else None
    return later is not None and all(later > release(known) for known in QUALIFIED_VERSIONS)


def owner_binding(state, task, gen, workspace, command, pid, source, *, runtime_api=False):
    binary = shutil.which(command[0])
    if sys.platform not in ("linux", "darwin") or not binary or generation(state, task) != gen:
        raise ValueError("unsupported launch")
    binary = str(Path(binary).resolve(strict=True))
    with open(binary, "rb") as handle:
        magic = handle.read(4)
        native = {b"\x7fELF"} if sys.platform == "linux" else {
            bytes.fromhex(value) for value in ("cffaedfe", "feedfacf", "cafebabe", "cafebabf")}
        if magic not in native:
            raise ValueError("non-native executable")
    result = subprocess.run([binary, "--version"], capture_output=True, timeout=5, check=True)
    product, _, version = result.stdout.decode().strip().partition(" ")
    if (product != "codex-cli" or not TOKEN.fullmatch(version)
            or (not runtime_api and not activity_qualified(version))):
        raise ValueError("unverified version")
    binding = {
        "schema": 1, "gen": gen, "pid": pid,
        "identity": identity(pid), "executable": binary,
        "workspace": str(Path(workspace).resolve(strict=True)),
        "codex_home": str(configured_codex_home()),
        "version": version,
        "source": source,
    }
    archived = resume_header(command, workspace)
    if archived:
        meta = metadata(state, task)
        if meta.get("busy_gen") == gen and meta.get("spawned_at"):
            binding.update(source=archived["source"], resumed_session=archived["id"],
                           resumed_at=timestamp(meta["spawned_at"]))
    return binding


def timestamp(value):
    instant = dt.datetime.fromisoformat(value.replace("Z", "+00:00"))
    if instant.tzinfo is None:
        raise ValueError("timestamp has no zone")
    return instant.timestamp()


def save_owner(state, task, gen, binding):
    # Readers either see a complete immutable binding or compete to publish it.
    with tempfile.NamedTemporaryFile(mode="w", dir=state, delete=False) as handle:
        temporary = Path(handle.name)
        try:
            json.dump(binding, handle)
            handle.flush()
            os.link(temporary, owner_path(state, task, gen))
        finally:
            temporary.unlink(missing_ok=True)


def record_owner(state, task, gen, workspace, command, pid, source="cli", session=None, endpoint=None):
    binding = owner_binding(state, task, gen, workspace, command, pid, source, runtime_api=endpoint is not None)
    if endpoint is not None:
        path = Path(endpoint).resolve(strict=True)
        info = path.stat()
        binding["endpoint"] = str(path)
        binding["endpoint_identity"] = [info.st_dev, info.st_ino]
        verify_private_endpoint(binding, launch=True)
    if session is not None and (
        sample(binding)[1] != session or os.getppid() != pid or generation(state, task) != gen
    ):
        raise ValueError("callback does not own the current rollout")
    save_owner(state, task, gen, binding)
    return binding["executable"]


def launch_with_server(state, task, gen, workspace, command, root=None, observe=False,
                       native_options=(), terminal_options=()):
    # The native extraRoots API is process scoped. A private server retains it
    # across the bootstrap connection and the connected client.
    with tempfile.TemporaryDirectory(prefix="fm-codex-roots-") as folder:
        remote = "unix://" + str(Path(folder).resolve() / "server.sock")
        server = None
        diagnostic = {"phase": "start"}
        try:
            with (Path(folder) / "server.log").open("w") as log:
                try:
                    # The server builds the native catalog and project context.
                    # A connected exec client rejects these configuration keys.
                    options = list(native_options)
                    arguments = iter(wrap_notify(state, task, gen, workspace, command, "notify")[1:])
                    for arg in arguments:
                        if arg in ("-c", "--config"):
                            value = next(arguments)
                        elif arg.startswith("--config="):
                            value = arg.removeprefix("--config=")
                        else:
                            continue
                        options.extend(["-c", value])
                    diagnostic["phase"] = "start"
                    server = subprocess.Popen([command[0], "app-server", *options, "--listen", remote],
                                              cwd=workspace, stdin=subprocess.DEVNULL, stdout=log, stderr=log)
                    deadline = time.monotonic() + 20
                    while not (Path(folder) / "server.sock").exists() and server.poll() is None:
                        if time.monotonic() >= deadline:
                            raise TimeoutError()
                        time.sleep(.1)
                    client_type = runpy.run_path(str(Path(__file__).with_name("fm-codex-native-rpc.py")))["Client"]
                    client = client_type(SimpleNamespace(remote=remote, executable=command[0], wait_for_idle=20), diagnostic)
                    try:
                        client.upgrade()
                        client.request("initialize", {"clientInfo": {"name": "firstmate-worker-skills", "version": "1"},
                                                      "capabilities": {"experimentalApi": True}})
                        client.send({"method": "initialized"})
                        if root is not None:
                            client.request("skills/extraRoots/set", {"extraRoots": [str(root.resolve())]})
                        if observe:
                            inventory = client.request("thread/loaded/list", {"limit": 1})
                            if inventory.get("data") != [] or inventory.get("nextCursor") is not None:
                                raise ValueError("private server did not start empty")
                    finally:
                        client.close()
                except (OSError, ValueError, EOFError, TimeoutError, KeyError, subprocess.SubprocessError):
                    print("Codex private worker initialization unavailable ("
                          + diagnostic["phase"] + "); continuing with the configured approval.", file=sys.stderr)
                    return None
                try:
                    record_owner(state, task, gen, workspace, command, server.pid, "vscode",
                                 endpoint=Path(folder) / "server.sock" if observe else None)
                except (OSError, ValueError, subprocess.SubprocessError):
                    if root is None:
                        return None
                    # Preserve an effective skill registration even when the
                    # runtime cannot also prove its activity.
                if shutil.which("lsof"):
                    threading.Thread(target=bind_open_session,
                                     args=(state, task, gen, workspace, server.pid, lambda: server.poll() is None, "vscode"),
                                     kwargs={"hook_server": server if observe else None},
                                     daemon=True).start()
                # The TUI submits its own feature settings when it starts
                # a thread. A context option such as async_compaction can
                # otherwise replace the server's skill description setting.
                return subprocess.call([command[0], "--remote", remote, *terminal_options, *command[1:]])
        finally:
            if server is not None and server.poll() is None:
                server.terminate()
                try:
                    server.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    server.kill()
                    server.wait()


def wrap_notify(state, task, gen, workspace, command, mode):
    result = [command[0]]
    arguments = iter(command[1:])
    for arg in arguments:
        if arg in ("-c", "--config"):
            value = next(arguments)
        elif arg.startswith("--config="):
            value = arg.removeprefix("--config=")
        else:
            result.append(arg)
            continue
        if value.partition("=")[0].strip() == "notify":
            callback = [sys.executable, str(Path(__file__).resolve()), mode, str(state), task,
                        gen, str(Path(workspace).resolve()), json.dumps(decode(value.partition("=")[2]))]
            value = "notify=" + json.dumps(callback)
        result.extend(["-c", value])
    return result


def bind_notifying_owner(state, task, gen, workspace, source, session):
    if sys.platform not in ("linux", "darwin") or owner_path(state, task, gen).exists():
        return
    pid = os.getppid()
    try:
        binary = shutil.which("codex")
        if binary and os.path.samefile(native_image(pid), binary):
            record_owner(state, task, gen, workspace, [binary], pid, source, session)
    except (OSError, ValueError, KeyError, subprocess.SubprocessError):
        pass  # A safe callback can still notify without qualified activity.


def cli_notify(state, task, gen, workspace, program, payload):
    """Title generation is ephemeral; only the worker's persisted CLI can end it."""
    try:
        data = decode(payload)
        session = data.get("thread-id", "")
        if (data.get("type") != "agent-turn-complete" or not re.fullmatch(UUID, session)
                or generation(state, task) != gen):
            return
        home = configured_codex_home()
        paths = list((home / "sessions").glob("*/*/*/rollout-*-" + session + ".jsonl"))
        if len(paths) != 1:
            return
        with paths[0].open("rb") as handle:
            header = decode(handle.readline(LIMIT + 1))
        meta = header["payload"]
        expected_source = "cli"
        owner = owner_path(state, task, gen)
        if owner.is_file():
            binding = decode(owner.read_text())
            if binding.get("resumed_session") == session and os.getppid() == binding.get("pid"):
                expected_source = binding["source"]
        if (header.get("type") == "session_meta" and meta.get("id") == session
                and meta.get("source") == expected_source and meta.get("cwd") == workspace):
            bind_notifying_owner(state, task, gen, workspace, expected_source, session)
            try:
                bind(state, task, gen, str(paths[0]))
            except (OSError, ValueError, KeyError):
                pass  # An unavailable session index must not drop the notification.
            subprocess.run([*decode(program), payload], check=False)
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError):
        print("warning: Codex completion could not be attributed to its worker", file=sys.stderr)


def native_notify(state, task, gen, workspace, program, payload):
    """Keep guardian completions from invoking the worker's original notify."""
    try:
        data = decode(payload)
        owner = owner_path(state, task, gen)
        binding = decode(owner.read_text()) if owner.is_file() else {}
        if binding.get("endpoint"):
            if binding["pid"] != os.getppid():
                return
            verify_private_endpoint(binding)
            rollout = open_rollout(binding["pid"], binding["codex_home"], workspace, "vscode")
            if not rollout:
                return
            entry = Path(rollout)
            session = ROLLOUT.fullmatch(entry.name)[1]
            version = binding["version"]
        elif binding:
            if binding["pid"] != os.getppid():
                return
            version = binding["version"]
            entry, session, _ = sample(binding)
        else:
            home = str(configured_codex_home())
            # Registration can work beyond the activity classifier's version pin.
            # The callback still proves its parent's unique primary rollout.
            entry = Path(open_rollout(os.getppid(), home, workspace, "vscode"))
            session = ROLLOUT.fullmatch(entry.name)[1]
            with entry.open("rb") as handle:
                version = decode(handle.readline(LIMIT + 1))["payload"]["cli_version"]
            if not isinstance(version, str):
                raise ValueError("invalid native version")
            binding = {"workspace": workspace, "source": "vscode"}
        if data.get("thread-id") != session or generation(state, task) != gen:
            return
        with entry.open("rb") as handle:
            if fold(handle, binding, session, version=version) != "idle":
                return
        bind_notifying_owner(state, task, gen, workspace, "vscode", session)
        try:
            bind(state, task, gen, str(entry))
        except (OSError, ValueError, KeyError):
            pass
        subprocess.run([*decode(program), payload], check=False)
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError):
        print("warning: native Codex completion could not be attributed to its worker", file=sys.stderr)


def prefers_private_observer(command):
    # Keep the previously qualified direct launch. For newer runtimes, the
    # read-only protocol handshake and its typed responses determine support.
    if sys.platform not in ("linux", "darwin") or Path(command[0]).name != "codex":
        return False
    try:
        version = subprocess.check_output([command[0], "--version"], text=True, timeout=5,
                                          stderr=subprocess.DEVNULL).strip()
    except (OSError, subprocess.SubprocessError):
        return False
    product, _, release = version.partition(" ")
    return product == "codex-cli" and bool(TOKEN.fullmatch(release)) and release not in ("0.166.0", "0.169.0")


def skill_description_flags(executable, workspace):
    # Older clients reject unknown feature overrides. Ask the selected binary
    # before using the native option, independent of its release number.
    if Path(executable).name != "codex":
        return []
    try:
        features = subprocess.check_output([executable, "features", "list"], cwd=workspace,
                                           encoding="utf-8", timeout=5, stdin=subprocess.DEVNULL,
                                           stderr=subprocess.DEVNULL)
    except (OSError, UnicodeError, subprocess.SubprocessError):
        return []
    for line in features.splitlines():
        fields = line.split()
        if (len(fields) >= 3 and fields[0] == "omit_skill_descriptions"
                and fields[-1] in ("true", "false")):
            return ["-c", "features.omit_skill_descriptions=false"]
    return []


def requires_local_client(command, resuming, executing):
    # An endpoint selected by Firstmate is still remote to the client.
    # Remote resume rejects permission choices, and remote exec rejects
    # server configuration. Never strip these arguments or replay a launch.
    args = command[1:]
    if not resuming and not executing:
        return False
    for arg in args:
        if arg == "--":
            break
        key = arg.partition("=")[0]
        if key in ("--approve-for-me", "--dangerously-bypass-approvals-and-sandbox",
                   "-s", "--sandbox", "-a", "--ask-for-approval"):
            return True
        if executing and key in ("-c", "--config"):
            return True
    return False


def launch(state, task, gen, workspace, command):
    # The private server is local to this worker. A real remote receiver is
    # never converted into a local replay or started with different authority.
    explicit_remote = any(arg == "--remote" or arg.startswith("--remote=") for arg in command[1:])
    if explicit_remote:
        # A caller-selected endpoint is never adopted or substituted by the
        # local worker observer. Preserve its configured command and notify.
        command = wrap_notify(state, task, gen, workspace, command, "notify-cli")
        os.execvp(command[0], command)
    repo = Path(workspace)
    root = repo / ".claude/skills"
    extra_root = root if root.is_dir() and root.resolve() != (repo / ".agents/skills").resolve() else None
    config = Path(os.environ.get("FM_CONFIG_OVERRIDE") or state.parent / "config")
    private_server = (config / "codex-worker-private-server").is_file() or prefers_private_observer(command)
    skill_options = skill_description_flags(command[0], workspace)
    native_options = list(skill_options)
    if (repo / "CLAUDE.md").is_file() and not any(
            (repo / name).is_file() for name in ("AGENTS.md", "AGENTS.override.md")):
        native_options.extend(["-c", 'project_doc_fallback_filenames=["CLAUDE.md"]'])
    resuming = "resume" in command[1:]
    try:
        archived = resume_header(command, workspace)
    except (OSError, KeyError, TypeError, ValueError):
        archived = None
    if resuming and private_server and not archived:
        raise SystemExit("Cannot reattach the private worker: its exact local session and workspace could not be verified.")
    executing = "exec" in command[1:] or "e" in command[1:]
    local_client = requires_local_client(command, resuming, executing)
    if local_client and extra_root is not None:
        print("Codex is using the local client to preserve launch settings. "
              "Check the current .claude/skills guides in the task copy.", file=sys.stderr)
    if not local_client and (extra_root is not None or (private_server and not resuming)):
        status = launch_with_server(state, task, gen, workspace, command, extra_root,
                                    observe=private_server and not resuming, native_options=native_options,
                                    terminal_options=() if executing else skill_options)
        if status is not None:
            raise SystemExit(status)
    source = archived["source"] if archived else "cli"
    command = [command[0], *native_options, *command[1:]]
    command = wrap_notify(state, task, gen, workspace, command, "notify-cli")
    if shutil.which("lsof"):
        try:
            subprocess.Popen([sys.executable, str(Path(__file__).resolve()), "bind-session",
                              str(state), task, gen, str(Path(workspace).resolve()),
                              str(os.getpid()), source], stdin=subprocess.DEVNULL,
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                             close_fds=True)
        except OSError:
            pass
    try:
        binary = record_owner(state, task, gen, workspace, command, os.getpid())
        command = [binary, "--no-daemon", *command[1:]]
    except (OSError, ValueError, subprocess.SubprocessError):
        pass
    os.execvp(command[0], command)


def open_rollout(pid, codex_home, workspace, source="cli"):
    lsof = shutil.which("lsof")
    if not lsof:
        return None
    try:
        result = subprocess.run([lsof, "-a", "-p", str(pid), "-Fn"],
                                capture_output=True, text=True, timeout=3)
        if result.returncode:
            return None
        root = (Path(codex_home) / "sessions").resolve()
        candidates = []
        for line in result.stdout.splitlines():
            if not line.startswith("n"):
                continue
            path = Path(line[1:])
            match = ROLLOUT.fullmatch(path.name)
            if not match or path.is_symlink():
                continue
            resolved = path.resolve(strict=True)
            if root not in resolved.parents or not resolved.is_file():
                continue
            with resolved.open(encoding="utf-8", errors="replace") as stream:
                first = json.loads(stream.readline())
            if not isinstance(first, dict):
                continue
            payload = first.get("payload") or {}
            if not isinstance(payload, dict):
                continue
            if (first.get("type") != "session_meta" or payload.get("id") != match[1]
                    or payload.get("source") != source
                    or str(Path(payload.get("cwd", "")).resolve()) != workspace):
                continue
            candidates.append(str(resolved))
        candidates = list(dict.fromkeys(candidates))
        return candidates[0] if len(candidates) == 1 else None
    except (OSError, ValueError, subprocess.SubprocessError, TypeError):
        return None


def bind_open_session(state, task, gen, workspace, pid, alive=None, source="cli", *, hook_server=None):
    # The exec helper follows its parent; the server launch supplies its owned
    # Popen's poll instead, so both paths stop when their exact engine exits.
    alive = alive or (lambda: os.getppid() == pid)
    try:
        meta = metadata(state, task)
    except OSError:
        return False
    if meta.get("busy_gen") != gen or meta.get("harness") != "codex":
        return False
    codex_home = str(configured_codex_home())
    deadline = time.monotonic() + BIND_SECONDS
    while time.monotonic() < deadline and alive():
        # Session ownership is independent of the busy classifier's version pin.
        session = open_rollout(pid, codex_home, workspace, source)
        if not alive():
            break
        if session:
            bind(state, task, gen, session)
            if os.environ.get("FM_DIAGNOSTICS") != "0" and alive():
                if (hook_server is not None and hook_server.pid == pid and hook_server.poll() is None
                        and source == "vscode"):
                    observe_hooks(state, task, gen, pid, session, alive)
                else:
                    # A local resume retains the original client settings.
                    # No native results here says nothing about hook success.
                    try:
                        from fm_codex_hooks import coverage
                        coverage(pid, "local-no-stream")
                    except ImportError:
                        pass
            return True
        time.sleep(BIND_POLL_SECONDS)
    try:
        unbound(state, task, gen, "transcript-timeout" if alive() else "engine-exited-before-bind")
    except (OSError, ValueError, KeyError):
        pass
    return False


def darwin_open_descriptors(pid, home):
    result = subprocess.run(["lsof", "-nP", "-a", "-p", str(pid), "-F0fDin"],
                            capture_output=True, timeout=5, check=True)
    record = {}
    # NUL separates fields; a newline separates file records. Names may
    # themselves contain spaces and newlines. Read only numeric descriptors.
    for raw in [*result.stdout.split(b"\0"), b"f"]:
        field = raw.lstrip(b"\n")
        if not field:
            continue
        if field[:1] == b"f":
            if record.get(b"f", b"").isdigit() and b"n" in record:
                target = Path(os.fsdecode(record[b"n"]))
                if target.parent == home / "thread-writer-locks" or ROLLOUT.fullmatch(target.name):
                    info = target.lstat()
                    if (not stat.S_ISREG(info.st_mode) or int(record[b"i"]) != info.st_ino
                            or int(record[b"D"], 0) != info.st_dev):
                        raise ValueError("descriptor identity changed")
                    yield target, target
            record = {}
        record[field[:1]] = field[1:]


def open_descriptors(pid, home):
    if sys.platform == "darwin":
        yield from darwin_open_descriptors(pid, home)
    elif sys.platform == "linux":
        for entry in (Path("/proc") / str(pid) / "fd").iterdir():
            try:
                yield Path(os.readlink(entry)), entry
            except FileNotFoundError:
                continue
    else:
        raise ValueError("unsupported process descriptor source")


def header_version_ok(header_version, binding, session):
    """A rollout header names the Codex that created the session. A resumed
    session keeps that header while a later qualified Codex appends to it."""
    if header_version == binding["version"]:
        return True
    return binding.get("resumed_session") == session and activity_qualified(header_version)


def sample(binding):
    pid = binding["pid"]
    if type(pid) is not int or pid <= 1 or identity(pid) != binding["identity"]:
        raise ValueError("stale process")
    if not os.path.samefile(native_image(pid), binding["executable"]):
        raise ValueError("executable changed")
    home = Path(binding["codex_home"])
    logs, locks = {}, set()
    for target, entry in open_descriptors(pid, home):
        if target.parent == home / "thread-writer-locks" and target.suffix == ".lock":
            locks.add(target.stem)
        match = ROLLOUT.fullmatch(target.name)
        if match and target.parent.parent.parent.parent == home / "sessions":
            if target.is_symlink() or not stat.S_ISREG(entry.stat().st_mode):
                raise ValueError("invalid rollout")
            if not os.path.samefile(entry, target):
                raise ValueError("replaced rollout")
            logs[str(target)] = (entry, match[1])
    primary, reviews = {}, {}
    for name, (entry, session) in logs.items():
        with entry.open("rb") as stream:
            header = decode(stream.readline(LIMIT + 1))
        if not isinstance(header, dict) or not isinstance(header.get("payload"), dict):
            raise ValueError("invalid session metadata")
        payload = header.get("payload", {})
        if (header.get("type") != "session_meta" or payload.get("id") != session
                or not header_version_ok(payload.get("cli_version"), binding, session)
                or payload.get("cwd") != binding["workspace"]):
            raise ValueError("session identity mismatch")
        if payload.get("source") == binding.get("source", "cli"):
            primary[name] = (entry, session)
        elif (payload.get("source") == {"subagent": {"other": "guardian"}}
              and payload.get("thread_source") == "guardian_review"):
            reviews[session] = payload.get("parent_thread_id")
        else:
            raise ValueError("unrecognized concurrent session")
    if len(primary) != 1:
        raise ValueError("ambiguous or absent rollout")
    name, (entry, session) = next(iter(primary.items()))
    if locks != {session, *reviews} or any(parent != session for parent in reviews.values()):
        raise ValueError("writer identity mismatch")
    info = entry.stat()
    return entry, session, (name, info.st_dev, info.st_ino)


def turn_failure(error):
    if not isinstance(error, dict) or not error:
        return None
    category = error.get("codex_error_info") or error.get("codexErrorInfo")
    if isinstance(category, dict) and len(category) == 1:
        category = next(iter(category))
    if not isinstance(category, str) or not TOKEN.fullmatch(category) or len(category) > 80:
        category = "provider-error"
    message = error.get("message")
    if isinstance(message, str):
        message = " ".join("".join(c if c.isprintable() else " " for c in message[:2048]).split())
    return category, message if isinstance(message, str) and message else "Codex did not provide an error message."


def check_event_binding(payload, session):
    if "thread_id" in payload and payload["thread_id"] != session:
        raise ValueError("conflicting thread")
    attribution = payload.get("turn_attribution")
    if isinstance(attribution, dict) and attribution.get("turn_id") != payload.get("turn_id"):
        raise ValueError("conflicting turn attribution")


def fold(handle, binding, session, version, events=None, *, failure=None):
    """events, when given, is every event type the rollout may contain."""
    active, seen, settled, uncertain = None, set(), False, False
    for number, line in enumerate(iter(lambda: handle.readline(LIMIT + 1), b"")):
        if len(line) > LIMIT:
            raise ValueError("oversize rollout record")
        if not line.endswith(b"\n"):
            raise RolloutChanged("partial rollout")
        row = decode(line)
        if not isinstance(row, dict):
            raise ValueError("invalid row")
        payload = row.get("payload")
        if not isinstance(payload, dict):
            raise ValueError("invalid payload")
        if number == 0:
            if (row.get("type") != "session_meta" or payload.get("id") != session
                    or not header_version_ok(payload.get("cli_version"), dict(binding, version=version), session)
                    or payload.get("source") != binding.get("source", "cli")
                    or payload.get("cwd") != binding["workspace"]):
                raise ValueError("session identity mismatch")
            continue
        if row.get("type") == "session_meta":
            raise ValueError("multiple sessions")
        if row.get("type") != "event_msg":
            continue
        check_event_binding(payload, session)
        event = payload.get("type")
        if events is not None and event not in events:
            raise ValueError("unqualified rollout event")
        if (binding.get("resumed_session") == session and event in ("task_started", "task_complete", "turn_aborted", "error")
                and timestamp(row["timestamp"]) < binding["resumed_at"]):
            continue
        if event == "task_started":
            turn = payload.get("turn_id")
            if not isinstance(turn, str) or not TOKEN.fullmatch(turn) or turn in seen or active:
                raise ValueError("conflicting turn start")
            active = turn
            seen.add(turn)
            settled, uncertain = False, False
            if failure is not None:
                failure.clear()
        elif event in ("task_complete", "turn_aborted"):
            if not active or payload.get("turn_id") != active:
                raise ValueError("unmatched turn close")
            if failure is not None:
                detail = turn_failure(payload.get("error"))
                if detail:
                    failure[:] = [session, active, *detail]
            active, settled, uncertain = None, True, False
        elif event == "error":
            if "turn_id" in payload and payload["turn_id"] != active:
                raise ValueError("conflicting error turn")
            uncertain = True
    if uncertain:
        return "unknown"
    return "busy" if active else "idle" if settled else "unknown"


def recent_turn_outcome(log, binding, session):
    # The runtime already vouches for the thread and the caller verifies the
    # rollout header and snapshot. Find the latest lifecycle event. Its start
    # can be outside the window on a long turn; the native thread proves the
    # worker is no longer active and a newer start would supersede that close.
    size = os.fstat(log.fileno()).st_size
    if size - log.tell() > TURN_TAIL:
        log.seek(size - TURN_TAIL - 1)
        if log.read(1) != b"\n":
            log.readline(TURN_TAIL)
    tail = log.read(TURN_TAIL)
    if not tail.endswith(b"\n"):
        return "-", None
    for raw in reversed(tail.splitlines()):
        if not any(token in raw for token in (b'"task_started"', b'"task_complete"', b'"turn_aborted"')):
            continue
        row = decode(raw)
        if row.get("type") != "event_msg":
            continue
        payload = row["payload"]
        event = payload.get("type")
        if event not in ("task_started", "task_complete", "turn_aborted"):
            continue
        check_event_binding(payload, session)
        turn = payload.get("turn_id")
        if not isinstance(turn, str) or not TOKEN.fullmatch(turn):
            raise ValueError("invalid turn")
        if binding.get("resumed_session") == session and timestamp(row["timestamp"]) < binding["resumed_at"]:
            break
        return turn, None if event == "task_started" else turn_failure(payload.get("error"))
    return "-", None


def verify_private_endpoint(binding, launch=False):
    path = Path(binding["endpoint"])
    binary = Path(binding["executable"])
    if not binary.is_absolute():
        raise ValueError("different Codex executable")
    # A launch binds the installed Codex. An upgrade then installs another
    # release but leaves the worker on the one it launched; its server's own
    # image, checked below, still proves the binding.
    if launch:
        installed = shutil.which("codex")
        if not installed or not os.path.samefile(binary, installed):
            raise ValueError("different Codex executable")
    if not os.path.samefile(native_image(binding["pid"]), binary):
        raise ValueError("server executable changed")
    info = path.lstat()
    folder = path.parent.lstat()
    if (not stat.S_ISSOCK(info.st_mode) or path.resolve(strict=True) != path
            or info.st_uid != os.getuid() or folder.st_uid != os.getuid() or folder.st_mode & 0o077
            or [info.st_dev, info.st_ino] != binding["endpoint_identity"]
            or identity(binding["pid"]) != binding["identity"]):
        raise ValueError("private worker endpoint changed")
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
        connection.settimeout(2)
        connection.connect(str(path))
        if peer_identity(connection) != (binding["pid"], os.geteuid()):
            raise ValueError("different server process")


def launch_transcript(meta):
    launch = meta["spawn_gen"]
    with Path(meta["sessions_file"]).open() as index:
        rows = [row for row in map(decode, index) if row.get("launch") == launch
                and row.get("status") == "active" and row.get("harness") == "codex"]
    if len(rows) != 1 or not rows[0].get("session"):
        raise ValueError("unbound launch")
    return Path(rows[0]["session"])


def native_thread_activity(client, session, workspace, *, observe=False):
    def loaded():
        page = client.request("thread/loaded/list", {"limit": 32})
        ids = page["data"]
        if (not isinstance(ids, list) or len(ids) > 32 or page.get("nextCursor") is not None
                or any(not isinstance(i, str) or not re.fullmatch(UUID, i) for i in ids)
                or len(set(ids)) != len(ids) or session not in ids):
            raise ValueError("incomplete runtime inventory")
        return set(ids)

    threads = loaded()
    active, primary_error, auxiliary_error = False, False, False
    for thread in threads:
        item = client.request("thread/read", {"threadId": thread, "includeTurns": False}, worker_activity=True)
        if item["cwd"] != workspace:
            raise ValueError("different worker workspace")
        if thread == session and item["ephemeral"]:
            raise ValueError("worker thread changed")
        if thread != session and item["parent"] != session and not (item["ephemeral"] and item["parent"] is None):
            raise ValueError("unrelated loaded thread")
        if observe and item["status"] == "systemError":
            primary_error |= thread == session
            auxiliary_error |= thread != session
        elif item["status"] not in ("idle", "active"):
            raise ValueError("unverified runtime state")
        active |= item["status"] == "active"
    if loaded() != threads:
        raise ValueError("loaded threads changed")
    if active:
        return "busy"
    if primary_error:
        return "systemError"
    return "unknown" if auxiliary_error else "idle"


def private_rollout(binding, state, task, gen):
    verify_private_endpoint(binding)
    meta = metadata(state, task)
    path = launch_transcript(meta)
    home = Path(binding["codex_home"]) / "sessions"
    match = ROLLOUT.fullmatch(path.name)
    if not match or path.is_symlink() or home not in path.resolve(strict=True).parents:
        raise ValueError("invalid saved worker thread")
    session = match[1]
    with path.open("rb") as log:
        snapshot = os.fstat(log.fileno())
        header = decode(log.readline(LIMIT + 1))
    first = header["payload"]
    if (header.get("type") != "session_meta" or first.get("id") != session
            or first.get("cwd") != binding["workspace"] or first.get("source") != binding["source"]
            or not header_version_ok(first.get("cli_version"), binding, session) or meta.get("busy_gen") != gen):
        raise ValueError("unrelated worker thread")
    return meta, path, session, snapshot


def observe_hooks(state, task, gen, pid, transcript, alive):
    """Best-effort diagnostics on the binder thread, outside the hook deadline."""
    try:
        from fm_codex_hooks import coverage, observe
        binding = decode(owner_path(state, task, gen).read_text())
        if (binding.get("schema") != 1 or binding.get("gen") != gen or binding.get("pid") != pid
                or not binding.get("endpoint") or binding.get("source") != "vscode"):
            return
        meta, path, session, _ = private_rollout(binding, state, task, gen)
        if (path != Path(transcript) or meta.get("harness") != "codex"
                or str(Path(meta["worktree"]).resolve()) != binding["workspace"]):
            return

        def current():
            if not alive() or generation(state, task) != gen:
                return False
            latest = metadata(state, task)
            return (all(latest.get(k) == meta[k] for k in ("spawn_gen", "busy_gen", "worktree", "harness"))
                    and launch_transcript(latest) == path
                    and decode(owner_path(state, task, gen).read_text()) == binding)

        rpc = runpy.run_path(str(Path(__file__).with_name("fm-codex-native-rpc.py")))
        args = SimpleNamespace(remote="unix://" + binding["endpoint"], executable=binding["executable"],
                               owner_pid=pid, wait_for_idle=0)
        args.socket_owner = rpc["owner_proof"](args)
        client = rpc["Client"](args, {})
        try:
            observe(client, session, binding["workspace"], pid, current,
                    coverage_report=lambda verdict: coverage(pid, verdict))
        finally:
            client.close()
    except (OSError, ValueError, KeyError, TypeError, AttributeError, ImportError,
            IndexError, EOFError, struct.error, subprocess.SubprocessError):
        # A disappearing worker or unsupported response cannot affect control.
        # The macOS peer check can fail with struct.error; this daemon thread
        # must end quietly rather than print over the worker's terminal.
        return


def closing_usage(state, task):
    """Read once, before the endpoint disappears. Never launch or resume a client."""
    gen = generation(state, task)
    binding = decode(owner_path(state, task, gen).read_text())
    if (binding.get("schema") != 1 or binding.get("gen") != gen
            or not binding.get("endpoint") or binding.get("source") != "vscode"):
        return
    meta, path, session, snapshot = private_rollout(binding, state, task, gen)
    if (meta.get("harness") != "codex" or not meta.get("worktree")
            or str(Path(meta["worktree"]).resolve()) != binding["workspace"]):
        return
    rpc = runpy.run_path(str(Path(__file__).with_name("fm-codex-native-rpc.py")))
    args = SimpleNamespace(remote="unix://" + binding["endpoint"], executable=binding["executable"],
                           owner_pid=binding["pid"], wait_for_idle=0)
    args.socket_owner = rpc["owner_proof"](args)
    client = rpc["Client"](args, {})
    try:
        client.deadline = time.monotonic() + 1.5
        client.upgrade()
        client.request("initialize", {"clientInfo": {"name": "firstmate-worker-usage", "version": "1"},
                                       "capabilities": {"experimentalApi": True, "requestAttestation": False}})
        client.send({"method": "initialized"})
        thread = client.request("thread/read", {"threadId": session, "includeTurns": False}, worker_activity=True)
        if (thread["ephemeral"] or thread["parent"] or thread["cwd"] != binding["workspace"]
                or thread["status"] not in ("idle", "systemError")):
            return
        micros = client.request("account/usage/read", {"threadId": session})
    finally:
        client.close()
    after = path.stat()
    if (generation(state, task) == gen and metadata(state, task) == meta
            and decode(owner_path(state, task, gen).read_text()) == binding
            and os.path.samestat(snapshot, after) and snapshot.st_size == after.st_size
            and snapshot.st_mtime_ns == after.st_mtime_ns and launch_transcript(meta) == path):
        record_closing_credits(meta, path, session, micros)


def private_activity(binding, state, task, gen, observe=False):
    # A task-owned server can attest even an auxiliary thread with no rollout.
    # Every loaded thread must be accounted for before a worker can be idle.
    meta, path, session, snapshot = private_rollout(binding, state, task, gen)
    rpc = runpy.run_path(str(Path(__file__).with_name("fm-codex-native-rpc.py")))
    client = rpc["Client"](SimpleNamespace(remote="unix://" + binding["endpoint"],
                                            executable=binding["executable"], wait_for_idle=1), {})
    try:
        client.upgrade()
        client.request("initialize", {"clientInfo": {"name": "firstmate-worker-observer", "version": "1"},
                                       "capabilities": {"experimentalApi": True, "requestAttestation": False}})
        client.send({"method": "initialized"})
        verdict = native_thread_activity(client, session, binding["workspace"], observe=observe)
    finally:
        client.close()
    verify_private_endpoint(binding)
    failure = []
    # A failed auxiliary thread is terminal but cannot attest the outcome of
    # the main turn. In that case only the main rollout can prove the failure.
    if observe and verdict in ("idle", "systemError", "unknown"):
        turn, detail = "-", None
        try:
            with path.open("rb") as log:
                opened = os.fstat(log.fileno())
                if (opened.st_dev, opened.st_ino) != (snapshot.st_dev, snapshot.st_ino):
                    raise OSError("worker rollout replaced")
                log.readline(LIMIT + 1)
                turn, detail = recent_turn_outcome(log, binding, session)
        except (ValueError, KeyError, TypeError, AttributeError):
            pass  # A native systemError still attests a failure without rollout details.
        if not detail and verdict == "systemError":
            detail = "systemError", "Codex reported a system error without turn error details."
        if detail:
            failure = [session, turn, *detail]
    after = path.stat()
    if ((after.st_dev, after.st_ino, after.st_size, after.st_mtime_ns) !=
            (snapshot.st_dev, snapshot.st_ino, snapshot.st_size, snapshot.st_mtime_ns)
            or generation(state, task) != gen or metadata(state, task) != meta
            or decode(owner_path(state, task, gen).read_text()) != binding):
        raise ValueError("worker generation changed")
    return activity_result(verdict, "codex-runtime", gen, failure)


def running_owner_binding(state, task, gen):
    """Recover a proven current worker binding after an in-place adapter upgrade."""
    if sys.platform not in ("linux", "darwin"):
        return
    meta = metadata(state, task)
    launch = meta.get("spawn_gen")
    if (not launch or meta.get("busy_gen") != gen or meta.get("harness") != "codex"
            or meta.get("process_scope") != f"{state.resolve()}/{task}:{launch}"):
        return
    path = launch_transcript(meta)
    home = configured_codex_home()
    match = ROLLOUT.fullmatch(path.name)
    if not match or path.is_symlink() or home / "sessions" not in path.resolve(strict=True).parents:
        return
    result = subprocess.run(["lsof", "-t", "--", str(path)], capture_output=True, timeout=5, check=True)
    binary = shutil.which("codex")
    if not binary:
        return
    candidates = []
    for raw_pid in set(result.stdout.splitlines()):
        pid = int(raw_pid)
        if not os.path.samefile(native_image(pid), binary):
            continue
        if sys.platform == "darwin":
            host = runpy.run_path(str(Path(__file__).with_name("fm-worker-processes.py")))
            raw = host["darwin_process_args"](pid)[1]
        else:
            raw = (Path("/proc") / str(pid) / "cmdline").read_bytes().split(b"\0")
        command = [os.fsdecode(arg) for arg in raw if arg]
        binding = owner_binding(state, task, gen, meta["worktree"], [binary, *command[1:]], pid, "cli")
        entry, session, _ = sample(binding)
        if session != match[1] or not os.path.samefile(entry, path):
            continue
        owned = subprocess.run([sys.executable, str(Path(__file__).with_name("fm-worker-processes.py")),
                                "owns", str(state / (task + ".meta")), str(pid)], timeout=10)
        if owned.returncode == 0 and identity(pid) == binding["identity"]:
            candidates.append(binding)
    if len(candidates) == 1 and metadata(state, task) == meta and generation(state, task) == gen:
        return candidates[0]
    return None


def activity_result(verdict, source, gen, failure):
    if failure:
        session, turn, category, message = failure
        return f"unknown {source}\t{gen}:{session}:{turn}\t{category}\t{message}"
    return verdict + " " + source


def classify(state, task, observe=False):
    source = "codex-unverified"
    try:
        gen = generation(state, task)
        path = owner_path(state, task, gen)
        if not path.is_file():
            recovered = running_owner_binding(state, task, gen)
            if recovered is None:
                return "unknown " + source
            try:
                save_owner(state, task, gen, recovered)
            except FileExistsError:
                pass
        source = "codex-rollout"
        binding = decode(path.read_text())
        if (binding["schema"] != 1
                or ("endpoint" not in binding and not activity_qualified(binding["version"])) or binding["gen"] != gen
                or binding.get("source", "cli") not in ("cli", "vscode")):
            raise ValueError("unsupported binding")
        if "endpoint" in binding:
            source = "codex-runtime"
            return private_activity(binding, state, task, gen, observe)
        failure = []
        entry, session, before = sample(binding)
        with entry.open("rb") as handle:
            info = os.fstat(handle.fileno())
            if (info.st_dev, info.st_ino) != before[1:]:
                raise ValueError("descriptor replaced")
            for attempt in range(2):
                try:
                    event_types = None if binding["version"] in QUALIFIED_VERSIONS else QUALIFIED_EVENTS
                    if observe:
                        failure.clear()
                        verdict = fold(handle, binding, session, binding["version"], event_types, failure=failure)
                    else:
                        verdict = fold(handle, binding, session, binding["version"], event_types)
                    if os.fstat(handle.fileno()).st_size != info.st_size:
                        raise RolloutChanged("rollout changed during read")
                    break
                except RolloutChanged:
                    if attempt:
                        raise
                    handle.seek(0)
                    info = os.fstat(handle.fileno())
        _, after_session, after = sample(binding)
        if (session != after_session or before != after or generation(state, task) != gen
                or decode(path.read_text()) != binding):
            raise ValueError("binding changed during read")
        pinned = state / (task + ".codex-session." + gen + ".json")
        session_binding = {"session": session, "rollout": list(before)}
        try:
            with pinned.open("x") as handle:
                json.dump(session_binding, handle)
        except FileExistsError:
            if decode(pinned.read_text()) != session_binding:
                raise ValueError("session changed within launch generation")
        if generation(state, task) != gen:
            raise ValueError("generation changed during session binding")
        try:
            if (state / (task + ".meta")).exists():
                bind(state, task, gen, before[0])
        except (OSError, ValueError, KeyError) as error:
            print("warning: session record failed: " + str(error), file=sys.stderr)
        return activity_result(verdict, source, gen, failure if verdict == "idle" else [])
    except (OSError, ValueError, EOFError, KeyError, TypeError, IndexError, subprocess.SubprocessError):
        return "unknown " + source


def last_turn_complete(rollout, window=4 << 20):
    """Epoch seconds of the rollout's last task_complete within its tail, or None."""
    finished = None
    with open(rollout, "rb") as handle:
        handle.seek(max(0, os.fstat(handle.fileno()).st_size - window))
        for raw in handle:
            if b'"task_complete"' not in raw:
                continue
            try:
                row = json.loads(raw)
                if row.get("type") == "event_msg" and row["payload"].get("type") == "task_complete":
                    stamp = row["timestamp"].replace("Z", "+00:00")
                    finished = dt.datetime.fromisoformat(stamp).timestamp()
            except (ValueError, KeyError, TypeError, AttributeError):
                continue
    return finished


def last_turn_end(rollout, window=4 << 20):
    """Epoch seconds of the rollout's last turn event within its tail when that
    event ends the turn, or None while a turn is open."""
    ended = None
    with open(rollout, "rb") as handle:
        handle.seek(max(0, os.fstat(handle.fileno()).st_size - window))
        for raw in handle:
            if b'"event_msg"' not in raw:
                continue
            try:
                row = json.loads(raw)
                event = row["payload"].get("type") if row.get("type") == "event_msg" else None
                if event == "task_started":
                    ended = None
                elif event in ("task_complete", "turn_aborted"):
                    ended = dt.datetime.fromisoformat(row["timestamp"].replace("Z", "+00:00")).timestamp()
            except (ValueError, KeyError, TypeError, AttributeError):
                continue
    return ended


def primary_turn_end(pid, workspace):
    """The end of a Codex primary's last turn, read from the one rollout its live
    process holds open for this workspace. Codex writes task_complete after its
    Stop hooks, so a turn end here is final even when a Stop hook timed out."""
    rollout = open_rollout(pid, configured_codex_home(), str(Path(workspace).resolve()), "cli")
    if rollout is None:
        return None
    ended = last_turn_end(rollout)
    return None if ended is None else int(ended)


def turn_backstop(state, failures=False):
    """Touch ID.turn-ended for live Codex workers whose last completed turn it missed."""
    for meta in sorted(state.glob("*.meta")):
        task = meta.name[:-len(".meta")]
        if not TOKEN.fullmatch(task):
            continue
        try:
            fields = dict(line.split("=", 1) for line in meta.read_text().splitlines() if "=" in line)
            if (not fields.get("harness", "").startswith("codex") or fields.get("kind") == "secondmate"
                    or (state / (task + ".parked")).exists()):
                continue
            gen = generation(state, task)
            owner = decode(owner_path(state, task, gen).read_text())
            os.kill(int(owner["pid"]), 0)
        except (OSError, ValueError, KeyError, TypeError):
            continue
        observation = classify(state, task, observe=failures)
        if "\t" in observation:
            print(f"{task}\t{observation}", flush=True)
        if observation != "idle codex-rollout":
            continue
        try:
            pinned = decode((state / (task + ".codex-session." + gen + ".json")).read_text())
            finished = last_turn_complete(pinned["rollout"][0])
            marker = state / (task + ".turn-ended")
            seen = marker.stat().st_mtime if marker.exists() else 0
            if finished is None or finished <= seen or generation(state, task) != gen:
                continue
            marker.touch()
        except (OSError, ValueError, KeyError, TypeError, IndexError):
            continue
        print(task)


def main():
    if sys.argv[1:] in (["--help"], ["-h"]):
        print(__doc__)
        return
    if sys.argv[1:2] == ["skill-setting"] and len(sys.argv) == 4:
        flags = skill_description_flags(sys.argv[2], sys.argv[3])
        if flags:
            print(flags[-1])
        return
    if sys.argv[1:2] == ["notify"] and len(sys.argv) == 8:
        native_notify(Path(sys.argv[2]), *sys.argv[3:])
        return
    if sys.argv[1:2] == ["notify-cli"] and len(sys.argv) == 8:
        cli_notify(Path(sys.argv[2]), *sys.argv[3:])
        return
    if sys.argv[1:2] == ["turn-backstop"] and sys.argv[3:] in ([], ["--failures"]) and len(sys.argv) >= 3:
        turn_backstop(Path(sys.argv[2]), failures=len(sys.argv) == 4)
        return
    if sys.argv[1:2] == ["primary-turn-end"] and len(sys.argv) == 4 and sys.argv[2].isdigit():
        ended = primary_turn_end(int(sys.argv[2]), sys.argv[3])
        if ended is not None:
            print(ended)
        return
    if len(sys.argv) < 4:
        raise SystemExit("usage: fm-codex-activity.py --help")
    action, state, task, *args = sys.argv[1:]
    if not TOKEN.fullmatch(task):
        raise ValueError("invalid task")
    state = Path(state)
    if action == "launch" and len(args) >= 3 and TOKEN.fullmatch(args[0]):
        launch(state, task, args[0], args[1], args[2:])
    elif action == "bind-session" and (len(args) == 3 or (len(args) == 4 and args[3] in ("cli", "vscode"))):
        bind_open_session(state, task, args[0], str(Path(args[1]).resolve()), int(args[2]),
                          source=args[3] if len(args) == 4 else "cli")
    elif action in ("classify", "observe") and not args:
        print(classify(state, task, observe=action == "observe"))
    elif action == "closing-usage" and not args:
        try:
            closing_usage(state, task)
        except (OSError, ValueError, TypeError, KeyError, IndexError, AttributeError, EOFError, subprocess.SubprocessError):
            pass  # The client may lack a thread meter or have already stopped.
    else:
        raise ValueError("usage: fm-codex-activity.py launch STATE ID GEN WORKSPACE CODEX [ARGS...] | classify STATE ID")


if __name__ == "__main__":
    main()
