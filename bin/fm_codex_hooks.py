"""Receive synchronous command results from a newly launched private Codex worker.

Only the connection to that worker may join its already active thread. Do
not use this from a status poll, a shared server, a primary or a saved chat.
No commands, outputs, prompts, messages or paths enter the diagnostic log.
"""

from pathlib import Path
import re
import shlex
import subprocess
import time


EVENTS = {"preToolUse": "PreToolUse", "postToolUse": "PostToolUse",
          "sessionStart": "SessionStart", "userPromptSubmit": "UserPromptSubmit",
          "permissionRequest": "PermissionRequest", "stop": "Stop", "sessionEnd": "SessionEnd"}
TOOLS = {"Bash", "apply_patch", "shell_command", "exec_command", "write_stdin", "Read", "Write", "Edit"}
SCRIPT = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,34}\.(?:sh|bash|zsh|py|js|cjs|mjs|rb|pl)\Z")
# Only the published single-target wrappers can name a script on the
# strength of a shell pipeline. A conditional with two possible endpoints
# still needs its anonymous slot. Never extract a path from arbitrary prose.
PAYLOAD_HOOKS = ("fm-sessionstart-run.sh", "fm-pretool-check.sh", "fm-arm-pretool-check.sh",
                 "fm-cd-pretool-check.sh", "fm-primary-write-pretool-check.sh", "fm-codex-stop-autoarm.sh")
# Do not request conversation history or stream the worker's prompts and tool output.
OMIT = ["item/started", "item/completed", "item/agentMessage/delta", "item/plan/delta",
        "item/commandExecution/outputDelta", "item/commandExecution/terminalInteraction",
        "item/fileChange/outputDelta", "item/fileChange/patchUpdated", "item/mcpToolCall/progress",
        "item/reasoning/summaryTextDelta", "item/reasoning/textDelta", "turn/diff/updated",
        "turn/plan/updated", "turn/started", "turn/completed", "account/rateLimits/updated",
        "thread/tokenUsage/updated", "thread/started", "hook/started"]


def script_name(command, depth=0):
    """Project one literal command target. Arguments are never names."""
    if not isinstance(command, str) or len(command) > 8192 or depth > 1:
        return None
    if depth and command.startswith('payload=$(cat 2>/dev/null || true); '):
        for name in PAYLOAD_HOOKS:
            target = f'"$root/bin/{name}"'
            if (f'; [ -x {target} ] || exit 0; ' in command
                    and command.endswith('; printf "%s" "$payload" | ' + target)):
                return name
        return None
    try:
        words = shlex.split(command)
    except ValueError:
        return None
    if words and words[0] in ("exec", "command"):
        words.pop(0)
    if not words:
        return None
    program = Path(words.pop(0)).name
    if not words and program in ("gh-axi", "chrome-devtools-axi"):
        return program
    if program in ("sh", "bash", "zsh", "python", "python3", "node", "ruby", "perl"):
        while words and words[0].startswith("-"):
            option = words.pop(0)
            if option in ("-c", "-lc"):
                return script_name(words[0], depth + 1) if words and program in ("sh", "bash", "zsh") else None
            if option not in ("--", "-B", "-I", "-u", "-e", "-eu"):
                return None
        program = Path(words[0]).name if words else ""
    return program if len(program) <= 40 and SCRIPT.fullmatch(program) else None


def tool_name(matcher):
    if not isinstance(matcher, str):
        return "unknown"
    name = matcher.removeprefix("^").removesuffix("$")
    if name.startswith("(") and name.endswith(")"):
        name = name[1:-1].removeprefix("?:")
    return name if name in TOOLS else "unknown"


def key(item):
    return (item["eventName"], item["source"], item["sourcePath"], item["displayOrder"])


def inventory(result, workspace):
    """Project the trusted active definitions from the exact thread's hook list."""
    entries = result["data"]
    if len(entries) != 1 or entries[0]["cwd"] != workspace or entries[0].get("errors"):
        return {}
    slots = {}
    for item in entries[0]["hooks"]:
        if (item.get("handlerType") != "command" or item.get("async") or item.get("enabled") is not True
                or item.get("eventName") not in EVENTS or item.get("trustStatus") not in ("trusted", "managed")):
            continue
        slot = key(item)
        limit = item.get("timeoutSec")
        if type(limit) is not int or not 0 < limit < 10**12 or type(slot[3]) is not int or slot[3] < 0:
            continue
        name = script_name(item.get("command")) or f"command-{slot[3]}"
        slots[slot] = (name, tool_name(item.get("matcher")), limit) if slot not in slots else None
    return {slot: entry for slot, entry in slots.items() if entry}


def completed(message, session, slots):
    if message.get("method") != "hook/completed":
        return None
    params = message["params"]
    if params["threadId"] != session:
        return None
    run = params["run"]
    if run.get("handlerType") != "command" or run.get("executionMode") != "sync":
        return None
    entry = slots.get(key(run))
    ms = run.get("durationMs")
    outcome = run.get("status")
    if (not entry or type(ms) is not int or not 0 <= ms < 10**15
            or outcome not in ("completed", "failed", "blocked", "stopped")):
        return None
    name, tool, limit = entry
    # Duration alone is not a timeout. Require the runner's own terminal
    # verdict, including the configured limit, even if the child was killed.
    if outcome == "failed" and any(
            item.get("kind") == "error" and item.get("text") == f"hook timed out after {limit}s"
            for item in run.get("entries", [])):
        outcome = "timeout"
    return dict(hook=name, event=EVENTS[run["eventName"]], tool=tool,
                timeout_s=limit, ms=ms, outcome=outcome)


def emit(event, pid, category="hook.run"):
    try:
        subprocess.run(["bash", str(Path(__file__).with_name("fm-diag.sh")), "emit", category,
                        "harness=codex", "role=worker", f"session={pid}",
                        *(f"{k}={v}" for k, v in event.items())],
                       stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                       timeout=2, check=False)
    except (OSError, subprocess.SubprocessError):
        pass


def coverage(pid, verdict):
    """Describe the observation route separately from execution outcomes."""
    if verdict in ("local-no-stream", "subscribed", "no-eligible-hooks"):
        emit({"outcome": verdict}, pid, "hook.observer")


def next_message(client):
    # Idle workers cost no polling. A partial frame still has a short deadline.
    if not client.pending:
        client.selector.select()
    client.deadline = time.monotonic() + 5
    return client.line()


def exchange(client, method, params, early=None):
    """Return the response. With early, keep the join's own notifications."""
    client.sequence += 1
    client.send({"id": client.sequence, "method": method, "params": params})
    for _ in range(64):
        message = client.line()
        if message.get("id") == client.sequence and "method" not in message:
            return message["result"]
        # A subscription can deliver a result before its join response.
        if early is not None and message.get("method") in ("hook/completed", "thread/closed"):
            early.append(message)
    raise ValueError("missing diagnostic response")


def record(message, session, slots, pid, current):
    """Emit one result. False ends observation of a closed or replaced worker."""
    if "id" in message and "method" in message:
        # The interactive client alone answers requests, including approvals.
        return True
    if message.get("method") == "thread/closed" and message["params"]["threadId"] == session:
        return False
    event = completed(message, session, slots)
    if event:
        if not current():
            return False
        emit(event, pid)
    return True


def observe(client, session, workspace, pid, current, coverage_report=None):
    """Join only a running, bound worker. Never answer requests or submit input."""
    client.upgrade()
    client.request("initialize", {"clientInfo": {"name": "firstmate-worker-hooks", "version": "1"},
                                  "capabilities": {"experimentalApi": True, "requestAttestation": False,
                                                   "optOutNotificationMethods": OMIT}})
    client.send({"method": "initialized"})
    slots = inventory(exchange(client, "hooks/list", {"threadId": session}), workspace)
    if not slots:
        if coverage_report is not None and current():
            coverage_report("no-eligible-hooks")
        return
    while True:
        if not current():
            return
        page = client.request("thread/loaded/list", {"limit": 32})
        if page.get("nextCursor") is not None or page["data"].count(session) != 1:
            return
        owner = client.request("thread/read", {"threadId": session, "includeTurns": False}, worker_activity=True)
        if owner["cwd"] != workspace or owner["ephemeral"] or owner["parent"]:
            return
        if owner["status"] == "active":
            break
        if owner["status"] != "idle":
            return
        while True:
            message = next_message(client)
            if message.get("method") == "thread/status/changed" and message["params"]["threadId"] == session:
                break
    if not current():
        return
    # Codex delivers final hook results only to subscribers. This is the
    # live-thread join form, without settings, history, prompts or approvals.
    early = []
    joined = exchange(client, "thread/resume", {"threadId": session, "excludeTurns": True}, early)["thread"]
    if joined["id"] != session or joined["cwd"] != workspace or joined.get("turns"):
        return
    del joined
    if coverage_report is not None and current():
        coverage_report("subscribed")
    # Results that preceded the response are attributed only after the join
    # itself proved the same thread and workspace.
    for message in early:
        if not record(message, session, slots, pid, current):
            return
    while record(next_message(client), session, slots, pid, current):
        pass
