"""Run real Codex hook deadlines with a disposable profile and a loopback response fixture."""

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from types import SimpleNamespace
import zipfile

scripts = Path(sys.argv[1]).resolve() / "bin"
sys.path.insert(0, str(scripts))
activity = runpy.run_path(str(scripts / "fm-codex-activity.py"))
client_type = runpy.run_path(str(scripts / "fm-codex-native-rpc.py"))["Client"]
binary = str(Path(shutil.which("codex")).resolve())
private = "private-fixture-marker"


class Fixture(BaseHTTPRequestHandler):
    calls = 0
    authorized = False

    def log_message(self, *_):
        pass

    def do_POST(self):
        if self.headers.get("Authorization") is not None:
            Fixture.authorized = True
            return self.send_error(403)
        if not self.path.endswith("/responses"):
            return self.send_error(404)
        data = json.loads(self.rfile.read(int(self.headers["content-length"])))
        Fixture.calls += 1
        identity = "resp_" + str(Fixture.calls)
        if Fixture.calls == 1:
            tools = {tool.get("name") for tool in data.get("tools", [])}
            name = "exec_command" if "exec_command" in tools else "shell_command"
            args = {"cmd" if name == "exec_command" else "command": "pwd"}
            item = dict(type="function_call", id="fc_1", call_id="call_1", name=name, arguments=json.dumps(args))
        else:
            item = dict(type="message", role="assistant", id="msg_1", content=[dict(type="output_text", text="OK")])
        events = [
            dict(type="response.created", response=dict(id=identity, status="in_progress")),
            dict(type="response.output_item.done", output_index=0, item=item),
            dict(type="response.completed", response=dict(id=identity, status="completed", output=[item])),
        ]
        payload = "".join("event: " + event["type"] + "\ndata: " + json.dumps(event) + "\n\n" for event in events).encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)


def rpc(client, method, params):
    client.sequence += 1
    client.send(dict(id=client.sequence, method=method, params=params))
    while True:
        message = client.line()
        if message.get("id") == client.sequence and "method" not in message:
            return message["result"]


def exercise(base, project, profile, guard, server, endpoint):
    state = base / "state"
    state.mkdir(exist_ok=True)
    data = base / "data" / "sample"
    data.mkdir(parents=True)
    (state / "sample.busy-gen").write_text("g1\n")
    (state / "sample.meta").write_text(
        "busy_gen=g1\nspawn_gen=s1\nharness=codex\nmodel=test\neffort=high\nspawned_at=2026-01-01T00:00:00Z\n"
        f"worktree={project}\nsessions_file={data / 'sessions.jsonl'}\n")
    activity["record_owner"](state, "sample", "g1", project, [binary], server.pid, "vscode", endpoint=endpoint)
    observer = threading.Thread(target=activity["bind_open_session"], daemon=True,
        args=(state, "sample", "g1", str(project), server.pid, lambda: server.poll() is None, "vscode"),
        kwargs={"hook_server": server})
    observer.start()
    client = client_type(SimpleNamespace(remote="unix://" + str(endpoint), executable=binary, wait_for_idle=30), {})
    try:
        client.upgrade()
        rpc(client, "initialize", dict(clientInfo=dict(name="offline-test", version="1"),
                                        capabilities=dict(experimentalApi=True, requestAttestation=False)))
        client.send({"method": "initialized"})
        hooks = rpc(client, "hooks/list", {"cwds": [str(project)]})["data"][0]["hooks"]
        # Only these two commands in the fresh test profile were reviewed.
        expected = {("preToolUse", str(guard), 5), ("sessionStart", "sleep 0.6", 3)}
        assert len(hooks) == 2 and {(h["eventName"], h["command"], h["timeoutSec"]) for h in hooks} == expected
        for hook in hooks:
            assert hook["source"] == "user" and hook["sourcePath"] == str(profile / "config.toml")
            with (profile / "config.toml").open("a") as f:
                f.write("\n[hooks.state." + json.dumps(hook["key"]) + "]\ntrusted_hash=" + json.dumps(hook["currentHash"]) + "\n")
        thread = rpc(client, "thread/start", dict(cwd=str(project), modelProvider="fixture", model="test",
                                                   ephemeral=False, sandbox="read-only"))["thread"]["id"]
        rpc(client, "turn/start", dict(threadId=thread, input=[dict(type="text", text=private)]))
        outcomes = []
        while True:
            message = client.line()
            if message.get("method") == "turn/completed":
                break
            if message.get("method") == "hook/completed":
                result = message["params"]["run"]
                if result["eventName"] == "preToolUse":
                    outcomes.append((result["status"], result["durationMs"]))
        assert not Fixture.authorized and Fixture.calls == 2
        assert len(outcomes) == 1 and outcomes[0][0] == "failed" and outcomes[0][1] >= 4900, outcomes
        assert (project / "began").is_file()
        log = base / "diagnostics/firstmate/events.jsonl"
        for _ in range(100):
            if log.exists() and '"outcome":"timeout"' in log.read_text():
                break
            time.sleep(.05)
        archive = base / "export.zip"
        subprocess.run(["bash", scripts / "fm-diag.sh", "export", archive], stdout=subprocess.DEVNULL, check=True)
        with zipfile.ZipFile(archive) as export:
            for raw in (log.read_text(), export.read("events.jsonl").decode()):
                assert not any(value in raw for value in (str(base), private, "pwd", thread))
                rows = [json.loads(line) for line in raw.splitlines()]
                assert [r.get("outcome") for r in rows if r.get("e") == "hook.observer"] == ["subscribed"]
                named = [r for r in rows if r.get("hook") == guard.name]
                assert len(named) == 1, "the terminated hook needs one named result"
                assert named[0]["event"] == "PreToolUse" and named[0]["tool"] == "Bash"
                assert named[0]["timeout_s"] == 5 and named[0]["outcome"] == "timeout"
                assert named[0]["ms"] == outcomes[0][1]
        print(f"Verified {guard.name}: PreToolUse Bash deadline=5s duration={outcomes[0][1]}ms outcome=timeout")
        assert not (project / "finished").exists()
    finally:
        client.close()


def main(base, fixture):
    project = base / "project"
    profile = base / "codex"
    project.mkdir()
    profile.mkdir()
    endpoint = base / "worker.sock"
    guard = project / "slow-guard.sh"
    guard.write_text("#!/bin/sh\ncat >/dev/null\n: > began\nsleep 12\n: > finished\n")
    guard.chmod(0o700)
    os.environ.clear()
    os.environ.update(HOME=str(base), CODEX_HOME=str(profile), FM_DIAGNOSTICS_HOME=str(base / "diagnostics"),
                      PATH=str(Path(binary).parent) + ":/usr/bin:/bin:/usr/sbin:/sbin", GIT_ALLOW_PROTOCOL="file",
                      GIT_CONFIG_NOSYSTEM="1", HTTP_PROXY="http://127.0.0.1:1", HTTPS_PROXY="http://127.0.0.1:1",
                      NO_PROXY="127.0.0.1", XDG_STATE_HOME=str(base / "state"), TERM="xterm-256color")
    version = subprocess.check_output([binary, "--version"], text=True, stderr=subprocess.DEVNULL).strip()
    (profile / "config.toml").write_text(
        f'model_provider="fixture"\n[model_providers.fixture]\nname="Loopback"\n'
        f'base_url="http://127.0.0.1:{fixture.server_port}/v1"\nwire_api="responses"\n'
        'requires_openai_auth=false\nrequest_max_retries=0\nstream_max_retries=0\n'
        '[analytics]\nenabled=false\n[features]\nhooks=true\nplugins=false\n'
        '[[hooks.SessionStart]]\n[[hooks.SessionStart.hooks]]\ntype="command"\ncommand="sleep 0.6"\ntimeout=3\n'
        '[[hooks.PreToolUse]]\nmatcher="^Bash$"\n[[hooks.PreToolUse.hooks]]\ntype="command"\n'
        f'command={json.dumps(str(guard))}\ntimeout=5\n')
    server = subprocess.Popen([binary, "app-server", "--listen", "unix://" + str(endpoint)], cwd=project,
                              stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        for _ in range(200):
            if endpoint.exists() or server.poll() is not None:
                break
            time.sleep(.05)
        assert endpoint.exists(), version + " did not open the private test server"
        exercise(base, project, profile, guard, server, endpoint)
        print(f"ok - {version}: a five-second Bash hook timeout survives child exit and redacted export")
    finally:
        if server.poll() is None:
            server.terminate()
            try:
                server.wait(timeout=5)
            except subprocess.TimeoutExpired:
                server.kill()
                server.wait()


with tempfile.TemporaryDirectory(prefix="fm-hook-", dir="/tmp") as folder:
    with ThreadingHTTPServer(("127.0.0.1", 0), Fixture) as local:
        threading.Thread(target=local.serve_forever, daemon=True).start()
        try:
            main(Path(folder).resolve(), local)
        finally:
            local.shutdown()
