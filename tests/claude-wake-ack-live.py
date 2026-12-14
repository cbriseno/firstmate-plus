"""Run the installed Claude TUI and Firstmate ownership hooks against loopback."""

from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import threading
import time


class Provider(BaseHTTPRequestHandler):
    def log_message(self, *_args):
        pass

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path.startswith("/v1/messages/count_tokens"):
            self.reply({"input_tokens": 30})
            return
        tool = None
        if self.server.expected in json.dumps(request["messages"], ensure_ascii=False):
            shell = next((entry["name"] for entry in request.get("tools", [])
                          if entry["name"].lower() == "bash"), None)
            if self.server.background_command and shell and not self.server.tool_sent:
                self.server.tool_sent = True
                tool = dict(type="tool_use", name=shell, id="toolu_lab_shell",
                            input=dict(command=self.server.background_command, run_in_background=True,
                                       description="Firstmate task-view fixture"))
            continue_turn = self.server.continue_turn
            self.server.received.set()
            continue_turn.wait(timeout=35)
        message = dict(id="msg_lab", type="message", role="assistant", model=request["model"],
                       content=[tool or dict(type="text", text="RECIBIDO-LAB")],
                       stop_reason="tool_use" if tool else "end_turn",
                       stop_sequence=None, usage=dict(input_tokens=30, output_tokens=4))
        if not request.get("stream"):
            self.reply(message)
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        self.event("message_start", message=dict(message, content=[], stop_reason=None))
        if tool:
            self.event("content_block_start", index=0, content_block=dict(tool, input={}))
            self.event("content_block_delta", index=0,
                       delta=dict(type="input_json_delta", partial_json=json.dumps(tool["input"])))
        else:
            self.event("content_block_start", index=0, content_block=dict(type="text", text=""))
            self.event("content_block_delta", index=0, delta=dict(type="text_delta", text="RECIBIDO-LAB"))
        self.event("content_block_stop", index=0)
        self.event("message_delta", delta=dict(stop_reason=message["stop_reason"], stop_sequence=None),
                   usage=dict(output_tokens=4))
        self.event("message_stop")

    def reply(self, result):
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(json.dumps(result).encode())

    def event(self, name, **data):
        self.wfile.write(f"event: {name}\ndata: {json.dumps(dict(type=name, **data))}\n\n".encode())


ARM = """#!/usr/bin/env bash
set -eu
state="$FM_HOME/state"
if [ "${1:-}" = --stop ]; then
  # The host's ordinary park boundary stops the real watcher and leaves
  # downtime to reconcile. The controlled arm leaves the same marker.
  printf 'pending:downtime:lab-%s\n' "$$" > "$state/.watcher-down"
  exit 0
fi
printf 'watcher: started pid=%s (lab)\n' "$$"
if [ -n "${FM_WATCH_PREDECESSOR_ARM_PID:-}" ]; then exit 0; fi
touch "$state/.last-watcher-beat" "$state/lab-armed"
while [ ! -e "$state/lab-release" ]; do
  if [ -e "$state/lab-chained" ] && [ -s "$state/.wake-queue" ]; then break; fi
  sleep 0.1
done
rm -f -- "$state/lab-release"
printf 'pending:downtime:lab-%s\n' "$$" > "$state/.watcher-down"
printf 'check: lab-firstmate-wake\n'
"""

TIMEOUT = """#!/usr/bin/env bash
set -u
state="$FM_HOME/state"
if [ -e "$state/lab-timeout-attempt" ]; then
  exec "$CLAUDE_PROJECT_DIR/bin/fm-claude-stop-autoarm.sh"
fi
rc=0
"$CLAUDE_PROJECT_DIR/bin/fm-claude-stop-autoarm.sh" 2>"$state/lab-stderr" || rc=$?
cat "$state/lab-stderr" >&2
if [ "$rc" -eq 2 ]; then
  touch "$state/lab-timeout-attempt"
  sleep 240 & sleep_pid=$!
  # AsyncRewake owns this whole group. Also clean the exact child in the
  # signal handler for clients that deliver TERM only to the wrapper.
  trap 'kill "$sleep_pid" 2>/dev/null || :; touch "$state/lab-timeout-terminated"; exit 143' TERM
  wait "$sleep_pid"
fi
exit "$rc"
"""


def read_json_lines(path):
    with path.open("rb") as stream:
        return [json.loads(line) for line in stream if line.endswith(b"\n")]


def message_text(event):
    content = event.get("message", {}).get("content", "")
    if isinstance(content, str):
        return content
    return "".join(block.get("text", "") for block in content)


class Lab:
    def __init__(self, root, folder, provider, host, timeout):
        self.folder = folder
        self.project = folder / "project"
        self.provider = provider
        self.config = folder / "client"
        self.state = self.project / "state"
        self.helper = root / "bin/fm-lab-home.sh"
        self.socket_dir = ""
        self.host = host
        self.timeout = timeout
        self.root = root
        self.env = {
            "PATH": os.environ["PATH"],
            "HOME": str(folder / "os-home"),
            "USER": os.environ.get("USER", "lab"),
            "SHELL": "/bin/bash",
            "TERM": "xterm-256color",
            "CLAUDE_CONFIG_DIR": str(self.config),
            "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
            "DISABLE_AUTOUPDATER": "1",
            "ANTHROPIC_BASE_URL": f"http://127.0.0.1:{provider.server_port}",
            "ANTHROPIC_AUTH_TOKEN": "lab-token",
            "ANTHROPIC_DEFAULT_SONNET_MODEL": "claude-sonnet-4-6",
            "FM_HOME": str(self.project),
            "FM_ROOT_OVERRIDE": str(self.project),
            "FM_CLAUDE_AUTOARM_ATTEMPTS": "1",
            "FM_CLAUDE_AUTOARM_SYNC_WAIT_MS": "6000",
            "FM_DIAGNOSTICS_HOME": str(folder / "diagnostics"),
        }

    def setup(self):
        subprocess.run([self.helper, "create", self.project], check=True, capture_output=True)
        self.socket_dir = subprocess.check_output(
            [self.helper, "tmux-dir", self.project], text=True
        ).strip()
        self.env["TMUX_TMPDIR"] = self.socket_dir
        self.config.mkdir()
        Path(self.env["HOME"]).mkdir()
        (self.config / ".claude.json").write_text('{"hasCompletedOnboarding":true,"installMethod":"native"}')
        project_settings = self.project / ".claude"
        project_settings.mkdir()
        hooks = json.loads((self.root / ".claude/settings.json").read_text())["hooks"]["Stop"][0]["hooks"]
        hooks = [hook for hook in hooks if "autoarm" in hook["command"] or "turnend-guard" in hook["command"]]
        if self.timeout:
            autoarm = next(hook for hook in hooks if hook.get("asyncRewake"))
            autoarm.update(command='exec "$CLAUDE_PROJECT_DIR"/lab-timeout.sh', timeout=120)
            self.executable("lab-timeout.sh", TIMEOUT)
        # Use the production session-lock entry point without pulling in the
        # unrelated startup sweep and service integrations in this fixture.
        start = {"hooks": [{"type": "command", "command": 'exec "$CLAUDE_PROJECT_DIR"/bin/fm-lock.sh'}]}
        (project_settings / "settings.json").write_text(json.dumps(
            {"hooks": {"SessionStart": [start], "Stop": [{"hooks": hooks}]}}
        ))
        shutil.copytree(self.root / "bin", self.project / "bin", symlinks=True)
        self.executable("bin/fm-watch-arm.sh", ARM)
        (self.project / "AGENTS.md").write_text("This is a disposable Firstmate test home.\n")
        self.git("init", "-q")
        (self.state / "lab-task.meta").write_text("project=lab\n")
        if not self.host:
            (self.project / "config/supervision-host-off").touch()
        else:
            self.host_clock = self.state / "lab-host-clock"
            self.host_clock.write_text("0\n")
            self.env.update(FM_TEST_SEAM="1", FM_TEST_SUPERVISION_HOST_CLOCK=str(self.host_clock),
                            FM_SUPERVISION_HOST_PARK_SECONDS="120", FM_POLL="1")
        (self.folder / "tmux.conf").write_text("set -g remain-on-exit on\n")

    def close(self):
        if self.socket_dir:
            self.tmux("kill-server", check=False)
            subprocess.run([self.helper, "teardown", self.project], check=True)
            self.socket_dir = ""

    def executable(self, name, text):
        path = self.project / name
        path.write_text(text)
        path.chmod(0o755)

    def git(self, *args):
        subprocess.run(["git", "-C", self.project, *args], env=self.env, check=True, capture_output=True)

    def tmux(self, *args, check=True, input_text=None):
        return subprocess.run(
            ["tmux", "-L", "claude-wake-receipt", *args], env=self.env, input=input_text,
            text=True, capture_output=True, check=check,
        ).stdout

    def start(self, session="main", tools="", allowed_shell=False):
        args = [
            shutil.which("claude"), "--setting-sources", "project", "--strict-mcp-config",
        ]
        if allowed_shell:
            args += ["--permission-mode", "dontAsk", "--allowedTools", "Bash"]
        else:
            args += ["--dangerously-skip-permissions"]
        if tools is not None:
            args += ["--tools", tools]
        command = shlex.join(args + ["--", "Reply RECIBIDO-LAB"])
        self.tmux("-f", str(self.folder / "tmux.conf"), "new-session", "-d", "-s", session,
                  "-x", "120", "-y", "32", "-c", str(self.project), command)

    def pane(self, session="main"):
        pane = self.tmux("capture-pane", "-p", "-t", session, check=False)
        if "❯ No, exit" in pane:
            self.tmux("send-keys", "-t", session, "Down", "Enter")
        if "❯ No, disable external imports" in pane:
            self.tmux("send-keys", "-t", session, "Enter")
        return pane

    def wait(self, condition, explanation, session="main", seconds=90):
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            if condition():
                return
            self.pane(session)
            time.sleep(0.15)
        evidence = []
        for path in [self.state / ".claude-autoarm-epoch", self.state / ".supervision-host.log",
                     *self.state.glob(".claude-autoarm-output.*"),
                     *self.state.glob(".supervision-host-arm.*")]:
            if path.is_file():
                evidence.append(f"{path.name}\n{path.read_text()[-1200:]}")
        raise AssertionError("\n".join([explanation, *evidence, self.pane(session)]))

    def append(self, key, body, kind="check"):
        subprocess.run(
            ["bash", "-c", '. "$FM_HOME/bin/fm-wake-lib.sh"; body=$(cat); fm_wake_append "$1" "$2" "$body"',
             "_", kind, key], cwd=self.project, env=self.env, input=body, text=True, check=True,
        )

    def snapshot(self):
        result = subprocess.check_output(
            ["bash", "-c", '. "$FM_HOME/bin/fm-wake-lib.sh"; fm_wake_delivery_snapshot main'],
            cwd=self.project, env=self.env, text=True,
        )
        return [json.loads(line) for line in result.splitlines()]

    def queue(self):
        path = self.state / ".wake-queue"
        try:
            return path.read_bytes()
        except FileNotFoundError:
            return b""

    def transcript(self):
        session = (self.state / ".lock-session").read_text().strip()
        return session, next(self.config.glob(f"projects/*/{session}.jsonl"))

    def ledger(self):
        path = self.state / ".claude-autoarm-delivery"
        if path.exists():
            return json.loads(path.read_bytes().splitlines()[0])
        return {}

    def paste(self, text, session="main"):
        self.tmux("load-buffer", "-", input_text=text)
        self.tmux("paste-buffer", "-d", "-p", "-t", session)
        self.tmux("send-keys", "-t", session, "Enter")


@contextmanager
def loopback(expected):
    with ThreadingHTTPServer(("127.0.0.1", 0), Provider) as provider:
        provider.expected = expected
        provider.background_command = None
        provider.tool_sent = False
        provider.received = threading.Event()
        provider.continue_turn = threading.Event()
        thread = threading.Thread(target=provider.serve_forever)
        thread.start()
        try:
            yield provider
        finally:
            provider.continue_turn.set()
            provider.shutdown()
            thread.join()


def successful_delivery(lab):
    bodies = [f"AVISO-LAB-{i} cierre {i}" for i in range(1, 9)]
    bodies.append("á🙂" * 3000 + " FIN NOVENO")
    for i, body in enumerate(bodies):
        lab.append(f"lab-{max(i, 1)}", body)
    before = lab.queue()
    lab.start()
    lab.wait((lab.state / "lab-armed").exists, "Claude did not arm through Stop")
    drain = lab.project / "bin/fm-wake-drain.sh"
    old_view = subprocess.run([drain], cwd=lab.project, env=lab.env, capture_output=True)
    filtered = [line for line in old_view.stdout.splitlines() if line.startswith(b"WAKE_ACK_REQUIRED:")]
    assert not filtered and lab.queue() == before, "manual view claimed a native queue row"
    if lab.host:
        lab.host_clock.write_text("120\n")
    else:
        (lab.state / "lab-release").touch()
    lab.wait(lab.provider.received.is_set, "the installed Claude did not send the complete batch to inference")
    if lab.host:
        lab.host_clock.write_text("0\n")
    assert lab.queue() == before, "dispatch retired rows before the receiving Stop"
    lab.append("concurrent", "CONCURRENT-LAB")
    lab.provider.continue_turn.set()
    lab.wait(lambda: "event" in lab.ledger(), "no receipt through the receiving Stop")
    session, transcript = lab.transcript()
    event = next(e for e in read_json_lines(transcript) if e.get("uuid") == lab.ledger()["event"])
    text = message_text(event)
    assert event["promptSource"] == "system" and event["turnOrigin"] == "task_notification"
    assert event["sessionId"] == session and all(body in text for body in bodies)
    assert len(lab.queue().splitlines()) == 1 and b"CONCURRENT-LAB" in lab.queue()
    if lab.host:
        assert "\tboundary\tafter 120s" in (lab.state / ".supervision-host.log").read_text()
        assert "supervision-host: cycle boundary" in text
    print(f"ok - {len(bodies)} complete notices, host={lab.host}, receipt={event['uuid']}, "
          f"large_bytes={len(bodies[-1].encode())}, concurrent row retained", flush=True)


def fragmented_delivery(lab):
    status = lab.state / "lab-task.status"
    status.write_text("needs-decision [key=A]: first decision\n")
    body = "INICIO GRANDE " + "á🙂" * 40000 + " FIN GRANDE"
    lab.append(status.name, body, kind="signal")
    original, = lab.snapshot()
    assert "[key=A]" in original["body"] and "[key=B]" not in original["body"]
    before = lab.queue()
    lab.start()
    lab.wait((lab.state / "lab-armed").exists, "Claude did not park the large-notice fixture")
    chained = lab.state / "lab-chained"
    chained.touch()
    lab.wait(lab.provider.received.is_set, "the first part did not reach Claude")
    assert lab.queue() == before, "the first part retired the notice before its Stop"
    with status.open("a") as stream:
        stream.write("needs-decision [key=B]: second decision\n")
    lab.append(status.name, "SEGUNDO AVISO", kind="signal")
    current, later = lab.snapshot()
    assert current["row_sha256"] == original["row_sha256"] and "[key=B]" in current["body"]
    after_append = lab.queue()
    first_turn = lab.provider.continue_turn
    lab.provider.continue_turn = threading.Event()
    lab.provider.expected = "FIN GRANDE"
    lab.provider.received.clear()
    first_turn.set()
    lab.wait(lab.provider.received.is_set, "the final part did not reach Claude", seconds=300)
    assert lab.queue() == after_append, "an incomplete part retired a notice"
    chained.unlink()
    lab.provider.continue_turn.set()
    lab.wait(lambda: len(lab.queue().splitlines()) == 1 and lab.ledger().get("event"),
             "final part not confirmed or second notice retired")
    pending, = lab.snapshot()
    assert pending == later and "[key=B]" in pending["body"]
    session, transcript = lab.transcript()
    chunks = []
    for event in read_json_lines(transcript):
        if event.get("sessionId") != session or event.get("turnOrigin") != "task_notification":
            continue
        if "Firstmate notices (" not in message_text(event):
            continue
        frame = message_text(event).split("Firstmate notices (", 1)[1]
        chunks.append(frame.split("\n", 3)[3].rsplit("\n\nEnd of Firstmate notices", 1)[0])
    assert len(chunks) > 1 and "".join(chunks) == original["body"]
    print(f"ok - {len(chunks)} ordered parts of one {len(original['body'].encode())}-byte notice "
          f"despite a new decision, final Stop {lab.ledger()['event']} retired A only; B remains",
          flush=True)


def timeout_and_paste(lab):
    body = "AVISO-LAB-RETAINED"
    lab.append("retained", body)
    before = lab.queue()
    lab.start()
    lab.wait((lab.state / "lab-armed").exists, "Claude did not park the timeout fixture")
    (lab.state / "lab-release").touch()
    lab.wait((lab.state / "lab-timeout-attempt").exists, "no attempt before the Claude timeout")
    lab.wait((lab.state / "lab-timeout-terminated").exists,
             "Claude did not terminate its async hook", seconds=150)
    assert lab.queue() == before and "event" not in lab.ledger()
    session, transcript = lab.transcript()
    text = (lab.state / "lab-stderr").read_text()
    assert body in text and not any(body in message_text(e) for e in read_json_lines(transcript))
    lab.start("competitor")
    lab.wait(lambda: len(list(lab.config.glob("projects/*/*.jsonl"))) >= 2,
             "competing Claude did not open its own transcript", session="competitor")
    assert lab.transcript()[0] == session and lab.queue() == before
    lab.provider.continue_turn.set()
    (lab.state / "lab-armed").unlink()
    lab.paste(text)
    lab.wait(lab.provider.received.is_set, "terminal paste did not reach the real Claude turn")
    lab.wait(lambda: any(body in message_text(e) and e.get("turnOrigin") == "human"
                         for e in read_json_lines(transcript)), "pasted body had no human-origin event")
    lab.wait((lab.state / "lab-armed").exists, "receiving Stop after the paste did not run")
    assert lab.queue() == before and "event" not in lab.ledger()
    old_pid = (lab.state / ".lock").read_text().strip()
    lab.tmux("kill-session", "-t", "main")
    lab.wait(
        lambda: (subprocess.run(["ps", "-p", old_pid, "-o", "stat="], text=True, capture_output=True)
                 .stdout.strip()[:1] in ("", "Z")),
        "the cancelled client still owns a live PID", session="competitor",
    )
    assert lab.queue() == before
    (lab.state / "lab-armed").unlink()
    lab.paste("Continue with the normal Stop hook.", session="competitor")
    lab.wait(lambda: (lab.state / "lab-armed").exists() and lab.transcript()[0] != session,
             "the new session did not reclaim and park", session="competitor")
    assert lab.queue() == before and "event" not in lab.ledger()
    (lab.state / "lab-release").touch()
    lab.wait(lambda: not lab.queue() and "event" in lab.ledger(),
             "the replacement's authentic notification did not retire its row", session="competitor")
    print("ok - timeout, competing session, human paste and cancellation retained the row "
          "until the replacement's authentic Stop", flush=True)


def background_task_view(lab):
    release = lab.folder / "release-background"
    finished = lab.folder / "finished-background"
    lab.provider.background_command = (
        f"for i in $(seq 1 240); do if [ -e {shlex.quote(str(release))} ]; then "
        f"touch {shlex.quote(str(finished))}; exit; fi; sleep 1; done"
    )
    lab.provider.continue_turn.set()
    # Only this scenario drives the task viewer. Primary wake hooks would
    # interrupt its terminal interaction and are exercised in the other cases.
    (lab.project / ".claude/settings.json").write_text("{}")
    lab.start(tools="Bash", allowed_shell=True)
    lab.wait(lambda: "RECIBIDO-LAB" in lab.pane(), "Claude never reached its first response")
    lab.paste(lab.provider.expected)

    def can_focus_task():
        pane = lab.pane()
        return "1 shell · ↓ to manage" in pane and "esc to interrupt" not in pane

    lab.wait(can_focus_task, "Claude did not leave an idle composer with a native background shell")

    def dialog():
        result = subprocess.run(
            ["bash", "-c", '. "$1"; fm_composer_blocking_dialog "$(cat)"', "_",
             lab.root / "bin/fm-composer-lib.sh"],
            text=True, input=lab.pane(), capture_output=True, check=False,
        )
        assert result.returncode in (0, 1), result.stderr
        return result.stdout

    try:
        lab.tmux("send-keys", "-t", "main", "Down")
        lab.wait(lambda: dialog() == "Claude background-task focus", "task footer was not classified")
        lab.tmux("send-keys", "-t", "main", "Up")
        lab.wait(can_focus_task, "Up did not restore the composer")
        lab.tmux("send-keys", "-t", "main", "Down")
        lab.wait(lambda: dialog() == "Claude background-task focus", "task footer did not regain focus")
        lab.tmux("send-keys", "-t", "main", "Enter")
        lab.wait(lambda: dialog() == "Claude background-task details", "task details were not classified")
        lab.tmux("send-keys", "-t", "main", "Escape")
        lab.wait(lambda: can_focus_task() or dialog() == "Claude background-task focus",
                 "Escape did not leave the task details")
        if dialog() == "Claude background-task focus":
            lab.tmux("send-keys", "-t", "main", "Up")
        lab.wait(can_focus_task, "the task viewer did not return to the composer")
        relay_defers_on_exit_picker(lab)
    finally:
        release.touch()
    lab.wait(finished.exists, "the native background shell did not survive viewer navigation")
    print("ok - real Claude task details and task footer return to the composer without stopping the job", flush=True)


def relay_defers_on_exit_picker(lab):
    task = "picker-relay"
    lab.tmux("rename-window", "-t", "main", f"fm-{task}")
    socket = lab.tmux("display-message", "-p", "-t", "main", "#{socket_path},#{pid},#{session_id}")
    control_env = dict(lab.env, TMUX=socket.strip().replace(",$", ","), FM_CONTROL_EXIT_WAIT="10")
    (lab.project / "config/backlog-backend").write_text("manual\n")
    gen = subprocess.check_output(
        ["bash", lab.root / "bin/fm-busy-event.sh", "arm", lab.state, task,
         "--state", "idle", "--source", "claude-hook", "--event", "stop"],
        env=control_env, text=True,
    ).strip()
    meta = lab.state / f"{task}.meta"
    meta.write_text(f"window=main:fm-{task}\nendpoint_task_id={task}\nbackend=tmux\n"
                    f"harness=claude\nkind=ship\nworktree={lab.project}\nproject={lab.project}\n"
                    f"busy_gen={gen}\n")
    task_data = lab.project / "data" / task
    task_data.mkdir()
    (task_data / "brief.md").write_text("Disposable relay probe.\n")
    (task_data / f"relay-request-{gen}").touch()
    (task_data / f"relay-note-{gen}.md").write_text("Relay probe checkpoint.\n")

    started = time.monotonic()
    result = subprocess.run(
        ["bash", lab.root / "bin/fm-control.sh", task, "relaunch", "--relay-generation", gen],
        env=control_env, text=True, capture_output=True, check=False, timeout=45,
    )
    elapsed = time.monotonic() - started
    assert result.returncode == 75 and f"exit-deferred {task}" in result.stderr, result.stderr
    journal = (lab.state / f"{task}.control-relaunch").read_text()
    assert "phase=deferred:stopping\n" in journal, journal
    assert not (lab.folder / "finished-background").exists(), "background work finished before release"
    print(f"ok - real Claude relay cancelled the exit picker and deferred after {elapsed:.3f} s", flush=True)


def main():
    root, work = map(Path, sys.argv[1:])
    version = subprocess.check_output(["claude", "--version"], text=True).strip()
    print(f"Claude installed client: {version}", flush=True)
    scenarios = [("arm", False, False, "FIN NOVENO", successful_delivery),
                 ("host", True, False, "FIN NOVENO", successful_delivery),
                 ("parts", False, False, "INICIO GRANDE", fragmented_delivery),
                 ("timeout", False, True, "AVISO-LAB-RETAINED", timeout_and_paste),
                 ("task-view", False, False, "TASK-VIEW-LAB", background_task_view)]
    selected = os.environ.get("FM_CLAUDE_WAKE_RECEIPT_CASE", "").split()
    if set(selected) - {scenario[0] for scenario in scenarios}:
        raise ValueError(f"unknown Claude receipt scenarios: {selected}")
    failed = []
    for name, host, timeout, expected, run in scenarios:
        if selected and name not in selected:
            continue
        with loopback(expected) as provider:
            lab = Lab(root, work / name, provider, host, timeout)
            try:
                lab.setup()
                run(lab)
            except (AssertionError, OSError, subprocess.SubprocessError) as error:
                print(f"not ok - {version}, {name}: {error}", file=sys.stderr, flush=True)
                failed.append(name)
            finally:
                lab.close()
    if failed:
        sys.exit(f"Claude wake receipt scenarios failed: {', '.join(failed)}")


if __name__ == "__main__":
    main()
