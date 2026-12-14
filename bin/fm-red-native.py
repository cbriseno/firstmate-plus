#!/usr/bin/env python3
"""Native preparation and terminal receipts for a single red operation.

The coordinator owns the operation UUID and its private durable directory.
Preflight returns ready + destination, or unsupported with a typed reason.
Prepare consumes that exact destination and persists the possible send before
submitting it. Observe is read-only with respect to the native endpoint.
Retire revokes the backend creation gate before examining any inventory.
Handoff transfers the same pane to the coordinator's initializer. That
initializer still owns verification and consumption of the worker permit.
"""

import argparse
import fcntl
import json
import os
from pathlib import Path
import re
import select
import stat
import subprocess
import sys
import tempfile
import time
import uuid


EPOCH = "@fm_red_epoch"
WINDOW_FORMAT = (
    "#{session_id}\t#{window_id}\t#{pane_id}\t#{pane_pid}\t"
    "#{window_panes}\t#{pane_current_path}\t#{window_linked_sessions}\t"
    "#{session_name}\t#{window_name}\t#{automatic-rename}\t#{allow-rename}"
)
NATIVE_ID = "#{session_id}:#{window_id}:#{pane_id}:#{pane_pid}"
CONTROL_TIMEOUT = 5
CERTIFIED_TMUX = {"3.3a", "3.5a"}


class Unavailable(Exception):
    """No authoritative receipt was returned by the adapter."""


def response(state, reason, operation=None, **data):
    return {"operation": operation, "state": state, "reason": reason, **data}


def canonical_private(value):
    path = Path(value)
    info = path.lstat()
    if (not path.is_absolute() or path.resolve() != path
            or not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid()
            or info.st_mode & 0o077):
        raise ValueError("expected a canonical, user-owned private directory")
    return path


def save(path, data):
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as stream:
        temp = Path(stream.name)
        try:
            json.dump(data, stream, sort_keys=True)
            stream.write("\n")
            stream.flush()
            os.fsync(stream.fileno())
            os.replace(temp, path)
            directory = os.open(path.parent, os.O_RDONLY)
            try:
                os.fsync(directory)
            finally:
                os.close(directory)
        finally:
            temp.unlink(missing_ok=True)


def load(path):
    try:
        return json.loads(path.read_text())
    except FileNotFoundError:
        return None


def quote(value):
    # tmux control mode parses its own command language, not a POSIX shell.
    if any(c in value for c in "\0\r\n"):
        raise ValueError("invalid tmux argument")
    return '"' + re.sub(r'([\\"$])', r'\\\1', value) + '"'


def line(*args):
    return " ".join(quote(str(arg)) for arg in args)


def cli(socket, *args):
    try:
        result = subprocess.run(
            ["tmux", "-N", "-S", socket, *args], text=True, capture_output=True,
            timeout=CONTROL_TIMEOUT, check=True,
        )
    except subprocess.CalledProcessError as error:
        if error.stderr.startswith("no such session: "):
            raise Unavailable("tmux_session_gone") from error
        raise Unavailable("tmux_transport_unavailable") from error
    except (OSError, subprocess.SubprocessError) as error:
        raise Unavailable("tmux_transport_unavailable") from error
    return result.stdout.rstrip("\n")


def without_hooks(socket, session, allow_gone=False):
    # show-hooks has no completion hook in the certified tmux release.
    # Array entries carry a subscript even when configured at a sparse index.
    for args in (("-g",), ("-gw",), ("-t", session), ("-wt", session), ("-pt", session)):
        try:
            hooks = cli(socket, "show-hooks", *args)
        except Unavailable as error:
            if allow_gone and str(error) == "tmux_session_gone":
                return
            raise
        if re.search(r"\[\d+\]", hooks):
            raise Unavailable("tmux_hooks_configured")


def compare(fmt, value):
    return "#{==:" + fmt + "," + value + "}"


def both(*conditions):
    test = conditions[0]
    for condition in conditions[1:]:
        test = "#{&&:" + test + "," + condition + "}"
    return test


def conditional(test, commands):
    return "if-shell -F " + quote(test) + " { " + " ; ".join(commands) + " }"


def control_request(destination, commands, marker, attach_to_home):
    session = destination["session"]
    original = compare("#{" + EPOCH + "}", destination["epoch"])
    # The initial command can attach only to the recorded server and session.
    # The native conditional also guards the command batch. It cannot enter a
    # replacement runtime even if the original socket path was reused.
    commands = [*commands, line("display-message", "-p", marker)]
    if attach_to_home:
        initial = line("attach-session", "-E", "-f", "ignore-size,no-output,read-only", "-t", session)
        test = both(original, compare("#{session_id}", session))
        batch = conditional(test, commands) + "\n"
    else:
        # Reconciliation may outlive the original home session. Open a
        # command connection to the recorded backend epoch, without attaching
        # to any other session. These commands cannot issue a new creation.
        initial = " ; ".join(commands)
        batch = ""
    return ["tmux", "-NC", "-S", destination["socket"], "if-shell", "-F", original, initial], batch


def control(destination, commands, *, attach_to_home=True):
    """One connection to the original server for both epoch check and action."""
    marker = "fm-end-" + uuid.uuid4().hex
    args, batch = control_request(destination, commands, marker, attach_to_home)
    try:
        with subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.DEVNULL) as client:
            try:
                # Keep stdin open until tmux acknowledges the final command.
                # EOF can detach a control client with work still in its queue.
                if batch:
                    receive(client.stdout.fileno(), session=destination["session"])
                    client.stdin.write(batch.encode())
                    client.stdin.flush()
                return receive(client.stdout.fileno(), marker)
            finally:
                client.terminate()
                try:
                    client.wait(timeout=1)
                except subprocess.TimeoutExpired:
                    client.kill()
    except OSError as error:
        raise Unavailable("tmux_transport_unavailable") from error


def receive(fd, marker=None, *, session=None):
    # Ignore asynchronous notifications. Each block is a native command
    # result. An error or lost final response leaves the operation recoverable.
    rows = []
    active = False
    pending = b""
    deadline = time.monotonic() + CONTROL_TIMEOUT
    while time.monotonic() < deadline:
        if not select.select([fd], [], [], max(0, deadline - time.monotonic()))[0]:
            break
        chunk = os.read(fd, 65536)
        if not chunk:
            break
        *lines, pending = (pending + chunk).split(b"\n")
        for raw in lines:
            row = os.fsdecode(raw)
            if session and row.startswith(f"%session-changed {session} "):
                return []
            if row.startswith("%begin "):
                active = True
            elif row.startswith("%error "):
                raise Unavailable("tmux_command_unconfirmed")
            elif row.startswith("%end "):
                active = False
                if rows and rows[-1] == marker:
                    return rows[:-1]
            elif active:
                rows.append(row)
    raise Unavailable("tmux_epoch_or_response_unconfirmed")


def preflight(args):
    if args.route != "tmux":
        return response(
            "unsupported", "herdr_first_process_and_terminality_unverified",
            route=args.route, version=args.herdr_version or "unknown",
            first_process=False, terminality=False,
        )
    socket, session = args.socket, args.session
    if not socket or not os.path.isabs(socket) or "," in socket or not re.fullmatch(r"\$\d+", session or ""):
        return response("unsupported", "tmux_destination_not_exact", route="tmux")
    version = "unknown"
    try:
        info = os.lstat(socket)
        if info.st_uid != os.getuid() or not stat.S_ISSOCK(info.st_mode):
            raise Unavailable("tmux_socket_not_owned")
        without_hooks(socket, session)
        fmt = "#{version}\t#{session_id}\t#{session_grouped}"
        version, identity, grouped = cli(socket, "display-message", "-pt", session, fmt).split("\t")
        if version not in CERTIFIED_TMUX:
            raise Unavailable("tmux_version_unverified")
        if identity != session or grouped != "0":
            raise Unavailable("tmux_session_not_exclusive")
        epoch = uuid.uuid4().hex
        cli(socket, "set-option", "-soq", EPOCH, epoch)
        epoch = cli(socket, "show-options", "-sqv", EPOCH)
        if not re.fullmatch(r"[0-9a-f]{32}", epoch):
            raise Unavailable("tmux_epoch_unavailable")
        destination = {"route": "tmux", "socket": socket, "session": session, "epoch": epoch, "version": version}
        if control(destination, [line("display-message", "-p", fmt)]) != [f"{version}\t{session}\t0"]:
            raise Unavailable("tmux_destination_changed")
    except (OSError, ValueError, Unavailable) as error:
        reason = str(error) if isinstance(error, Unavailable) else "tmux_preflight_unavailable"
        return response("unsupported", reason, route="tmux", version=version)
    return response("ready", "tmux_native_gate", route="tmux", version=version,
                    first_process=True, terminality=True, destination=destination)


def validation(destination):
    if (not isinstance(destination, dict) or destination.get("route") != "tmux"
            or destination.get("version") not in CERTIFIED_TMUX
            or not isinstance(destination.get("socket"), str)
            or not os.path.isabs(destination["socket"]) or "," in destination["socket"]
            or not re.fullmatch(r"\$\d+", destination.get("session", ""))
            or not re.fullmatch(r"[0-9a-f]{32}", destination.get("epoch", ""))):
        raise ValueError("invalid preflight destination")


class Operation:
    def __init__(self, directory, operation):
        self.directory = directory
        self.operation = operation
        self.journal = directory / "native.json"
        self.data = load(self.journal)
        if self.data and (self.data.get("schema"), self.data.get("operation")) != (1, operation):
            raise ValueError("native journal belongs to a different operation or schema")
        self.gate = "@fm_red_" + uuid.UUID(operation).hex
        self.label = "red-preparation-" + operation
        self.attach_to_home = True

    def write(self, **changes):
        self.data.update(changes)
        save(self.journal, self.data)

    def reply(self, state, reason, **data):
        return response(state, reason, self.operation, **data)

    def command(self, *commands):
        return control(self.data["destination"], commands, attach_to_home=self.attach_to_home)

    def inventory(self, window):
        rows = self.command(line("list-panes", "-aF", WINDOW_FORMAT,
                                 "-f", compare("#{window_id}", window)))
        panes = []
        for row in rows:
            session, window, pane, pid, count, cwd, links, name, label, auto, allow = row.split("\t")
            panes.append({
                "session": session, "window": window, "pane": pane, "pid": int(pid),
                "count": int(count), "cwd": cwd, "links": int(links),
                "session_name": name, "label": label, "renaming": (auto, allow),
            })
        return panes

    def native_result(self):
        rows = self.command(line("display-message", "-p", "#{" + self.gate + "}"))
        if len(rows) != 1:
            raise Unavailable("tmux_operation_result_unconfirmed")
        return rows[0]

    def created_identity(self, native_result):
        match = re.fullmatch(r"created:(\$\d+):(@\d+):(%\d+):(\d+)", native_result)
        if not match:
            return None
        session, window, pane_id, pid = match.groups()
        if session != self.data["destination"]["session"] or int(pid) <= 1:
            raise Unavailable("tmux_creation_receipt_mismatch")
        return {"session": session, "window": window, "pane": pane_id,
                "pid": int(pid), "cwd": self.data["cwd"]}

    def owned(self, identity):
        candidates = self.inventory(identity["window"])
        if not candidates:
            return None
        pane = candidates[0]
        if (len(candidates) != 1
                or any(pane[key] != identity[key] for key in ("session", "pane", "pid"))
                or pane["count"] != 1 or pane["links"] != 1):
            raise Unavailable("tmux_context_ambiguous")
        return pane

    def endpoint(self, pane):
        destination = self.data["destination"]
        return {
            **destination,
            "window": pane["window"],
            "pane": pane["pane"],
            "pid": pane["pid"],
            "cwd": pane["cwd"],
            # The ordinary backend accepts a stable @window target. Its
            # session-qualified lookup uses a session name, not a $session ID.
            "target": pane["window"],
        }

    def first_process_matches(self, endpoint):
        return (
            endpoint["cwd"] == self.data["cwd"]
            and load(self.directory / "native-first-process.json") == {
                "operation": self.operation,
                **{key: endpoint[key] for key in ("session", "pane", "pid", "cwd", "socket")},
            }
        )

    def change_exact_pane(self, endpoint, commands, *conditions):
        identity = ":".join(str(endpoint[key]) for key in ("session", "window", "pane", "pid"))
        safe = both(compare(NATIVE_ID, identity), compare("#{window_panes}", "1"),
                    compare("#{window_linked_sessions}", "1"), *conditions)
        self.command("if-shell -F -t " + quote(endpoint["pane"]) + " " + quote(safe)
                     + " { " + " ; ".join(commands) + " }")

    def finish(self, state, reason, **fields):
        result = self.reply(state, reason, **fields)
        if self.data is None:
            self.data = {"schema": 1, "operation": self.operation}
        self.write(result=result)
        return result

    def prepare(self, destination, cwd, argv):
        if self.data:
            result = self.data.get("result")
            if result and result["state"] in ("negative", "drained", "unsupported"):
                return result
            if (destination, str(cwd), argv) != (
                    self.data["destination"], self.data["cwd"], self.data["argv"]):
                raise ValueError("operation cannot change destination or command")
            return self.observe()
        validation(destination)
        self.data = {"schema": 1, "operation": self.operation, "destination": destination,
                     "cwd": str(cwd), "argv": argv, "may_send": False}
        self.write()
        try:
            without_hooks(destination["socket"], destination["session"])
        except Unavailable as error:
            if str(error) in ("tmux_hooks_configured", "tmux_session_gone"):
                return self.finish("unsupported", str(error))
            raise
        # A lost response here cannot have issued a creation. This command
        # only arms an operation whose ID can never be reused.
        self.command(line("set-option", "-so", self.gate, "armed"))
        # Persist possible send before handing off a single create. A retry
        # only observes, including a crash between this write and the send.
        self.write(may_send=True)
        create = line(
            "new-window", "-d", "-t", destination["session"] + ":", "-n", self.label,
            "-c", cwd, sys.executable, "-I", Path(__file__).resolve(),
            "_bootstrap", self.directory, self.operation,
        )
        session = destination["session"]
        self.command(conditional(both(compare("#{" + self.gate + "}", "armed"),
                                      compare("#{session_grouped}", "0")), [
            line("set-option", "-s", self.gate, "creating"),
            create,
            line("set-option", "-sF", "-t", session + ":=" + self.label, self.gate, "created:" + NATIVE_ID),
        ]))
        return self.observe()

    def observe(self):
        result = self.data.get("result")
        if result and result["state"] != "prepared":
            return result
        if self.data.get("retiring"):
            return self.reply("pending", "tmux_retirement_pending")
        destination = self.data["destination"]
        without_hooks(destination["socket"], destination["session"])
        identity = self.created_identity(self.native_result())
        pane = self.owned(identity) if identity else None
        if pane is None:
            return self.reply("pending", "tmux_creation_or_first_process_unconfirmed")
        endpoint = self.endpoint(pane)
        if not self.first_process_matches(endpoint):
            return self.reply("pending", "tmux_first_process_mismatch")
        return self.finish("prepared", "tmux_first_process_verified", endpoint=endpoint)

    def retire(self):
        if self.data is None:
            return self.finish("negative", "native_operation_not_submitted")
        result = self.data.get("result")
        if result and result["state"] in ("negative", "drained", "handed_off", "unsupported"):
            return result
        if not self.data["may_send"]:
            return self.finish("negative", "tmux_create_not_sent")
        destination = self.data["destination"]
        self.write(retiring=True)
        without_hooks(destination["socket"], destination["session"], allow_gone=True)
        self.attach_to_home = False
        # The adapter cannot receive a negative until the backend has closed
        # the gate. An older command queues its create only while armed.
        self.command(conditional(compare("#{" + self.gate + "}", "armed"), [
            line("set-option", "-s", self.gate, "negative"),
        ]))
        state = self.native_result()
        if state == "negative":
            result = self.finish("negative", "tmux_gate_closed_before_create")
            self.forget_gate()
            return result
        identity = self.created_identity(state)
        pane = self.owned(identity) if identity else None
        retired = self.data.get("retired")
        if retired is None and result and result["state"] == "prepared":
            retired = result["endpoint"]
        if retired is None and identity:
            retired = self.endpoint(identity)
        if pane:
            endpoint = self.endpoint(pane)
            if not self.first_process_matches(endpoint):
                return self.reply("pending", "tmux_first_process_mismatch")
            if retired and retired != endpoint:
                raise Unavailable("tmux_context_changed_before_drain")
            self.write(retired=endpoint)
            window_target = f"{endpoint['session']}:{endpoint['window']}"
            self.change_exact_pane(endpoint, [line("kill-window", "-t", window_target)])
            retired = endpoint
        if not retired or not self.first_process_matches(retired):
            return self.reply("pending", "tmux_context_drain_unconfirmed")
        if self.inventory(retired["window"]):
            return self.reply("pending", "tmux_window_retirement_unconfirmed")
        deadline = time.monotonic() + 0.5
        while time.monotonic() < deadline:
            try:
                os.kill(retired["pid"], 0)
            except ProcessLookupError:
                result = self.finish("drained", "tmux_window_and_bootstrap_drained", endpoint=retired)
                self.forget_gate()
                return result
            time.sleep(0.025)
        return self.reply("pending", "tmux_bootstrap_exit_unconfirmed")

    def forget_gate(self):
        # A durable terminal receipt precedes reclamation of the native token.
        # An old create can proceed only while the token is armed.
        try:
            self.command(line("set-option", "-su", self.gate))
        except Unavailable:
            pass

    def handoff(self, label=None):
        previous = self.data.get("handoff_label")
        if label is not None and not re.fullmatch(r"fm-[A-Za-z0-9._-]+", label):
            raise ValueError("expected an exact fm-<id> window label")
        if previous and label and previous != label:
            raise ValueError("operation cannot change its handoff label")
        label = label or previous
        result = self.observe()
        if result["state"] != "prepared":
            if label and result["state"] == "handed_off" and not previous:
                raise ValueError("operation already handed off without a label")
            return result
        endpoint = result["endpoint"]
        if label:
            self.write(handoff_label=label)
            target = f"{endpoint['session']}:{endpoint['window']}"
            # Compare within the exact pane's session, in the same native
            # queue as rename. Two operations cannot claim the same label.
            taken = "#{m:*|" + label + "|*,#{W:|#{window_name}|}}"
            self.change_exact_pane(endpoint, [
                line("set-window-option", "-t", target, "automatic-rename", "off"),
                line("set-window-option", "-t", target, "allow-rename", "off"),
                line("rename-window", "-t", target, label),
            ], compare("#{window_name}", self.label), compare(taken, "0"))
            pane = self.owned(endpoint)
            if not pane or pane["label"] != label or pane["renaming"] != ("0", "0"):
                return self.reply("pending", "tmux_handoff_label_unconfirmed")
            named = self.command(line("list-windows", "-t", endpoint["session"], "-F",
                                      "#{window_name}\t#{window_id}"))
            matches = [row for row in named if row.startswith(label + "\t")]
            if matches != [label + "\t" + endpoint["window"]]:
                return self.reply("pending", "tmux_handoff_label_ambiguous")
            endpoint = {
                **endpoint, "session_name": pane["session_name"], "label": label,
                "named_target": f"{pane['session_name']}:{label}",
            }
        # Same native pane and owning session. The bootstrap observes this
        # durable receipt; it gains no worker permit from the handoff alone.
        result = self.finish("handed_off", "tmux_owning_session_retained", endpoint=endpoint)
        self.forget_gate()
        return result


def bootstrap(directory, operation):
    """The initial tmux pane process. It starts no child before the handoff."""
    data = load(directory / "native.json")
    if data is None or data["operation"] != operation or not data["may_send"]:
        return 1
    destination = data["destination"]
    socket, _, session = os.environ.get("TMUX", ",,").rsplit(",", 2)
    pane = os.environ.get("TMUX_PANE", "")
    cwd = str(Path.cwd())
    if (socket, "$" + session, cwd) != (destination["socket"], destination["session"], data["cwd"]):
        return 1
    save(directory / "native-first-process.json", {
        "operation": operation, "pid": os.getpid(), "socket": socket,
        "session": "$" + session, "pane": pane, "cwd": cwd,
    })
    while True:
        data = load(directory / "native.json")
        if data is None or data["operation"] != operation:
            return 1
        result = data.get("result", {})
        if not data.get("retiring") and result.get("state") == "handed_off":
            if (result["endpoint"]["pid"], result["endpoint"]["pane"]) != (os.getpid(), pane):
                return 1
            argv = data["argv"]
            os.execv(argv[0], argv)
        time.sleep(0.1)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="action", required=True)
    check = sub.add_parser("preflight")
    check.add_argument("--route", choices=["tmux", "herdr-flat", "herdr-projected"], required=True)
    check.add_argument("--socket")
    check.add_argument("--session")
    check.add_argument("--herdr-version")
    for action in ("prepare", "observe", "retire", "handoff"):
        command = sub.add_parser(action)
        command.add_argument("--op-dir", required=True)
        command.add_argument("--operation", required=True)
        if action == "prepare":
            command.add_argument("--destination", required=True)
            command.add_argument("--cwd", required=True)
            command.add_argument("argv", nargs=argparse.REMAINDER)
        elif action == "handoff":
            command.add_argument("--label")
    args = parser.parse_args()
    if args.action == "preflight":
        print(json.dumps(preflight(args)))
        return 0
    operation = args.operation
    try:
        if uuid.UUID(operation).version != 4 or str(uuid.UUID(operation)) != operation:
            raise ValueError("expected a canonical UUIDv4 operation")
        directory = canonical_private(args.op_dir)
        with (directory / "native.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            native = Operation(directory, operation)
            if args.action == "prepare":
                argv = args.argv[1:] if args.argv[:1] == ["--"] else args.argv
                cwd = canonical_private(args.cwd)
                if not argv or not os.path.isabs(argv[0]) or "#{" in str(cwd):
                    raise ValueError("expected explicit absolute argv and literal cwd")
                result = native.prepare(json.loads(args.destination), cwd, argv)
            elif not native.data and args.action != "retire":
                result = native.reply("pending", "native_operation_not_submitted")
            elif args.action == "handoff":
                result = native.handoff(args.label)
            else:
                result = getattr(native, args.action)()
    except Unavailable as error:
        result = response("pending", str(error), operation)
    except (OSError, ValueError) as error:
        result = response("pending", "native_operation_input_or_journal_error", operation)
        print(str(error), file=sys.stderr)
    print(json.dumps(result))
    return 0


if __name__ == "__main__":
    if len(sys.argv) == 4 and sys.argv[1] == "_bootstrap":
        sys.exit(bootstrap(Path(sys.argv[2]), sys.argv[3]))
    sys.exit(main())
