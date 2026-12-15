"""Drive a native Codex turn, Firstmate's failure wake, and parking without credentials."""

import datetime as dt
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


root, home = (Path(arg).resolve() for arg in sys.argv[1:])
scripts = root / "bin"
state, data, config = (home / folder for folder in ("state", "data", "config"))
task = "provider-proof"
workspace = data / task / "work"
workspace.mkdir(parents=True)
codex_home = home / "codex"
codex_home.mkdir()
codex = shutil.which("codex")
version = subprocess.check_output([codex, "--version"], text=True, stderr=subprocess.DEVNULL).strip()
env = {key: os.environ[key] for key in ("PATH", "TMUX_TMPDIR", "TERM", "LANG") if key in os.environ}
# The interactive worker runs inside a real tmux terminal even when its
# test runner has no terminal. Do not copy a headless parent's TERM there.
if env.get("TERM", "") in ("", "dumb"):
    env["TERM"] = "screen-256color"
env.update(HOME=str(home), CODEX_HOME=str(codex_home), FM_HOME=str(home), FM_STATE_OVERRIDE=str(state),
           FM_DATA_OVERRIDE=str(data), FM_CONFIG_OVERRIDE=str(config), FM_DIAGNOSTICS="0", FM_BUDGETS="0",
           TMPDIR=env["TMUX_TMPDIR"], GIT_ALLOW_PROTOCOL="file", GIT_CONFIG_NOSYSTEM="1")
target = f"proof:fm-{task}"
error_message = "The isolated provider rejected the request"
request_seen = threading.Event()
authorization_seen = threading.Event()


class RejectedRequest(BaseHTTPRequestHandler):
    def do_POST(self):
        if self.headers.get("Authorization") is not None:
            authorization_seen.set()
        body = json.dumps({"error": {"message": error_message, "type": "invalid_request_error"}}).encode()
        self.send_response(400)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
        request_seen.set()

    def log_message(self, *_):
        pass


def run(*args, check=True, timeout=50):
    return subprocess.run(args, cwd=workspace, env=env, text=True, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT, check=check, timeout=timeout).stdout.strip()


def wait_for(observe, explanation):
    deadline = time.monotonic() + 50
    while time.monotonic() < deadline:
        result = observe()
        if result:
            return result
        time.sleep(.25)
    raise AssertionError(explanation)


def observe_failure():
    result = run(sys.executable, scripts / "fm-codex-activity.py", "observe", state, task)
    return result.split("\t") if "\t" in result else None


def describe_failure():
    print("classify:", run(sys.executable, scripts / "fm-codex-activity.py", "classify", state, task))
    index = data / task / "sessions.jsonl"
    print("session bound:", index.exists() and any(json.loads(line).get("session") for line in index.open()))
    for rollout in codex_home.glob("sessions/*/*/*/*.jsonl"):
        print("native lifecycle:", [(p.get("type"), sorted(p.get("error") or {}))
                                    for line in rollout.read_text().splitlines()
                                    for p in [json.loads(line).get("payload", {})]
                                    if p.get("type") in ("task_started", "task_complete", "turn_aborted", "error")])


def prove(provider):
    generation = run("bash", scripts / "fm-busy-event.sh", "arm", state, task, "--state", "unknown")
    scope = f"{state}/{task}:{generation}"
    fields = dict(kind="host", backend="tmux", window=target, project=workspace, worktree=workspace,
                  harness="codex", model="gpt-5.4", effort="low", process_scope=scope,
                  spawn_gen=generation, busy_gen=generation, sessions_file=data / task / "sessions.jsonl",
                  spawned_at=dt.datetime.now(dt.timezone.utc).isoformat())
    (state / f"{task}.meta").write_text("".join(f"{key}={value}\n" for key, value in fields.items()))
    run(sys.executable, scripts / "fm_task_sessions.py", "start", state, task)
    (config / "codex-worker-private-server").touch()
    (codex_home / "config.toml").write_text(
        f'model_provider="isolated-test"\nmodel="gpt-5.4"\n[model_providers.isolated-test]\n'
        f'name="Loopback failure"\nbase_url="http://127.0.0.1:{provider.server_port}"\n'
        'wire_api="responses"\nrequires_openai_auth=false\nrequest_max_retries=0\nstream_max_retries=0\n'
        f'[projects.{json.dumps(str(workspace))}]\ntrust_level="trusted"\n')
    launch = shlex.join([sys.executable, str(scripts / "fm-codex-activity.py"), "launch",
                         str(state), task, generation, str(workspace), codex, "-c", "features.hooks=false",
                         "Say hello."])
    wrapper = shlex.join(["env", "-i", *(f"{key}={value}" for key, value in env.items()),
                          f"FM_WORKER_PROCESS_SCOPE={scope}", sys.executable,
                          str(scripts / "fm-worker-processes.py"), "run", scope, launch, str(home), str(config)])
    run("tmux", "-f", "/dev/null", "new-session", "-d", "-s", "proof", "-n", "primary", "-x", "140", "-y", "35")
    # Match the production window, whose shell remains available after Codex exits.
    run("tmux", "new-window", "-d", "-t", "proof:", "-n", f"fm-{task}", "-c", workspace)
    run("tmux", "send-keys", "-t", target, "-l", wrapper)
    run("tmux", "send-keys", "-t", target, "Enter")
    wait_for(request_seen.is_set, "native Codex did not call the isolated provider")
    assert not authorization_seen.is_set(), "the loopback provider received authorization"
    observed = wait_for(observe_failure, "Codex failure never became a verified turn outcome")
    activity, identity, category, message = observed
    assert activity == "unknown codex-runtime", activity
    assert identity.startswith(generation + ":") and not identity.endswith(":-"), identity
    assert category != "systemError" and error_message in message, (category, message)
    assert run(sys.executable, scripts / "fm-codex-activity.py", "classify", state, task) == activity
    notices = run("bash", "-c", '''
      . "$1/fm-watch.sh"
      codex_turn_backstop_tick
      wait "$CODEX_TURN_BACKSTOP_PID" || exit
      fm_wake_print_presentable_notices "$FM_WAKE_QUEUE"
    ''', "_", scripts)
    assert f"with {category}:" in notices and error_message in notices, notices
    assert not (state / f"{task}.status").exists(), "the worker invented a status"
    # A fresh client can still be finishing startup helpers after its
    # provider fails. Require the same positive proof that parking uses.
    wait_for(lambda: subprocess.run([sys.executable, scripts / "fm-worker-processes.py",
                                    "park-safe", state / f"{task}.meta"],
                                   cwd=workspace, env=env, timeout=10).returncode == 0,
             "worker scope did not become safe to park")
    try:
        parked = run("bash", scripts / "fm-control.sh", task, "park", timeout=180)
    except subprocess.CalledProcessError as error:
        raise AssertionError(error.stdout) from error
    assert f"parked {task}" in parked, parked
    receipt = dict(line.split("=", 1) for line in (state / f"{task}.parked").read_text().splitlines() if "=" in line)
    assert receipt["park_phase"] == "parked"
    assert receipt["park_failure"] == identity
    assert "fm-provider-proof" not in run("tmux", "list-windows", "-t", "proof", "-F", "#{window_name}")
    run(sys.executable, scripts / "fm-worker-processes.py", "park-gone", state / f"{task}.meta")
    print(f"ok - {version}: native terminal provider error ({category}) reached the primary queue and parked")


with ThreadingHTTPServer(("127.0.0.1", 0), RejectedRequest) as provider:
    thread = threading.Thread(target=provider.serve_forever, daemon=True)
    thread.start()
    try:
        prove(provider)
    except Exception as error:
        print(f"not ok - {version}: {error}", file=sys.stderr)
        describe_failure()
        print(run("tmux", "capture-pane", "-p", "-t", target, check=False), file=sys.stderr)
        raise
    finally:
        provider.shutdown()
