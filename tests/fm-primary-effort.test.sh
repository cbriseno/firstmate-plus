#!/usr/bin/env bash
# Tests for the primary's project-local launch settings.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-primary-effort)
SCRIPT="$ROOT/bin/fm-primary-effort.sh"

new_home() { # <name> <config-content|->
  local h=$TMP_ROOT/$1
  mkdir -p "$h/config" "$h/bin"
  git -C "$h" init -q
  touch "$h/AGENTS.md"
  [ "$2" = - ] || printf '%s\n' "$2" >"$h/config/primary-effort"
  printf '%s' "$h"
}

test_limits_independent_of_effort() {
  local h v
  for v in configured default max bogus -; do
    h=$(new_home "skip-$v" "$v")
    bash "$SCRIPT" "$h" >/dev/null
    jq -e '.env.BASH_DEFAULT_TIMEOUT_MS == "5000" and .env.BASH_MAX_TIMEOUT_MS == "5000" and (has("effortLevel") | not)' \
      "$h/.claude/settings.local.json" >/dev/null || fail "Claude timeout defaults missing with effort '$v'"
    assert_equals 'background_terminal_max_timeout = 30000' "$(cat "$h/.codex/config.toml")" "Codex timeout missing with effort '$v'"
  done
  pass "sets both limits without changing an absent or invalid effort"
}

test_writes_both_harnesses_keeping_other_keys() {
  local h out
  h=$(new_home keep low)
  mkdir -p "$h/.claude" "$h/.codex"
  printf '{"permissions":{"allow":["Bash(x)"]},"effortLevel":"high","env":{"OTHER":"value","BASH_DEFAULT_TIMEOUT_MS":"30000","BASH_MAX_TIMEOUT_MS":"30000"}}\n' >"$h/.claude/settings.local.json"
  printf 'model = "m"\nmodel_reasoning_effort = "high"\nbackground_terminal_max_timeout = 300000\n\n[projects]\nx = 1\n' >"$h/.codex/config.toml"
  out=$(bash "$SCRIPT" "$h")
  assert_contains "$out" "prepared primary launch settings" "no report of the write"
  assert_equals low "$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["effortLevel"])' "$h/.claude/settings.local.json")" "claude effortLevel not applied"
  assert_contains "$(cat "$h/.claude/settings.local.json")" 'Bash(x)' "claude settings lost other keys"
  assert_contains "$(cat "$h/.claude/settings.local.json")" '"OTHER": "value"' "claude settings lost other env keys"
  jq -e '.env.BASH_DEFAULT_TIMEOUT_MS == "5000" and .env.BASH_MAX_TIMEOUT_MS == "5000"' \
    "$h/.claude/settings.local.json" >/dev/null || fail "Claude kept the previous foreground limit"
  assert_equals 'model = "m"
model_reasoning_effort = "low"
background_terminal_max_timeout = 30000

[projects]
x = 1' "$(cat "$h/.codex/config.toml")" "codex toml wrong"
  pass "applies the level to Claude and Codex and keeps other settings"
}

test_native_supervisor_budget() {
  local h toml first out
  h=$(new_home native -)
  toml="$h/.codex/config.toml"
  mkdir -p "$h/.codex"
  printf '%s\n' '[other]' 'project_doc_max_bytes = 7' > "$toml"
  python3 -IB -c 'import sys; open(sys.argv[1],"wb").write("ä".encode()*34001)' "$h/SUPERVISOR.md"
  ln -s SUPERVISOR.md "$h/AGENTS.override.md"
  bash "$SCRIPT" "$h" >/dev/null || fail "could not size home instructions"
  first=$(cat "$toml")
  assert_contains "$first" $'project_doc_max_bytes = 68002 # Firstmate supervisor\n[other]\nproject_doc_max_bytes = 7' \
    "Codex must receive the entire supervisor in bytes without changing a nested key"
  out=$(bash "$SCRIPT" "$h") || fail "could not refresh home instructions"
  assert_equals "" "$out" "unchanged instruction budget rewrote settings"
  printf '123' >> "$h/SUPERVISOR.md"
  bash "$SCRIPT" "$h" >/dev/null || fail "could not refresh a larger supervisor"
  assert_contains "$(cat "$toml")" 'project_doc_max_bytes = 68005' "saved budget did not follow an upgrade"
  assert_not_contains "$(cat "$toml")" '68002' "left a duplicate instruction limit"
  printf 'short\n' > "$h/SUPERVISOR.md"
  bash "$SCRIPT" "$h" >/dev/null || fail "could not remove a redundant setting"
  assert_not_contains "$(cat "$toml")" 'Firstmate supervisor' "kept a short-file override"
  printf '%040000d' 0 > "$h/SUPERVISOR.md"
  printf '"project_doc_max_bytes" = 12000 # explicit\n' > "$toml"
  bash "$SCRIPT" "$h" >/dev/null || fail "could not preserve an explicit setting"
  assert_contains "$(cat "$toml")" '"project_doc_max_bytes" = 12000 # explicit' "overwrote a local preference"
  assert_not_contains "$(cat "$toml")" 'Firstmate supervisor' "added a duplicate project key"
  rm "$h/AGENTS.override.md" "$toml"
  cp "$h/SUPERVISOR.md" "$h/AGENTS.override.md"
  bash "$SCRIPT" "$h" >/dev/null || fail "could not prepare a custom home"
  assert_not_contains "$(cat "$toml")" 'project_doc_max_bytes' "treated a custom file as managed"
  pass "Codex home settings track only the managed supervisor and preserve custom limits"
}

test_creates_files_and_is_idempotent() {
  local h out
  h=$(new_home fresh medium)
  bash "$SCRIPT" "$h" >/dev/null
  assert_contains "$(cat "$h/.codex/config.toml")" 'model_reasoning_effort = "medium"' "codex file not created"
  assert_contains "$(cat "$h/.claude/settings.local.json")" '"effortLevel": "medium"' "claude file not created"
  out=$(bash "$SCRIPT" "$h")
  assert_equals "" "$out" "second run is not silent"
  pass "creates missing files and is silent when already applied"
}

test_toml_key_after_table_is_inserted_on_top() {
  local h
  h=$(new_home table high)
  mkdir -p "$h/.codex"
  printf '[projects]\nmodel_reasoning_effort = "low"\n' >"$h/.codex/config.toml"
  bash "$SCRIPT" "$h" >/dev/null
  assert_equals 'background_terminal_max_timeout = 30000
model_reasoning_effort = "high"
[projects]
model_reasoning_effort = "low"' "$(cat "$h/.codex/config.toml")" "table key was touched or top key missing"
  pass "only the top-level keys are managed"
}

test_linked_worker_stands_down_and_secondmate_applies() {
  local h worktree
  h=$(new_home role -)
  git -C "$h" -c user.name=Test -c user.email=test@example.invalid commit -qm fixture --allow-empty
  worktree="$TMP_ROOT/linked"
  git -C "$h" worktree add -qd "$worktree"
  mkdir -p "$worktree/bin"
  touch "$worktree/AGENTS.md"
  bash "$SCRIPT" "$worktree"
  assert_absent "$worktree/.claude/settings.local.json" "linked worker got Claude primary limits"
  assert_absent "$worktree/.codex/config.toml" "linked worker got Codex primary limits"
  printf '%s\n' mate >"$worktree/.fm-secondmate-home"
  bash "$SCRIPT" "$worktree" >/dev/null
  assert_equals 'background_terminal_max_timeout = 30000' "$(cat "$worktree/.codex/config.toml")" "linked secondmate did not get primary limit"
  pass "applies to linked secondmate homes and excludes linked workers"
}

test_explicit_codex_approval_choice_is_kept() {
  local h
  h=$(new_home approval -)
  mkdir -p "$h/.codex"
  printf 'approval_policy = "on-request"\nsandbox_mode = "workspace-write"\n' >"$h/.codex/config.toml"
  bash "$SCRIPT" "$h" >/dev/null
  assert_equals 'approval_policy = "on-request"
sandbox_mode = "workspace-write"
background_terminal_max_timeout = 30000' "$(cat "$h/.codex/config.toml")" "an explicit approval or sandbox choice was replaced"
  printf 'approval_policy = "on-request"\n' > "$h/.codex/config.toml"
  bash "$SCRIPT" "$h" >/dev/null
  assert_not_contains "$(cat "$h/.codex/config.toml")" "sandbox_mode" "a partial config gained a sandbox policy"
  printf 'sandbox_mode = "workspace-write"\n' > "$h/.codex/config.toml"
  bash "$SCRIPT" "$h" >/dev/null
  assert_not_contains "$(cat "$h/.codex/config.toml")" "approval_policy" "a partial config gained an approval policy"
  pass "primary settings preserve the host approval and sandbox choices"
}

test_claude_primary_keeps_auto_compaction_off_without_the_launcher() {
  local h
  h=$(new_home compact-default -)
  bash "$SCRIPT" "$h" >/dev/null
  jq -e '.autoCompactEnabled == false and .env.DISABLE_AUTO_COMPACT == "1" and (.permissions // {} | has("defaultMode") | not)' \
    "$h/.claude/settings.local.json" >/dev/null || fail "a plain claude start in the home kept auto-compaction"
  h=$(new_home compact-kept -)
  mkdir -p "$h/.claude"
  printf '{"permissions":{"allow":["Bash(x)"]},"autoCompactEnabled":true}\n' >"$h/.claude/settings.local.json"
  bash "$SCRIPT" "$h" >/dev/null
  jq -e '.permissions.allow == ["Bash(x)"] and .autoCompactEnabled == true' \
    "$h/.claude/settings.local.json" >/dev/null || fail "a project compaction choice was replaced"
  pass "a Claude primary started without the launcher keeps auto-compaction off unless the project chose otherwise"
}

test_reports_disabled_background_tasks() {
  local h out
  h=$(new_home disabled -)
  out=$(CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1 bash "$SCRIPT" "$h" 2>&1)
  assert_contains "$out" "Claude background tasks are disabled" "disabled background tasks were not reported"
  pass "reports when Claude cannot background a reached limit"
}

test_separate_home_uses_launch_checkout() {
  local h checkout
  h=$(new_home separate high)
  checkout=$(new_home launch -)
  bash "$SCRIPT" "$h" "$checkout" >/dev/null
  assert_absent "$h/.codex/config.toml" "settings went into the operational home"
  assert_contains "$(cat "$checkout/.codex/config.toml")" 'model_reasoning_effort = "high"' "operational home effort did not reach the checkout"
  pass "writes settings where the primary launches when the operational home is separate"
}

test_claude_background_wake_completion() {
  local hook
  hook=$(jq -er '.hooks.UserPromptSubmit[].hooks[] | .command
    | select(contains("/bin/fm-claude-prompt.sh"))' "$ROOT/.claude/settings.json") \
    || fail "Claude has no tracked wake completion hook"
  CLAUDE_PROJECT_DIR="$ROOT" FM_HOME="$TMP_ROOT" FM_STATE_OVERRIDE="$TMP_ROOT/state" \
    FM_ROOT_OVERRIDE="$TMP_ROOT" python3 - "$TMP_ROOT" "$ROOT" "$hook" <<'PY' \
    || fail "Claude background wake completion did not preserve owner delivery"
import json
from pathlib import Path
import subprocess
import sys

tmp, root, hook = sys.argv[1:]
session, task, tool = "b09470ca-83e4-413f-8768-cdb660c19f46", "bk04w0607", "toolu_test"
script = "bash bin/fm-wake-drain.sh"
ack = script + " --ack 63 --recovery-generation test.generation"
transcript = Path(tmp) / (session + ".jsonl")
output = Path(tmp) / session / "tasks" / (task + ".output")
output.parent.mkdir(parents=True)
empty = "\n[exited with code 0]\n"

def dispatch(command, *, body=empty, native_task=task, status="completed", extra=""):
    assistant = {"type": "assistant", "sessionId": session, "cwd": root,
                 "message": {"content": [{"type": "tool_use", "name": "Bash", "id": tool,
                                          "input": {"command": command}}]}}
    result = {"type": "user", "sessionId": session, "message": {
        "content": [{"type": "tool_result", "tool_use_id": tool}]},
        "toolUseResult": {"backgroundTaskId": native_task, "backgroundOutputPath": str(output)}}
    transcript.write_text(json.dumps(assistant) + "\n" + json.dumps(result) + "\n")
    output.write_text(body)
    prompt = (f"<task-notification>\n<task-id>{task}</task-id>\n<tool-use-id>{tool}</tool-use-id>\n"
              f"<output-file>{output}</output-file>\n<status>{status}</status>\n"
              f"<summary>Background command completed</summary>\n</task-notification>{extra}")
    payload = {"hook_event_name": "UserPromptSubmit", "prompt": prompt,
               "session_id": session, "transcript_path": str(transcript)}
    run = subprocess.run(["bash", "-c", hook], input=json.dumps(payload), text=True, capture_output=True)
    return run.returncode

assert dispatch(ack) == 2, "a successful quiet acknowledgement would reopen the turn"
assert dispatch(script) == 2, "a successful empty drain would reopen the turn"
assert dispatch(ack) == 2, "a repeated completion would reopen the turn"
assert dispatch(ack, body="newer recovery episode pending\n" + empty) == 0, "a pending notice was hidden"
assert dispatch(script, body="actionable result\n" + empty) == 0, "an actionable result was hidden"
assert dispatch(ack, body="queue lock failed\n", status="failed") == 0, "a genuine failure was hidden"
assert dispatch(ack, native_task="different") == 0, "a different background task was hidden"
assert dispatch(ack, extra="\nCaptain: do this next") == 0, "a mixed prompt was hidden"
assert dispatch(ack + " && run-another-command") == 0, "a compound command was hidden"
assert dispatch(ack + "\nrun-another-command") == 0, "a separate command was hidden"
PY
  pass "Claude absorbs only a proven output-free native wake completion"
}

test_primary_harness_launch() {
  local checkout="$TMP_ROOT/launch checkout" home="$TMP_ROOT/operational home" out rc
  local uuid=11111111-2222-4333-8444-555555555555
  mkdir -p "$checkout/bin" "$checkout/defaults/config" "$home/config" "$home/fakebin" "$home/user-home"
  cp "$ROOT/bin/fm-primary-launch.sh" "$ROOT/bin/fm-codex-launch-config.py" "$ROOT/bin/fm-codex-primary.sh" \
    "$ROOT/bin/fm-primary-scope-lib.sh" "$ROOT/bin/fm-supervision-engine-lib.sh" "$checkout/bin/"
  git -C "$checkout" init -q || fail "could not initialize the launch checkout"
  : > "$checkout/AGENTS.md"
  cat >"$home/fakebin/codex" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf 'codex-cli 0.1.0\n'
  exit 0
fi
printf '%s\n' "$PWD" "${DISABLE_AUTO_COMPACT:-unset}" "$@"
SH
  cp "$home/fakebin/codex" "$home/fakebin/claude"
  chmod +x "$home/fakebin/codex" "$home/fakebin/claude"
  local FM_HOME=$home FM_CONFIG_OVERRIDE=$home/config HOME=$home/user-home PATH=$home/fakebin:$PATH
  export FM_HOME FM_CONFIG_OVERRIDE HOME PATH
  unset DISABLE_AUTO_COMPACT

  printf '%s\n' '{"gpt-6.2-sol":1000000}' > "$checkout/defaults/config/codex-context-windows.json"
  printf '%040001d' 0 > "$checkout/SUPERVISOR.md"
  ln -s SUPERVISOR.md "$checkout/AGENTS.override.md"
  out=$(bash "$checkout/bin/fm-primary-launch.sh" codex --cd "$checkout" -c project_doc_max_bytes=81000) ||
    fail "the primary could not supply a local setting"
  assert_contains "$out" $'-c\nproject_doc_max_bytes=40001' "missing managed byte count on first launch"
  assert_contains "$out" "$(printf '%s\n-c\nproject_doc_max_bytes=81000' "$checkout")" "lost the explicit override"
  out=$(bash "$checkout/bin/fm-primary-launch.sh" codex --remote unix:///fixture) || fail "remote arguments refused"
  assert_not_contains "$out" 'project_doc_max_bytes=' "an explicit remote target inherited home settings"
  out=$(bash "$checkout/bin/fm-primary-launch.sh" codex -C "$home") || fail "alternate directory refused"
  assert_not_contains "$out" 'project_doc_max_bytes=' "an unrelated working directory inherited the home budget"
  out=$(bash "$checkout/bin/fm-primary-launch.sh" codex resume "$uuid" --model=gpt-6.2-sol \
    -c model_context_window=750000 -- 'Keep my spaces') || fail "could not launch Codex"
  assert_contains "$out" "$checkout" "primary must run from the checkout"
  assert_contains "$out" $'-c\nmodel_context_window=1000000' "Codex primary lost bundled window"
  assert_contains "$out" $'-c\nmodel_auto_compact_token_limit_scope="body_after_prefix"' "Codex primary lost compaction scope"
  assert_contains "$out" $'-c\nmodel_post_turn_compact_threshold_percent=0' "Codex primary lost compaction policy"
  assert_contains "$out" "$(printf 'resume\n%s\n--model=gpt-6.2-sol\n-c\nmodel_context_window=750000\n--\nKeep my spaces' "$uuid")" \
    "resume or explicit override changed"

  printf '%s\n' '{"gpt-6.2-sol":600000}' > "$home/config/codex-context-windows.json"
  out=$(bash "$checkout/bin/fm-primary-launch.sh" codex -m gpt-6.2-sol) || fail "could not launch with home override"
  assert_contains "$out" "model_context_window=600000" "home window override lost"
  out=$(bash "$checkout/bin/fm-primary-launch.sh" codex -c 'model = "gpt-6.2-sol"') || fail "could not launch with a Codex model setting"
  assert_contains "$out" "model_context_window=600000" "model configuration flag lost the managed window"
  printf '{}\n' > "$home/config/codex-context-windows.json"
  out=$(bash "$checkout/bin/fm-primary-launch.sh" codex -m gpt-6.2-sol) || fail "an empty override must be valid"
  assert_not_contains "$out" "model_context_window=" "empty override fell back to the bundled defaults"
  printf 'invalid\n' > "$home/config/codex-context-windows.json"
  rc=0; out=$(bash "$checkout/bin/fm-primary-launch.sh" codex -m gpt-6.2-sol 2>&1) || rc=$?
  expect_code 1 "$rc" "invalid override must be reported"
  assert_contains "$out" "$home/config/codex-context-windows.json" "read error must name the home override"

  out=$(bash "$checkout/bin/fm-primary-launch.sh" claude --resume "$uuid" --model 'sonnet[1m]') ||
    fail "could not launch Claude"
  assert_contains "$out" "$(printf '\n1\n--settings\n{"autoCompactEnabled":false}\n--resume\n%s\n--model\nsonnet[1m]' "$uuid")" \
    "Claude lost the session setting, extended-context selection or resume"
  assert_not_contains "$out" "skip-permissions" "a new primary changed the local permission policy"
  printf 'bypass\n' > "$home/config/claude-permission-mode"
  out=$(bash "$checkout/bin/fm-primary-launch.sh" claude) || fail "could not read the explicit permission mode"
  assert_contains "$out" "--dangerously-skip-permissions" "the explicit mode was ignored"
  printf 'auto\n' > "$home/config/claude-permission-mode"
  out=$(bash "$checkout/bin/fm-primary-launch.sh" claude) || fail "could not launch Claude in auto mode"
  assert_contains "$out" $'--permission-mode\nauto' "the configured worker permission mode did not reach the primary"
  out=$(bash "$checkout/bin/fm-primary-launch.sh" claude --permission-mode plan) || fail "could not launch Claude in plan mode"
  assert_not_contains "$out" $'--permission-mode\nauto' "the caller's permission mode was overridden"
  printf 'bogus\n' > "$home/config/claude-permission-mode"
  out=$(bash "$checkout/bin/fm-primary-launch.sh" claude) || fail "an invalid permission mode must not stop the primary"
  assert_not_contains "$out" "permission" "an invalid permission mode was passed on"
  rm -f "$home/config/claude-permission-mode"
  out=$(DISABLE_AUTO_COMPACT=0 bash "$checkout/bin/fm-primary-launch.sh" claude --settings '{"autoCompactEnabled":true}') ||
    fail "could not launch Claude with explicit settings"
  assert_contains "$out" $'\n0\n--settings\n{"autoCompactEnabled":true}' "Claude explicit launch override changed"
  assert_absent "$HOME/.codex/config.toml" "launcher wrote to the Codex profile"
  assert_absent "$HOME/.claude/settings.json" "launcher wrote to the Claude profile"
  pass "managed primary launches use argv and preserve choices without editing harness profiles"

  # Exercise the real home launcher with both clients, even on a test host
  # whose own CPU allowance is already as narrow as the selected reserve.
  printf '{}\n' > "$home/config/codex-context-windows.json"
  printf 'half\n' > "$home/config/desktop-reserve"
  python3 -IB - "$checkout" "$uuid" "$ROOT/bin/fm_background.py" <<'PY' || fail 'primary reserve or resume changed'
from pathlib import Path
import json, os, subprocess, sys

root, session = Path(sys.argv[1]), sys.argv[2]
wrapper = root / "bin/fm_background.py"
wrapper.write_text("import os, sys\nfrom pathlib import Path\n"
                   "Path('primary-entry').write_text(sys.argv[1])\n"
                   f"os.execv(sys.executable, [sys.executable, '-IB', {sys.argv[3]!r}, *sys.argv[1:]])\n")
probe = Path(os.environ["FM_HOME"]) / "fakebin"
for client in ("codex", "claude"):
    executable = probe / client
    executable.write_text("""#!/usr/bin/env bash
if [ "$1" = --version ]; then echo 'codex-cli 0.1.0'; exit 0; fi
exec python3 -IB -c 'import os,sys,json
print(json.dumps([sys.argv[1:],sorted(os.sched_getaffinity(0)) if hasattr(os, "sched_getaffinity") else [],os.nice(0)]))' "$@"
""")
    parent = sorted(os.sched_getaffinity(0)) if hasattr(os, "sched_getaffinity") else []
    target = parent[-max(1, (os.cpu_count() or len(parent)) // 2):]
    for profile, expected in (("occasional", target), ("off", parent)):
        marker = root / "primary-entry"
        args = ["resume", session] if client == "codex" else ["--resume", session]
        output = subprocess.check_output(["bash", root / "bin/fm-primary-launch.sh", client, *args],
                                         env=dict(os.environ, FM_USAGE_PROFILE=profile), timeout=20)
        argv, cpus, priority = json.loads(output)
        assert marker.read_text() == "--primary" and argv[-2:] == args, (client, argv)
        marker.unlink()
        if sys.platform == "linux":
            assert (cpus, priority) == (expected, os.nice(0)), (client, cpus, priority)
            assert sorted(os.sched_getaffinity(0)) == parent
PY
  pass "both primary relays honor the home reserve and preserve the parent, priority and resume selection"
}

test_limits_independent_of_effort
test_native_supervisor_budget
test_writes_both_harnesses_keeping_other_keys
test_creates_files_and_is_idempotent
test_toml_key_after_table_is_inserted_on_top
test_linked_worker_stands_down_and_secondmate_applies
test_explicit_codex_approval_choice_is_kept
test_claude_primary_keeps_auto_compaction_off_without_the_launcher
test_reports_disabled_background_tasks
test_separate_home_uses_launch_checkout
test_claude_background_wake_completion
test_primary_harness_launch
