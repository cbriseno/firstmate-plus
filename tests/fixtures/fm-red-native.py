"""Fault injection at the real tmux control client and isolated backend probes."""

from contextlib import contextmanager
import importlib.util
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import time
from unittest.mock import patch
import uuid


def wait_for(probe, explanation):
    end = time.monotonic() + 12
    while time.monotonic() < end:
        value = probe()
        if value:
            return value
        time.sleep(0.025)
    raise AssertionError(explanation)


def shell(*argv):
    return subprocess.check_output(argv, text=True).rstrip("\n")


def tmux(*argv):
    return shell("tmux", "-L", "red-native", *argv)


def native(action, *argv):
    return json.loads(shell(sys.executable, "-B", str(ADAPTER), action, *map(str, argv)))


def herdr_check(helper, session):
    def herdr(*arguments):
        return json.loads(shell(helper, "run", session, *arguments))

    status = herdr("status", "--json")
    version = status["server"]["version"]
    before = herdr("workspace", "list")["result"]["workspaces"]
    for route in ("herdr-flat", "herdr-projected"):
        result = native("preflight", "--route", route, "--herdr-version", version)
        assert result["state"] == "unsupported", result
        assert result["version"] == version and "destination" not in result, result
        assert not result["first_process"] and not result["terminality"], result
        assert herdr("workspace", "list")["result"]["workspaces"] == before, route
        print(f"ok - {route} {version} conserva el inventario y el impedimento de preflight")


def start_homes():
    tmux("-f", "/dev/null", "new-session", "-d", "-s", "home", "-n", "primary", "/bin/sleep", "180")
    tmux("new-session", "-d", "-s", "sibling", "-n", "control", "/bin/sleep", "180")
    return tmux("display-message", "-pt", "home", "#{socket_path}\t#{session_id}").split("\t")


def home_context():
    fmt = "#{session_id} #{window_id} #{pane_id} #{pane_pid} #{window_name}"
    return tuple(tmux("display-message", "-pt", name, fmt) for name in ("home", "sibling"))


def inventory():
    return tmux("list-windows", "-aF", "#{session_id}:#{window_id}:#{window_name}").splitlines()


def preflight(socket, session):
    return native("preflight", "--route", "tmux", "--socket", socket, "--session", session)


class Attempt:
    def __init__(self, destination):
        self.id = str(uuid.uuid4())
        self.directory = HOME / self.id
        self.directory.mkdir(mode=0o700)
        self.cwd = self.directory / 'cwd privé "direct" $literal'
        self.cwd.mkdir(mode=0o700)
        self.destination = destination
        self.argv = [sys.executable, "-I", __file__, "--initializer", str(self.directory)]
        self.args = ("--op-dir", self.directory, "--operation", self.id)
        self.channel = f"native-gate-{self.id}"
        self.queued = f"@fm_test_queued_{uuid.UUID(self.id).hex}"
        self.proc = None

    def call(self, action, *extra):
        if action == "prepare":
            return native(action, *self.args, "--destination", json.dumps(self.destination),
                          "--cwd", self.cwd, "--", *self.argv)
        return native(action, *self.args, *extra)

    def wait_state(self, action, expected):
        last = None

        def probe():
            nonlocal last
            last = self.call(action)
            assert last["state"] in ("pending", expected), last
            return last if last["state"] == expected else None
        try:
            return wait_for(probe, f"{action}: {expected} for {self.id}")
        except AssertionError as error:
            raise AssertionError(f"{error}; last response: {last}") from error

    def lose_create_response(self):
        real_control = adapter.control

        def inject(destination, commands, **kwargs):
            if not any('"new-window"' in command for command in commands):
                return real_control(destination, commands, **kwargs)
            args, batch = adapter.control_request(destination, commands, "injected-marker", True)
            self.proc = subprocess.Popen(
                args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            )
            adapter.receive(self.proc.stdout.fileno(), session=destination["session"])
            # Keep the attached client and its native queue but lose every
            # outcome after the exact target was verified.
            self.proc.stdin.write(
                (adapter.line("set-option", "-s", self.queued, "yes") + "\n"
                 + adapter.line("wait-for", self.channel) + "\n"
                 + batch
                 + adapter.line("set-option", "-s", self.queued, "done") + "\n").encode()
            )
            self.proc.stdin.flush()
            wait_for(lambda: tmux("show-options", "-sqv", self.queued) == "yes",
                     "tmux did not queue the retained create")
            raise adapter.Unavailable("injected_lost_response")

        instance = adapter.Operation(self.directory, self.id)
        with patch.object(adapter, "control", side_effect=inject):
            try:
                instance.prepare(self.destination, self.cwd, self.argv)
            except adapter.Unavailable as error:
                assert str(error) == "injected_lost_response", error
            else:
                raise AssertionError("fault injection never reached the native create")
        assert self.call("observe")["state"] == "pending"

    def release(self):
        tmux("wait-for", "-S", self.channel)
        wait_for(lambda: tmux("show-options", "-sqv", self.queued) == "done",
                 "tmux did not finish the retained queue")
        self.close()

    def close(self):
        if self.proc is None:
            return
        if self.proc.poll() is None:
            self.proc.terminate()
        self.proc.wait(timeout=4)
        try:
            self.proc.stdin.close()
        except BrokenPipeError:
            pass
        self.proc.stdout.close()
        self.proc = None


@contextmanager
def attempts(destination, count=1):
    group = [Attempt(destination) for _ in range(count)]
    try:
        yield group
    finally:
        for attempt in group:
            attempt.close()


def transport_cases(destination):
    untouched = inventory()
    for outcomes in (("negative", "negative"), ("drained", "drained"), ("negative", "drained")):
        with attempts(destination, 2) as pair:
            for attempt in pair:
                attempt.lose_create_response()
                assert attempt.call("prepare")["state"] == "pending", "prepare replayed a possible send"
            assert inventory() == untouched, "both attempts must initially have an empty inventory"
            for attempt, expected in zip(pair, outcomes):
                if expected == "drained":
                    attempt.release()
                    attempt.wait_state("observe", "prepared")
                terminal = attempt.wait_state("retire", expected)
                assert terminal == attempt.call("retire") == attempt.call("prepare"), terminal
                assert terminal["operation"] == attempt.id
                if expected == "negative":
                    attempt.release()  # The same old native queue now reaches the closed gate.
                assert inventory() == untouched, inventory()
            print("ok - dos respuestas perdidas desde inventario vacío", *outcomes)


def first_process_and_handoff(destination, sentinel):
    context = home_context()
    with attempts(destination) as (attempt,):
        result = attempt.call("prepare")
        assert result["state"] in ("pending", "prepared"), result
        prepared = attempt.wait_state("observe", "prepared")
        endpoint = prepared["endpoint"]
        assert endpoint["cwd"] == str(attempt.cwd), endpoint
        assert endpoint["target"] == endpoint["window"] and endpoint["session"] == destination["session"], endpoint
        assert not sentinel.exists(), "default shell hook ran before the explicit bootstrap"
        assert home_context() == context, "preparation changed the home or sibling's active window"
        assert not (attempt.directory / "initializer").exists()

        label = "fm-named-handoff"
        conflicting = tmux("new-window", "-dPt", destination["session"] + ":", "-F",
                           "#{window_id}", "-n", label, "/bin/sleep", "180")
        assert attempt.call("handoff", "--label", label)["state"] == "pending"
        assert tmux("display-message", "-pt", f"home:{label}", "#{window_id}") == conflicting
        assert not (attempt.directory / "initializer").exists()
        tmux("kill-window", "-t", conflicting)

        real_control = adapter.control

        def lose_rename_reply(dest, commands, **kwargs):
            response = real_control(dest, commands, **kwargs)
            if any('"rename-window"' in command for command in commands):
                raise adapter.Unavailable("injected_lost_rename_reply")
            return response

        with patch.object(adapter, "control", side_effect=lose_rename_reply):
            try:
                adapter.Operation(attempt.directory, attempt.id).handoff(label)
            except adapter.Unavailable as error:
                assert str(error) == "injected_lost_rename_reply", error
            else:
                raise AssertionError("rename loss injection was not exercised")
        named_target = f"home:{label}"
        assert tmux("display-message", "-pt", named_target, "#{window_id}") == endpoint["window"]
        assert not (attempt.directory / "initializer").exists()

        handoff = attempt.call("handoff", "--label", label)
        assert handoff["state"] == "handed_off", handoff
        assert handoff["endpoint"] == {**endpoint, "session_name": "home", "label": label,
                                       "named_target": named_target}, handoff
        meta = attempt.directory / "task.meta"
        meta.write_text(f"window={named_target}\nworktree={attempt.cwd}\nproject={HOME}\n")
        shell("bash", "-c", '. "$1"; fm_backend_validate_task_endpoint "$2" "$3"',
              "bash", str(ROOT / "bin/fm-backend.sh"), str(meta), "named-handoff")
        data = wait_for(lambda: adapter.load(attempt.directory / "initializer"), "initializer never took over")
        assert data == {"pid": endpoint["pid"], "pane": endpoint["pane"],
                        "cwd": endpoint["cwd"], "context": "from-home"}, data
        assert not (attempt.directory / "started").exists(), "handoff started a worker without its permit"
        (attempt.directory / "permit").touch()
        wait_for(lambda: (attempt.directory / "started").exists(), "initializer did not read its permit")
        assert attempt.call("handoff") == handoff
        assert not sentinel.exists() and home_context() == context


def tmux_check():
    if not shutil.which("tmux"):
        print("skip: tmux no disponible")
        return
    socket, session = start_homes()
    version = tmux("display-message", "-p", "#{version}")
    result = preflight(socket, session)
    if version not in adapter.CERTIFIED_TMUX:
        assert result["state"] == "unsupported", result
        assert result["reason"] == "tmux_version_unverified", result
        print(f"ok - tmux {version} impedido antes de crear")
        return
    assert result["state"] == "ready", result
    destination = result["destination"]
    assert preflight(socket, "home")["state"] == "unsupported"

    # tmux's default executable itself is the sentinel. If the adapter
    # creates a default shell first, it writes before any user startup code.
    sentinel = HOME / "hook-fired"
    shell_hook = HOME / "sentinel-shell"
    shell_hook.write_text("#!/bin/sh\nprintf ran > " + shlex.quote(str(sentinel)) + "\n")
    shell_hook.chmod(0o700)
    tmux("set-option", "-t", session, "default-shell", str(shell_hook))
    tmux("set-environment", "-t", session, "FM_RED_TEST_CONTEXT", "from-home")

    transport_cases(destination)
    first_process_and_handoff(destination, sentinel)
    print("ok - primer proceso directo y traspaso con nombre, colisión y respuesta de rename perdida")

    with attempts(destination) as (attempt,):
        assert attempt.call("retire")["state"] == "negative"
        assert attempt.call("prepare") == attempt.call("retire"), "late prepare ran after no-send receipt"
    with attempts(destination) as (attempt,):
        attempt.call("prepare")
        exact = attempt.wait_state("observe", "prepared")["endpoint"]
        tmux("kill-window", "-t", exact["target"])
        assert attempt.call("handoff")["state"] == "pending", "stale prepared endpoint handed off"
        assert attempt.wait_state("retire", "drained")["endpoint"] == exact
    print("ok - cancelación antes del envío y desaparición de endpoint sellado")

    tmux("set-hook", "-t", session, "after-new-window[7]",
         "run-shell " + shlex.quote("touch " + shlex.quote(str(sentinel))))
    native_hook = preflight(socket, session)
    assert native_hook["state"] == "unsupported" and native_hook["reason"] == "tmux_hooks_configured", native_hook
    with attempts(destination) as (attempt,):
        assert attempt.call("prepare")["state"] == "unsupported"
    assert not sentinel.exists()
    tmux("set-hook", "-ut", session, "after-new-window[7]")
    print("ok - preflight conserva el impedimento ante hook nativo configurado")

    with attempts(destination) as (attempt,):
        attempt.lose_create_response()
        tmux("kill-session", "-t", session)
        tmux("new-session", "-d", "-s", "home", "/bin/sleep", "180")
        replacement = tmux("display-message", "-pt", "home", "#{session_id}")
        assert replacement != session
        assert attempt.wait_state("retire", "negative")["state"] == "negative"
        assert not any(attempt.id in window for window in inventory())
    print("ok - el retiro exacto sobrevive al reemplazo de hogar en la misma época")

    destination = preflight(socket, replacement)["destination"]
    with attempts(destination) as (attempt,):
        attempt.lose_create_response()
        tmux("kill-server")
        # tmux can leave its filesystem socket behind. The bound transport
        # itself must exit before trying to start the replacement.
        wait_for(lambda: attempt.proc.poll() is not None, "the original tmux control client did not close")
        new_socket, new_session = start_homes()
        assert new_socket == socket
        # Recreate the exact session ID in the replacement server.
        if replacement != new_session:
            tmux("new-session", "-d", "-s", "third", "/bin/sleep", "180")
            new_session = tmux("display-message", "-pt", "third", "#{session_id}")
        assert replacement == new_session
        try:
            attempt.proc.stdin.write(b"display-message -p late\n")
            attempt.proc.stdin.flush()
        except BrokenPipeError:
            pass
        else:
            raise AssertionError("the old control connection accepted a delayed write")
        assert attempt.call("retire")["state"] == "pending"
        assert not any(attempt.id in window for window in inventory())
    print("ok - nueva época con socket e ID repetidos conserva el cargo y evita entrega vieja")


if __name__ == "__main__":
    if sys.argv[1] == "--initializer":
        operation_dir = Path(sys.argv[2])
        data = {"pid": os.getpid(), "pane": os.environ["TMUX_PANE"],
                "cwd": os.getcwd(), "context": os.environ["FM_RED_TEST_CONTEXT"]}
        temp = operation_dir / "initializer.tmp"
        temp.write_text(json.dumps(data))
        temp.rename(operation_dir / "initializer")
        wait_for(lambda: (operation_dir / "permit").exists(), "fixture permit absent")
        (operation_dir / "started").touch()
        raise SystemExit(0)
    ROOT, HOME = map(Path, sys.argv[1:3])
    ADAPTER = ROOT / "bin/fm-red-native.py"
    spec = importlib.util.spec_from_file_location("adapter", ADAPTER)
    adapter = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(adapter)
    if len(sys.argv) > 3:
        herdr_check(*sys.argv[3:])
    else:
        for route in ("herdr-flat", "herdr-projected"):
            result = native("preflight", "--route", route)
            assert result["state"] == "unsupported" and "destination" not in result, result
        tmux_check()
