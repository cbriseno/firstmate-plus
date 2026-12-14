#!/usr/bin/env bash
# Prove the generated Claude settings return an unfinished Bash call to the
# primary while its native background task continues. Uses managed auth.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_live_gate opt-in FM_PRIMARY_EFFORT_LIVE claude git python3

lab=$(fm_test_tmproot fm-primary-effort-live)
version=$(claude --version)
mkdir -p "$lab/bin"
git -C "$lab" init -q
touch "$lab/AGENTS.md"
bash "$ROOT/bin/fm-primary-effort.sh" "$lab"
cat > "$lab/slow.py" <<'PY'
import time
from pathlib import Path
time.sleep(12)
Path("finished").touch()
PY

FM_HOME="$lab" python3 - "$lab" <<'PY' || fail "$version: native background timeout not verified"
import json
import os
from pathlib import Path
import subprocess
import sys

lab = Path(sys.argv[1])
env = {key: value for key, value in os.environ.items()
       if key not in {"CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT"}}
prompt = ("Call Bash exactly once with command python3 slow.py, timeout 90000 "
          "and run_in_background false. After the tool returns, reply OK, "
          "without running any other tools.")
run = subprocess.run(
    ["claude", "-p", prompt, "--model", "haiku", "--setting-sources", "project,local",
     "--strict-mcp-config", "--permission-mode", "dontAsk", "--tools", "Bash",
     "--allowed-tools", "Bash(python3 slow.py)",
     "--output-format", "stream-json", "--verbose"],
    env=env, cwd=lab, capture_output=True, text=True, timeout=70, check=True,
)
rows = [json.loads(line) for line in run.stdout.splitlines()]
calls = [item for row in rows if row.get("type") == "assistant"
         for item in row["message"]["content"] if item.get("type") == "tool_use"]
if len(calls) != 1 or calls[0]["input"].get("command") != "python3 slow.py":
    sys.exit("Claude did not invoke the requested Bash command exactly once")
results = [row.get("tool_use_result") for row in rows if row.get("type") == "user"]
background = [result for result in results if isinstance(result, dict)
              and result.get("timedOutAfterMs") == 5000 and result.get("backgroundTaskId")]
if len(background) != 1 or not (lab / "finished").exists():
    timeouts = [result.get("timedOutAfterMs") for result in results if isinstance(result, dict)]
    sys.exit(f"Claude reported background timeouts {timeouts}, finished={(lab / 'finished').exists()}")
PY
pass "$version: primary Bash yielded at 5s and completed in the background"

# Run the installed prompt hook on an actual background acknowledgement.
# Keep stream input open so Claude can process its own completion notification.
FM_HOME="$lab" FM_ROOT_OVERRIDE="$lab" FM_STATE_OVERRIDE="$lab/state" \
  FM_CONFIG_OVERRIDE="$lab/config" FM_DATA_OVERRIDE="$lab/data" FM_BACKEND=tmux \
  FM_DIAGNOSTICS_HOME="$lab/diagnostics" \
  python3 - "$lab" "$ROOT" <<'PY' || fail "$version: native acknowledgement closure not verified"
import json
import os
from pathlib import Path
import queue
import re
import shlex
import subprocess
import sys
import threading
import time

lab, root = map(Path, sys.argv[1:])
for name in ("state", "config", "data"):
    (lab / name).mkdir(exist_ok=True)
(lab / "data/backlog.md").touch()
pending = lab / "state/.wake-queue"
pending.write_text(f"{int(time.time())}\t7\tcheck\tlab-routine\tknown routine notice\n")
drain = root / "bin/fm-wake-drain.sh"
env = {key: value for key, value in os.environ.items()
       if key not in {"CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT", "FM_TASK_ID", "FM_TASK_INBOX",
                      "FM_WORKER_PROCESS_SCOPE", "FM_SUPERVISION_ACTOR", "TMUX", "TMUX_PANE"}}
run = subprocess.run(["bash", str(drain)], env=env, cwd=lab, capture_output=True,
                     text=True, timeout=45, check=True)
assert "known routine notice" in run.stdout
generation = re.search(r"--recovery-generation ([-A-Za-z0-9._]+)", run.stderr)[1]
command = shlex.join(["bash", str(drain), "--ack", "7", "--recovery-generation", generation])

settings = json.loads((root / ".claude/settings.json").read_text())
hook = next(h for group in settings["hooks"]["UserPromptSubmit"] for h in group["hooks"]
            if "fm-claude-prompt.sh" in h["command"])
hook["command"] = hook["command"].replace("$CLAUDE_PROJECT_DIR", str(root))
(lab / ".claude/settings.json").write_text(json.dumps({"hooks": {"UserPromptSubmit": [{"hooks": [hook]}]}}))
prompt = ("Call Bash exactly once with command " + command
          + " and run_in_background true. Reply READY immediately when Bash yields. Use no more tools.")
request = {"type": "user", "message": {"role": "user", "content": [{"type": "text", "text": prompt}]}}
args = ["claude", "-p", "--model", "haiku", "--setting-sources", "project,local",
        "--strict-mcp-config", "--permission-mode", "dontAsk", "--tools", "Bash",
        "--allowed-tools", f"Bash({command})", "--input-format", "stream-json",
        "--output-format", "stream-json", "--verbose"]
with subprocess.Popen(args, env=env, cwd=lab, text=True, stdin=subprocess.PIPE,
                      stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as cli:
    rows = queue.Queue()
    def read_rows():
        for line in cli.stdout:
            rows.put(json.loads(line))
    threading.Thread(target=read_rows, daemon=True).start()
    cli.stdin.write(json.dumps(request) + "\n")
    cli.stdin.flush()
    try:
        background, finished, assistant_after_ready = False, False, False
        results = 0
        for _ in range(90):
            try:
                row = rows.get(timeout=1)
            except queue.Empty:
                continue
            result = row.get("tool_use_result")
            background |= isinstance(result, dict) and bool(result.get("backgroundTaskId"))
            assistant_after_ready |= results == 1 and row.get("type") == "assistant"
            if row.get("type") == "result":
                assert row.get("is_error") is False
                results += 1
                if results == 2:
                    finished = True
                    break
        assert background and finished, "Claude did not present its native background completion"
        assert not assistant_after_ready, "the quiet acknowledgement opened another model turn"
        assert not pending.read_text(), "the routine wake remained in the queue"
        events = lab / "diagnostics/firstmate/events.jsonl"
        assert sum(json.loads(line)["e"] == "wake.ack" for line in events.read_text().splitlines()) == 1
    finally:
        cli.terminate()
        try:
            cli.wait(timeout=5)
        except subprocess.TimeoutExpired:
            cli.kill()
PY
pass "$version: native Bash completed a routine wake acknowledgement without another model turn"
