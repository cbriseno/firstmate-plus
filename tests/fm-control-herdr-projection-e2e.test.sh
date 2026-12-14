#!/usr/bin/env bash
set -euo pipefail
# Real Herdr replacement placement: lost pane, surviving projection and flat
# legacy endpoint. Only disposable repositories and a guarded named lab exist.
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/herdr-test-safety.sh
. "$ROOT/tests/herdr-test-safety.sh"
fm_live_gate default-on FM_TEST_HERDR_PROJECTION_RELAUNCH herdr jq
TASK_TMP=$(fm_test_tmproot fm-herdr-relaunch)
export HERDR_LAB_HELPER=${HERDR_LAB_HELPER:-$ROOT/bin/fm-herdr-lab.sh}
export FM_HERDR_LAB_STATE_DIR=$TASK_TMP/lab-state
HERDR_LAB_SESSION=$("$HERDR_LAB_HELPER" name "${FM_TEST_HERDR_LAB_LABEL:-projection-relaunch}")
export HERDR_LAB_SESSION
export ORIGINAL_PATH=$PATH
cleanup() {
  local result=$?
  trap - EXIT
  if [ -n "${LOCK_PID:-}" ]; then
    : > "$TASK_TMP/release"
    wait "$LOCK_PID" || result=1
  fi
  if [ -n "${CONTROL_PID:-}" ]; then wait "$CONTROL_PID" || true; fi
  PATH="$ORIGINAL_PATH" herdr_test_fleet "$HERDR_LAB_HELPER" teardown "$HERDR_LAB_SESSION" || result=1
  fm_test_cleanup
  exit "$result"
}
trap cleanup EXIT
# Route signals through the ordered lab teardown before lib.sh removes scratch.
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
trap 'exit 131' QUIT
herdr_test_fleet "$HERDR_LAB_HELPER" provision "$HERDR_LAB_SESSION"
lab() { PATH="$ORIGINAL_PATH" herdr_test_fleet "$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" "$@"; }
lab status --json | jq -er 'select(.server.running == true) | "Herdr " + .client.version'
export HERDR_SESSION=$HERDR_LAB_SESSION
export TMPDIR=$TASK_TMP/temp
mkdir -p "$TMPDIR"
unset HERDR_PANE_ID HERDR_WORKSPACE_ID HERDR_TAB_ID HERDR_ENV HERDR_SOCKET_PATH
export FM_HOME=$TASK_TMP/lab-home-${HERDR_LAB_SESSION##*-}
mkdir -p "$TASK_TMP/lab-bin" "$FM_HOME/state" "$FM_HOME/config" "$FM_HOME/data/repro" "$TASK_TMP/project" "$TASK_TMP/wt"
printf 'manual\n' > "$FM_HOME/config/backlog-backend"
git -C "$TASK_TMP/project" init -q
git -C "$TASK_TMP/project" config user.name Tests
git -C "$TASK_TMP/project" config user.email tests@example.invalid
printf 'fixture\n' > "$TASK_TMP/project/README.md"
git -C "$TASK_TMP/project" add README.md
git -C "$TASK_TMP/project" -c user.name=Tests -c user.email=tests@example.invalid diff --cached --quiet || git -C "$TASK_TMP/project" -c user.name=Tests -c user.email=tests@example.invalid commit -qm initial
if [ ! -e "$TASK_TMP/wt/.git" ]; then git clone -q "$TASK_TMP/project" "$TASK_TMP/wt"; fi
git -C "$TASK_TMP/wt" config user.name Tests
git -C "$TASK_TMP/wt" config user.email tests@example.invalid
printf '# Task\n## Captain\x27s intent\nExercise relaunch.\n## Firstmate spec\nKeep projection.\n' > "$FM_HOME/data/repro/brief.md"
cat > "$TASK_TMP/lab-bin/herdr" <<'EOF'
#!/usr/bin/env bash
set -eu
args=("$@")
n=${#args[@]}
if [ "$n" -ge 2 ] && [ "${args[n-2]}" = --session ] && [ "${args[n-1]}" = "$HERDR_LAB_SESSION" ]; then unset 'args[n-1]' 'args[n-2]'; fi
if [ "${1:-} ${2:-}" = 'session list' ] && [ -n "${RELAY_LOCK_PROBE:-}" ]; then
  : > "$RELAY_LOCK_PROBE"
fi
exec env HERDR_SESSION="$HERDR_TEST_FLEET_SESSION" PATH="$ORIGINAL_PATH" "$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" "${args[@]}"
EOF
cat > "$TASK_TMP/lab-bin/codex" <<'EOF'
#!/usr/bin/env bash
: # No harness prompt or credentials; exercise real endpoint placement only.
EOF
chmod +x "$TASK_TMP/lab-bin/herdr" "$TASK_TMP/lab-bin/codex"
export PATH=$TASK_TMP/lab-bin:$PATH
# shellcheck source=bin/fm-wake-lib.sh
. "$ROOT/bin/fm-wake-lib.sh"
. "$ROOT/bin/fm-backend.sh"
fm_backend_source herdr
label=$(fm_backend_herdr_workspace_label)
container=$(fm_backend_herdr_container_ensure "$TASK_TMP/wt")
parent=${container%%$'\t'*}; parent=${parent#*:}
token=$(fm_backend_herdr_projection_journal_create "$FM_HOME/state" repro)
wslabel=$(fm_backend_herdr_projection_workspace_label repro "$token")
fm_backend_herdr_projection_create_task "$TASK_TMP/wt" "$wslabel" fm-repro
ws=$FM_BACKEND_HERDR_PROJECTION_WORKSPACE_ID
tab=$FM_BACKEND_HERDR_PROJECTION_TAB_ID
pane=$FM_BACKEND_HERDR_PROJECTION_PANE_ID
fm_backend_herdr_projection_order_best_effort "$HERDR_SESSION" "$ws" "$label" "$parent"
fm_backend_herdr_projection_journal_bind "$FM_HOME/state/repro.herdr-presentation" repro "$FM_HOME" "$HERDR_SESSION" "$ws" "$tab" "$pane" "$parent" "$label" "$wslabel" fm-repro
cat > "$FM_HOME/state/repro.meta" <<EOF
window=$HERDR_SESSION:$pane
endpoint_task_id=repro
worktree=$TASK_TMP/wt
project=$TASK_TMP/project
harness=codex
kind=ship
mode=local-only
yolo=off
model=default
effort=default
backend=herdr
herdr_session=$HERDR_SESSION
herdr_workspace_id=$ws
herdr_tab_id=$tab
herdr_pane_id=$pane
EOF
cat > "$TASK_TMP/extension.sh" <<'EXTENSION'
fm_spawn_extension() {
  if [ "$1" = launch ]; then
    LAUNCH="export PATH=$(shell_quote "$RELAUNCH_TEST_BIN"):\$PATH; $LAUNCH"
  fi
}
EXTENSION
relaunch() {
  HERDR_SESSION=default RELAUNCH_TEST_BIN="$TASK_TMP/lab-bin" FM_SPAWN_EXTENSION="$TASK_TMP/extension.sh" \
    FM_SPAWN_NO_GUARD=1 FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-spawn.sh" repro --relaunch --harness codex
  local i
  for i in $(seq 1 50); do
    [ "$(fm_backend_agent_state herdr "$(field window)")" != dead ] || return 0
    sleep 0.1
  done
  fail "inert fixture harness did not finish"
}
field() { sed -n "s/^$1=//p" "$FM_HOME/state/repro.meta"; }
if [ "${FM_TEST_ONLY:-}" != relaunch_lock ]; then
lab pane close "$pane"
relaunch
new_ws=$(field herdr_workspace_id)
new_pane=$(field herdr_pane_id)
[ "$new_ws" != "$parent" ] || fail "lost pane relaunched inside the parent's workspace"
[ "$new_pane" != "$pane" ] || fail "lost pane was not replaced"
[ "$(field worktree)" = "$TASK_TMP/wt" ] || fail "relaunch changed the worktree"
fm_backend_herdr_projection_journal_snapshot "$FM_HOME/state/repro.herdr-presentation" repro
[ "$FM_BACKEND_HERDR_JOURNAL_WORKSPACE_ID" = "$new_ws" ] || fail "journal did not follow projection"
pass "real Herdr relaunch: a lost endpoint regains its own projected space"
relaunch
[ "$(field herdr_pane_id)" = "$new_pane" ] || fail "context handoff replaced a correctly projected endpoint"
pass "real Herdr relaunch: a surviving projection keeps its exact endpoint"
# Model the incident's already-flat metadata while retaining its old journal.
lab pane close "$new_pane"
flat=$(lab tab create --workspace "$parent" --cwd "$TASK_TMP/wt" --label fm-repro --no-focus)
flat_tab=$(printf '%s' "$flat" | jq -r '.result.tab.tab_id')
flat_pane=$(printf '%s' "$flat" | jq -r '.result.root_pane.pane_id')
python3 - "$FM_HOME/state/repro.meta" "$HERDR_SESSION" "$parent" "$flat_tab" "$flat_pane" <<'PYTHON'
import sys
p,session,ws,tab,pane=sys.argv[1:]
values={'window':session+':'+pane,'herdr_workspace_id':ws,'herdr_tab_id':tab,'herdr_pane_id':pane}
rows=open(p).read().splitlines()
open(p,'w').write(''.join(k+'='+values.get(k,v)+'\n' for k,v in (r.split('=',1) for r in rows)))
PYTHON
relaunch
[ "$(field herdr_workspace_id)" != "$parent" ] || fail "already-flat task stayed in the parent"
[ "$(fm_backend_herdr_pane_agent_state "$HERDR_SESSION" "$flat_pane")" = dead ] || fail "old flat pane survived"
pass "real Herdr relaunch: an already-flat task regains its own space"
fi

# A token-free Codex stand-in running in a real pane accepts the lifecycle
# command and records each incarnation. Herdr supplies the pane and process
# identity for both the old worker and its successor.
RELAY_LOG="$TASK_TMP/agent.log"
cat > "$TASK_TMP/agent.py" <<'PYTHON'
import os
import sys

prompt = "\033[2J\033[H"
if len(sys.argv) > 2:
    prompt += "esc to interrupt\n"
with open(sys.argv[1], "a") as log:
    print("start", os.getpid(), file=log)
while True:
    if input(prompt + "\u203a ") == "/quit":
        with open(sys.argv[1], "a") as log:
            print("stop", os.getpid(), file=log)
        break
PYTHON
cat > "$TASK_TMP/lab-bin/codex" <<EOF
#!/usr/bin/env bash
[ -t 0 ] && [ -t 1 ] || exit 0
exec -a codex python3 $(printf '%q' "$TASK_TMP/agent.py") $(printf '%q' "$RELAY_LOG") "\$@"
EOF
pane=$(field herdr_pane_id)
fm_backend_herdr_send_text_line "$HERDR_SESSION:$pane" "$(printf '%q' "$TASK_TMP/lab-bin/codex")"
wait_starts() {
  local i
  for i in $(seq 1 100); do
    if [ -f "$RELAY_LOG" ] && [ "$(grep -c '^start ' "$RELAY_LOG")" = "$1" ]; then
      return 0
    fi
    sleep 0.1
  done
  fail "expected $1 stand-in starts: $(cat "$RELAY_LOG")"
}
wait_starts 1
lab pane report-agent "$pane" --source projection-relaunch --agent codex --state idle >/dev/null
target="$HERDR_SESSION:$pane"
[ "$(fm_backend_agent_state herdr "$target")" = alive ] || fail "fixture agent must be alive"
lock=$(fm_backend_herdr_presentation_session_lock_path "$HERDR_SESSION")
hold_lock() {
  rm -f -- "$TASK_TMP/held" "$TASK_TMP/release"
  (
    fm_lock_try_acquire "$lock" || exit 1
    : > "$TASK_TMP/held"
    for _ in $(seq 1 1200); do
      [ ! -e "$TASK_TMP/release" ] || break
      sleep 0.1
    done
    fm_lock_release "$lock"
  ) &
  LOCK_PID=$!
  for _ in $(seq 1 50); do
    [ ! -e "$TASK_TMP/held" ] || return 0
    sleep 0.1
  done
  fail "could not hold the session presentation lock"
}
release_lock() {
  : > "$TASK_TMP/release"
  wait "$LOCK_PID"
  LOCK_PID=
}
relay_note="$FM_HOME/data/repro/relay-note"
inbox="$FM_HOME/state/repro.inbox"
mkdir -p "$inbox"
printf '%s\n' 'Keep the existing work.' > "$relay_note"
printf '%s\n' 'Steer pending for successor.' > "$inbox/001.msg"
cp "$relay_note" "$TASK_TMP/note.before"
cp "$inbox/001.msg" "$TASK_TMP/inbox.before"
cp "$FM_HOME/state/repro.meta" "$TASK_TMP/meta.before"
cp "$FM_HOME/state/repro.herdr-presentation" "$TASK_TMP/presentation.before"
cp "$FM_HOME/data/repro/brief.md" "$TASK_TMP/brief.before"
cp "$RELAY_LOG" "$TASK_TMP/agent.before"

control_relaunch() {
  RELAUNCH_TEST_BIN="$TASK_TMP/lab-bin" FM_SPAWN_EXTENSION="$TASK_TMP/extension.sh" \
    FM_CONTROL_EXIT_WAIT=5 FM_CONTROL_LAUNCH_WAIT=10 FM_SPAWN_NO_GUARD=1 FM_ROOT_OVERRIDE="$ROOT" \
    "$ROOT/bin/fm-control.sh" repro relaunch --note-file "$relay_note"
}
assert_old_worker_intact() {
  cmp "$TASK_TMP/agent.before" "$RELAY_LOG" || fail "old agent was stopped before the lock was acquired"
  [ "$(fm_backend_agent_state herdr "$target")" = alive ] || fail "old agent is no longer alive"
  cmp "$TASK_TMP/meta.before" "$FM_HOME/state/repro.meta" || fail "task changed owners while the lock was held"
  cmp "$TASK_TMP/presentation.before" "$FM_HOME/state/repro.herdr-presentation" || fail "panel binding changed while the lock was held"
  cmp "$TASK_TMP/brief.before" "$FM_HOME/data/repro/brief.md" || fail "brief changed before acquisition"
  cmp "$TASK_TMP/note.before" "$relay_note" || fail "handoff note changed"
  cmp "$TASK_TMP/inbox.before" "$inbox/001.msg" || fail "inbox message changed"
}
hold_lock
expiry_rc=0
control_relaunch > "$TASK_TMP/expiry.log" 2>&1 || expiry_rc=$?
[ "$(cat "$lock/pid")" = "$LOCK_PID" ] || fail "the lock holder expired before the relaunch returned"
[ "$expiry_rc" -eq 75 ] || fail "relaunch did not defer while the session lock was held: rc=$expiry_rc $(cat "$TASK_TMP/expiry.log")"
grep -Fq 'deferred: Herdr relaunch could not acquire its presentation lock' "$TASK_TMP/expiry.log" || fail "relaunch failed before lock contention: $(cat "$TASK_TMP/expiry.log")"
assert_old_worker_intact
release_lock
pass "real Herdr relaunch: lock expiry preserves the old worker, exact binding, note and inbox"

hold_lock
RELAY_LOCK_PROBE="$TASK_TMP/probe" control_relaunch > "$TASK_TMP/retry.log" 2>&1 &
CONTROL_PID=$!
for _ in $(seq 1 100); do
  [ ! -f "$TASK_TMP/probe" ] || break
  kill -0 "$CONTROL_PID" 2>/dev/null || fail "retry failed before probing the session: $(cat "$TASK_TMP/retry.log")"
  sleep 0.1
done
[ -f "$TASK_TMP/probe" ] || fail "retry did not attempt to resolve the presentation lock"
[ "$(cat "$lock/pid")" = "$LOCK_PID" ] || fail "contending lock was lost before release"
assert_old_worker_intact
release_lock
wait "$CONTROL_PID" || fail "retry did not replace the agent: $(cat "$TASK_TMP/retry.log")"
CONTROL_PID=
wait_starts 2
awk 'NR == 1 { old = $2; valid = ($1 == "start") }
  NR == 2 { valid = valid && $1 == "stop" && $2 == old }
  NR == 3 { valid = valid && $1 == "start" && $2 != old }
  END { exit !(NR == 3 && valid) }' "$RELAY_LOG" || fail "expected exactly one owner replacement: $(cat "$RELAY_LOG")"
[ "$(field window)" = "$target" ] || fail "retry changed the projected endpoint"
[ "$(fm_backend_agent_state herdr "$target")" = alive ] || fail "successor is not alive"
[ ! -e "$lock" ] && [ ! -L "$lock" ] || fail "retry leaked the session lock"
grep -Fq 'Keep the existing work.' "$FM_HOME/data/repro/launch-brief.md" || fail "successor did not inherit the note"
cmp "$TASK_TMP/inbox.before" "$inbox/001.msg" || fail "successor did not inherit the inbox"
pass "real Herdr relaunch: releasing the lock within the retry replaces exactly one owner on the same panel"
