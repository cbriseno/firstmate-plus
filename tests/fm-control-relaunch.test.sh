#!/usr/bin/env bash
# fm-control.sh relaunch: the transactional replace-the-agent verb.
#
# Relaunch is the only control verb that changes durable records, so these
# tests pin the transaction itself, hermetically (stubbed session provider, no
# real agent):
#   1. A same-harness relaunch keeps every identity axis and reuses the SAME
#      endpoint and worktree - it replaces an agent, it never forks a task.
#   2. A harness switch is one ordinary relaunch: the record follows, the
#      previous harness's per-task wiring is cleared, and profile axes chosen
#      for the old harness do not silently carry to the new one.
#   3. The progress note is required where the replacement needs it, lands in
#      the instructions the replacement reads, and never rewrites a charter.
#   4. A refusal before the agent is stopped changes nothing.
#   5. A launch failure after the agent is stopped keeps the prior record,
#      reports the concrete state, and preserves the work.
#   6. fm-spawn --relaunch refuses on its own: a live agent, a contradicting
#      flag, an extra positional, or a backend that cannot prove the previous
#      agent exited.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-control-lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-trace-context-lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-tasks-axi-lib.sh"

CONTROL="$ROOT/bin/fm-control.sh"
SPAWN="$ROOT/bin/fm-spawn.sh"
PROMOTE="$ROOT/bin/fm-promote.sh"
BRIEF="$ROOT/bin/fm-brief.sh"
X_LINK="$ROOT/bin/fm-x-link.sh"
TMP_ROOT=$(fm_test_tmproot fm-control-relaunch)
TASK_TMPS=()

relaunch_cleanup() {
  local d
  for d in "${TASK_TMPS[@]:-}"; do
    [ -n "$d" ] && fm_test_remove_tree "$d"
  done
  fm_test_cleanup
}
trap relaunch_cleanup EXIT

# The same lifecycle-modelling tmux stub as tests/fm-control.test.sh: the
# harness's exit command stops the agent, and a launch-brief literal starts the
# harness named in `becomes`.
make_tmux_stub() {  # <dir>
  local fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
D=$FM_FAKE_DIR
fixture_home="$D/../home"
case "${1:-}" in
  send-keys)
    shift
    literal=0
    while [ $# -gt 0 ]; do
      case "$1" in
        -t) shift 2 ;;
        -l) literal=1; shift ;;
        *) break ;;
      esac
    done
    payload=${1:-}
    if [ "$literal" = 1 ]; then
      case "$payload" in
        ". '"*"'") staged=${payload#". '"}; staged=${staged%"'"}; [ ! -f "$staged" ] || payload=$(cat "$staged") ;;
      esac
      printf '%s\n' "$payload" >> "$D/literal"
      case "$payload" in
        /exit|/quit)
          printf 'zsh' > "$D/command"
          if [ -x "$D/on-exit" ]; then "$D/on-exit" || exit 1; fi
          if [ -f "$D/plan-on-exit" ]; then
            cp "$D/plan-on-exit" "$fixture_home/data/work-structure.json" || exit 1
          fi
          [ -z "${FM_FAKE_EXIT_TRANSPORT_FAIL_AFTER_STOP:-}" ] || exit 1
          ;;
        *'encode launch-brief'* | *'Firstmate operational input waiting: read'*)
          cat "$D/becomes" > "$D/command"
          printf 'started\n' >> "$D/launches"
          [ -z "${FM_FAKE_LAUNCH_TRANSPORT_FAIL_AFTER_START:-}" ] || exit 1
          ;;
      esac
    else
      printf '%s\n' "$payload" >> "$D/keys"
      case "$payload" in
        'export GOTMPDIR='*)
          if [ -n "${FM_FAKE_TRACE_PREPARE:-}" ]; then
            : > "$FM_FAKE_TRACE_PREPARE"
            while [ ! -e "$FM_FAKE_TRACE_RELEASE" ] \
              && kill -0 "${FM_TEST_SUITE_PID:-}" 2>/dev/null; do /bin/sleep 0.01; done
          fi
          ;;
        'export TRACEPARENT='*)
          [ -z "${FM_FAKE_TRACE_EXPORTED:-}" ] || : > "$FM_FAKE_TRACE_EXPORTED"
          ;;
      esac
    fi
    exit 0 ;;
  display-message)
    for a in "$@"; do
      case "$a" in
        *cursor_y*) printf '1\n'; exit 0 ;;
        *pane_current_command*)
          if [ -f "$D/recover-on-note" ]; then
            id=$(cat "$D/recover-on-note")
            [ ! -s "$fixture_home/data/$id/progress-notes.md" ] || printf 'claude' > "$D/command"
          fi
          cat "$D/command"; printf '\n'; exit 0 ;;
        *pane_current_path*)
          if [ -n "${FM_FAKE_CWD_RACE_READY:-}" ]; then
            : > "$FM_FAKE_CWD_RACE_READY"
            while [ ! -e "$FM_FAKE_CWD_RACE_READY.release" ] \
              && kill -0 "${FM_TEST_SUITE_PID:-}" 2>/dev/null; do /bin/sleep 0.01; done
          fi
          cat "$D/cwd"; printf '\n'; exit 0 ;;
      esac
    done
    printf 'fakepane\n'; exit 0 ;;
  capture-pane)
    [ -z "${FM_FAKE_COMPOSER_READ_FAIL:-}" ] || exit 1
    # A completed fake launch has a running harness, not a blank startup
    # screen. Otherwise the instant sleep stub spins for the full window.
    if [ -n "${FM_STARTUP_DIALOGS_ALERT_ID:-}" ] && [ -s "$D/launches" ]; then
      printf 'active\n' >> "$D/startup-reads"
      printf 'Working (esc to interrupt)\n'
      exit 0
    fi
    if [ -s "$D/composer" ]; then
      printf '╭────╮\n│ %s  │\n╰────╯\n' "$(cat "$D/composer")"
    else
      printf '╭────╮\n│    │\n╰────╯\n'
    fi
    exit 0 ;;
  list-windows)
    # The three shapes real tmux answers a per-session inventory with. The
    # first two are DEFINITIVE and classify `missing`; the third is not and
    # classifies `unreadable`.
    if [ -f "$D/server-dead" ]; then
      echo 'no server running on /tmp/tmux-1000/default' >&2
      exit 1
    fi
    if [ -f "$D/session-missing" ]; then
      echo "can't find session: $(cat "$D/session-name")" >&2
      exit 1
    fi
    if [ -f "$D/inventory-broken" ]; then
      echo 'lost server' >&2
      exit 1
    fi
    [ -f "$D/windows" ] && cat "$D/windows"; exit 0 ;;
  kill-window) : > "$D/windows"; exit 0 ;;
  new-session)
    # Nothing in the relaunch path may ever create a session; recording the
    # call is how a refusal test proves that.
    shift
    ses=
    while [ $# -gt 0 ]; do
      case "$1" in
        -s) ses=${2:-}; shift 2 ;;
        *) shift ;;
      esac
    done
    printf '%s\n' "$ses" >> "$D/created-sessions"
    exit 0 ;;
  new-window)
    # Model the one thing an endpoint re-creation depends on: the window now
    # appears in the session inventory, so the very next agent-state read stops
    # answering `missing`. Echo a stable window id the way the real -P -F does.
    shift
    name=
    while [ $# -gt 0 ]; do
      case "$1" in
        -n) name=${2:-}; shift 2 ;;
        -c|-t) shift 2 ;;
        *) shift ;;
      esac
    done
    printf '%s\n' "$name" >> "$D/windows"
    printf '%s\n' "$name" >> "$D/created-windows"
    printf '@9\n'
    exit 0 ;;
esac
exit 0
SH
  chmod +x "$fb/tmux"
  cat > "$fb/sleep" <<'SH'
#!/usr/bin/env bash
[ -z "${FM_FAKE_LOCK_WAITING:-}" ] || : > "$FM_FAKE_LOCK_WAITING"
exit 0
SH
  chmod +x "$fb/sleep"
}

# new_case <name> [id] -> echoes a case dir with a live claude ship task.
new_case() {
  local id=${2:-t1} dir="$TMP_ROOT/$1-$RANDOM"
  mkdir -p "$dir/home/state" "$dir/home/data" "$dir/fake"
  : > "$dir/fake/literal"
  : > "$dir/fake/keys"
  printf 'claude' > "$dir/fake/command"
  printf 'claude' > "$dir/fake/becomes"
  printf '%s\n' "fm-$id" > "$dir/fake/windows"
  printf '%s' fmses > "$dir/fake/session-name"
  make_tmux_stub "$dir"
  printf '%s\n' "$dir"
}

# add_ship_task <case-dir> <id> [harness] [session]
add_ship_task() {
  local dir=$1 id=$2 harness=${3:-claude} ses=${4:-fmses}
  local home="$dir/home" proj="$dir/proj" wt="$dir/wt"
  fm_git_worktree "$proj" "$wt" "task-$id"
  mkdir -p "$home/data/$id"
  cat > "$home/data/$id/brief.md" <<EOF
# Task
## Captain's intent
Exercise relaunch behavior for $id.

## Firstmate spec
Preserve the task while replacing its agent process.
EOF
  {
    echo "window=$ses:fm-$id"
    echo "endpoint_task_id=$id"
    echo "worktree=$wt"
    echo "project=$proj"
    echo "harness=$harness"
    echo "kind=ship"
    echo "mode=no-mistakes"
    echo "yolo=off"
    echo "tasktmp=/tmp/fm-$id"
    echo "model=default"
    echo "effort=default"
  } > "$home/state/$id.meta"
  printf '%s\n' "fm-$id" > "$dir/fake/windows"
  printf '%s' "$ses" > "$dir/fake/session-name"
  printf '%s' "$wt" > "$dir/fake/cwd"
  TASK_TMPS+=("/tmp/fm-$id")
}

recorded_launch() {  # <case-dir>: the replacement follows the prior exit command
  fm_test_launch_payload "$(tail -n 1 "$1/fake/literal")"
}

run_control() {  # <case-dir> <args...>
  local dir=$1; shift
  run_control_fixture "$dir" "$CONTROL" "$@"
}

run_control_fixture() {  # <case-dir> <command> <args...>
  local dir=$1; shift
  # A claude spawn pre-registers workspace trust in the launching user's own
  # store (bin/fm-claude-trust.sh), and a relaunch reaches it through fm-control.sh, so this runs against a throwaway HOME;
  # without it this suite would write the developer's real ~/.claude.json.
  mkdir -p "$dir/user-home"
  env -u HERDR_ENV -u HERDR_PANE_ID -u HERDR_SESSION -u HERDR_SOCKET_PATH \
    -u HERDR_TAB_ID -u HERDR_WORKSPACE_ID \
    PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
    HOME="$dir/user-home" CLAUDE_CONFIG_DIR='' \
    FM_SPAWN_NO_GUARD=1 GROK_HOME="$dir/grokhome" \
    FM_CONTROL_POLL=0.01 FM_CONTROL_EXIT_WAIT=0.05 FM_CONTROL_LAUNCH_WAIT=0.05 \
    FM_REAL_GIT="${FM_REAL_GIT:-}" FM_FAKE_GIT_FAILURE="${FM_FAKE_GIT_FAILURE:-}" \
    FM_REAL_MV="${FM_REAL_MV:-}" FM_FAKE_COMPLETE_JOURNAL_MV_FAIL="${FM_FAKE_COMPLETE_JOURNAL_MV_FAIL:-}" \
    FM_FAKE_META_PUBLISH_MV_FAIL="${FM_FAKE_META_PUBLISH_MV_FAIL:-}" \
    FM_FAKE_TRACE_PREPARE="${FM_FAKE_TRACE_PREPARE:-}" \
    FM_FAKE_TRACE_RELEASE="${FM_FAKE_TRACE_RELEASE:-}" \
    FM_FAKE_META_WRITER_READY="${FM_FAKE_META_WRITER_READY:-}" \
    FM_FAKE_TRACE_EXPORTED="${FM_FAKE_TRACE_EXPORTED:-}" \
    "$@" 2>&1
}

run_spawn() {  # <case-dir> <args...>
  local dir=$1; shift
  # A claude spawn pre-registers workspace trust in the launching user's own
  # store (bin/fm-claude-trust.sh), so it runs against a throwaway HOME;
  # without it this suite would write the developer's real ~/.claude.json.
  mkdir -p "$dir/user-home"
  env -u HERDR_ENV -u HERDR_PANE_ID -u HERDR_SESSION -u HERDR_SOCKET_PATH \
    -u HERDR_TAB_ID -u HERDR_WORKSPACE_ID \
    PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
    HOME="$dir/user-home" CLAUDE_CONFIG_DIR='' \
    FM_SPAWN_NO_GUARD=1 GROK_HOME="$dir/grokhome" \
    "$SPAWN" "$@" 2>&1
}

meta_field() {  # <case-dir> <id> <key>
  grep "^$3=" "$1/home/state/$2.meta" | tail -1 | cut -d= -f2-
}

journal_field() {  # <case-dir> <id> <key>
  grep "^$3=" "$1/home/state/$2.control-relaunch" | tail -1 | cut -d= -f2-
}

make_git_failure_stub() {  # <case-dir>
  cat > "$1/fakebin/git" <<'SH'
#!/usr/bin/env bash
case "${FM_FAKE_GIT_FAILURE:-}:$*" in
  head:*' rev-parse --verify HEAD'|head:*' symbolic-ref -q HEAD') exit 128 ;;
  status:*' status --porcelain') exit 128 ;;
esac
exec "$FM_REAL_GIT" "$@"
SH
  chmod +x "$1/fakebin/git"
}

make_mv_failure_stub() {  # <case-dir>
  cat > "$1/fakebin/mv" <<'SH'
#!/usr/bin/env bash
if [ -n "${FM_FAKE_COMPLETE_JOURNAL_MV_FAIL:-}" ]; then
  for path in "$@"; do
    if [ -f "$path" ] && grep -Fqx 'phase=complete' "$path"; then
      exit 1
    fi
  done
fi
if [ -n "${FM_FAKE_META_PUBLISH_MV_FAIL:-}" ]; then
  for path in "$@"; do
    [ "$path" != "$FM_FAKE_META_PUBLISH_MV_FAIL" ] || exit 1
  done
fi
source_path=
target_path=
for path in "$@"; do
  source_path=$target_path
  target_path=$path
done
if [ -n "${FM_FAKE_META_WRITER_TARGET:-}" ] \
   && [ "$target_path" = "$FM_FAKE_META_WRITER_TARGET" ] \
   && grep -q '^x_request=' "$source_path" 2>/dev/null; then
  : > "$FM_FAKE_META_WRITER_READY"
  while [ ! -e "$FM_FAKE_META_WRITER_RELEASE" ]; do /bin/sleep 0.01; done
fi
exec "$FM_REAL_MV" "$@"
SH
  chmod +x "$1/fakebin/mv"
}

make_rm_failure_stub() {  # <case-dir>
  cat > "$1/fakebin/rm" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  if [ -n "${FM_FAKE_RM_FAIL_PATH:-}" ] && [ "$arg" = "$FM_FAKE_RM_FAIL_PATH" ]; then
    exit 1
  fi
done
exec "$FM_REAL_RM" "$@"
SH
  chmod +x "$1/fakebin/rm"
}

# Give a case home a real backlog carrying <id>, so the relaunch path's paired
# backlog transition (bin/fm-backlog-transition-lib.sh) is live rather than
# skipped for want of a backlog file.
seed_backlog() {  # <case-dir> <id> <queued|in_flight>
  local dir=$1 id=$2 want=$3 file="$1/home/data/backlog.md"
  printf '%s\n' '# Backlog' '' '## In flight' '' '## Queued' '' '## Done' > "$file"
  tasks-axi add "$id" "relaunch fixture task" --kind ship --file "$file" >/dev/null
  [ "$want" != in_flight ] || tasks-axi start "$id" --file "$file" >/dev/null
}

backlog_state() {  # <case-dir> <id>
  tasks-axi show "$2" --file "$1/home/data/backlog.md" 2>/dev/null |
    sed -n 's/^  state: *//p' | head -1
}

# Shadow tasks-axi so every `start` fails and every other verb is real. A
# relaunch that re-reads the row before acting never calls it; one that assumes
# it must re-run the transition trips over it.
break_tasks_axi_start() {  # <case-dir>
  local dir=$1 real
  real=$(command -v tasks-axi)
  cat > "$dir/fakebin/tasks-axi" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = start ]; then
  echo 'error: "start refused"' >&2
  exit 1
fi
exec "$real" "\$@"
SH
  chmod +x "$dir/fakebin/tasks-axi"
}

# --- 1. same-harness relaunch -----------------------------------------------

test_automatic_relaunch_refuses_a_live_agent() {
  local dir out rc=0
  dir=$(new_case automatic-live auto-live)
  mkdir -p "$dir/wt" "$dir/proj" "$dir/home/data/auto-live"
  printf '%s' "$dir/wt" > "$dir/fake/cwd"
  printf 'window=fmses:fm-auto-live\nendpoint_task_id=auto-live\nworktree=%s\nproject=%s\nharness=claude\nkind=ship\n' \
    "$dir/wt" "$dir/proj" > "$dir/home/state/auto-live.meta"
  printf 'working: still running\n' > "$dir/home/state/auto-live.status"
  out=$(run_control "$dir" auto-live relaunch --if-dead --note 'continue') || rc=$?
  expect_code 1 "$rc" 'automatic relaunch must refuse a live agent'
  assert_contains "$out" 'no longer confirmed dead' 'the refusal must name the recovered agent'
  [ ! -s "$dir/fake/literal" ] || fail 'automatic relaunch sent input to the live agent'
  printf 'zsh' > "$dir/fake/command"
  printf 'window=fmses:fm-auto-live\nendpoint_task_id=auto-live\nworktree=%s\nproject=%s\nharness=claude\nkind=host\n' \
    "$dir/wt" "$dir/proj" > "$dir/home/state/auto-live.meta"
  printf 'blocked [key=prior]: earlier obstacle\ndone: completed\n' > "$dir/home/state/auto-live.status"
  rc=0
  out=$(run_control "$dir" auto-live relaunch --if-dead --note 'continue') || rc=$?
  expect_code 1 "$rc" 'automatic relaunch must refuse a completed host task'
  assert_contains "$out" 'no longer eligible' 'the terminal status must take precedence'
  pass 'automatic relaunch leaves a recovered agent running'
}

test_automatic_relaunch_refuses_agent_recovered_after_gate() {
  local dir out rc=0
  dir=$(new_case automatic-recovered auto-race)
  mkdir -p "$dir/proj" "$dir/home/data/auto-race/work"
  printf '%s' "$dir/home/data/auto-race/work" > "$dir/fake/cwd"
  printf 'zsh' > "$dir/fake/command"
  printf 'auto-race' > "$dir/fake/recover-on-note"
  printf 'window=fmses:fm-auto-race\nendpoint_task_id=auto-race\nworktree=%s\nproject=%s\nharness=claude\nkind=host\n' \
    "$dir/home/data/auto-race/work" "$dir/proj" > "$dir/home/state/auto-race.meta"
  printf 'original instructions\n' > "$dir/home/data/auto-race/brief.md"
  printf 'working: still running\n' > "$dir/home/state/auto-race.status"
  out=$(run_control "$dir" auto-race relaunch --if-dead --note 'continue') || rc=$?
  expect_code 1 "$rc" 'automatic relaunch must refuse an agent recovered after its first check'
  assert_contains "$out" 'no longer confirmed dead' 'the later refusal must name the recovered agent'
  [ ! -s "$dir/fake/literal" ] || fail 'automatic relaunch sent input after recovery'
  [ "$(cat "$dir/home/data/auto-race/brief.md")" = 'original instructions' ] || fail 'refusal changed the brief'
  pass 'automatic relaunch preserves an agent recovered after the gate'
}

test_same_harness_relaunch_keeps_identity_and_reuses_the_endpoint() {
  local dir out rc gen_before gen_after
  dir=$(new_case same rl1)
  add_ship_task "$dir" rl1 claude
  gen_before=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" rl1)
  printf 'busy_gen=%s\n' "$gen_before" >> "$dir/home/state/rl1.meta"
  out=$(run_control "$dir" rl1 relaunch --note "stopped mid-refactor"); rc=$?
  expect_code 0 "$rc" "a same-harness relaunch should succeed"$'\n'"$out"
  assert_contains "$out" "relaunched rl1 harness=claude from=claude" "the outcome should name the transition"
  [ "$(meta_field "$dir" rl1 window)" = "fmses:fm-rl1" ] \
    || fail "the endpoint must be reused, not recreated"
  [ "$(meta_field "$dir" rl1 worktree)" = "$dir/wt" ] \
    || fail "the worktree must be reused, not reallocated"
  [ "$(meta_field "$dir" rl1 kind)" = ship ] || fail "kind must survive the relaunch"
  [ "$(meta_field "$dir" rl1 project)" = "$dir/proj" ] || fail "project must survive the relaunch"
  gen_after=$(meta_field "$dir" rl1 busy_gen)
  [ -n "$gen_after" ] && [ "$gen_after" != "$gen_before" ] \
    || fail "a relaunch must arm a fresh busy generation, got '$gen_after'"
  [ "$(journal_field "$dir" rl1 phase)" = complete ] \
    || fail "the transaction journal should end complete"
  assert_grep "/exit" "$dir/fake/literal" "the previous agent should have been exited"
  assert_grep "cd -- '$dir/wt'" "$dir/fake/keys" "the replacement launch must enter the recorded worktree"
  assert_grep "Firstmate operational input waiting: read" "$dir/fake/literal" "the replacement should have been launched"
  pass "fm-control relaunch: a same-harness relaunch replaces the agent in the same endpoint and worktree"
}

test_relaunch_bypasses_new_dispatch_hierarchy() (
  # This fixture uses a disposable clone, not the shared worktree pool.
  fm_git_worktree() {
    fm_git_init_commit "$1"
    fm_git_add_origin "$1" "$1.origin.git"
    git clone -q "$1" "$2"
    git -C "$2" checkout -qb "$3"
  }
  local dir out rc
  dir=$(new_case hierarchy rl-hierarchy)
  add_ship_task "$dir" rl-hierarchy codex
  printf 'tasktmp=%s\n' "$dir/tasktmp" >> "$dir/home/state/rl-hierarchy.meta"
  printf codex > "$dir/fake/command"
  printf codex > "$dir/fake/becomes"
  seed_backlog "$dir" rl-hierarchy in_flight
  cat > "$dir/home/data/work-structure.json" <<'JSON'
{"schema":"fm-work-structure.v1","groups":{},"membership":{},"order":[],"edge_meta":{},"freeze":{"reason":"hold new work","except":[]}}
JSON
  if FM_HOME="$dir/home" bash "$ROOT/bin/fm-tasks-axi.sh" work dispatch-check --task rl-hierarchy >/dev/null 2>&1; then
    fail "fixture must block new dispatch"
  fi
  out=$(run_control "$dir" rl-hierarchy relaunch --note "continue existing work"); rc=$?
  expect_code 0 "$rc" "in-flight replacement must bypass new dispatch hierarchy"$'\n'"$out"
  assert_grep 'encode launch-brief' "$dir/fake/literal" "replacement must start"
  [ "$(backlog_state "$dir" rl-hierarchy)" = in_flight ] || fail "task must remain in flight"
  pass "relaunch continues in-flight work while new dispatch is held"
)

test_spawn_respects_tmpdir() {
  local dir out rc=0 hash
  dir=$(new_case tmpdir tmproot)
  add_ship_task "$dir" tmproot claude
  mkdir -p "$dir/temp space"
  printf zsh > "$dir/fake/command"
  out=$(TMPDIR="$dir/temp space" run_spawn "$dir" tmproot --relaunch --harness claude) || rc=$?
  expect_code 0 "$rc" "relaunch with TMPDIR should succeed"$'\n'"$out"
  [ "$(meta_field "$dir" tmproot tasktmp)" = "$dir/temp space/fm-tmproot" ] || fail 'task temp must use TMPDIR'
  [ -d "$dir/temp space/fm-tmproot/gotmp" ] || fail 'Go temp must be created under TMPDIR'
  hash=$(printf '%s' "$dir/home" | shasum -a 256 | awk '{print $1}')
  [ -d "$dir/temp space/fm-tmproot+$hash" ] || fail 'launch namespace must use TMPDIR'
  mkdir -p "$dir/other"
  printf zsh > "$dir/fake/command"
  out=$(TMPDIR="$dir/other" run_spawn "$dir" tmproot --relaunch --harness claude) || fail "second relaunch failed: $out"
  [ "$(meta_field "$dir" tmproot tasktmp)" = "$dir/temp space/fm-tmproot" ] || fail 'relaunch must retain its existing temp namespace'
  pass 'spawn places both temporary namespaces under TMPDIR'
}

test_relaunch_refuses_before_exit_when_the_composer_holds_pending_text() {
  local dir out rc
  dir=$(new_case pending-exit rl43)
  add_ship_task "$dir" rl43 claude
  printf 'i' > "$dir/fake/composer"

  out=$(run_control "$dir" rl43 relaunch --note "preserve the pending draft"); rc=$?

  expect_code 1 "$rc" "a relaunch must refuse before typing an exit command into pending composer text"
  assert_contains "$out" "composer visibly holds pending text" \
    "the refusal should name the pending composer text"
  [ "$(cat "$dir/fake/command")" = claude ] \
    || fail "a pending composer refusal must leave the old agent running"
  assert_no_grep "/exit" "$dir/fake/literal" \
    "the exit command must not be concatenated onto pending composer text"
  pass "fm-control relaunch: pending composer text refuses before the exit command is typed"
}

test_relaunch_refuses_before_exit_when_the_composer_state_is_unproven() {
  local dir out rc
  dir=$(new_case unproven-exit rl44)
  add_ship_task "$dir" rl44 claude

  out=$(FM_FAKE_COMPOSER_READ_FAIL=1 \
    run_control "$dir" rl44 relaunch --note "preserve on an unreadable composer"); rc=$?

  expect_code 1 "$rc" "a relaunch must refuse before typing an exit command when the composer state cannot be proven empty"
  assert_contains "$out" "not proven empty" \
    "the refusal should name the unproven composer state, not claim pending text"
  assert_not_contains "$out" "visibly holds pending text" \
    "an unreadable composer is not the same claim as observed pending text"
  [ "$(cat "$dir/fake/command")" = claude ] \
    || fail "an unproven composer refusal must leave the old agent running"
  assert_no_grep "/exit" "$dir/fake/literal" \
    "the exit command must not be typed when the composer state is not proven empty"
  pass "fm-control relaunch: an unreadable composer fails safe before the exit command is typed"
}

test_relaunch_from_linked_home_preserves_recorded_worktree() {
  local dir out rc head fetch_head
  dir=$(new_case linked-home rl42)
  add_ship_task "$dir" rl42 claude
  git -C "$dir/proj" worktree add --quiet --detach "$dir/secondmate" HEAD
  sed "s|^project=.*|project=$dir/secondmate|" "$dir/home/state/rl42.meta" > "$dir/linked.meta"
  mv "$dir/linked.meta" "$dir/home/state/rl42.meta"
  printf 'committed task work\n' > "$dir/wt/task.txt"
  git -C "$dir/wt" add task.txt
  git -C "$dir/wt" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm task-work
  head=$(git -C "$dir/wt" rev-parse HEAD)
  printf 'unfinished task work\n' >> "$dir/wt/task.txt"
  fetch_head=$(git -C "$dir/wt" rev-parse --git-path FETCH_HEAD)

  out=$(run_control "$dir" rl42 relaunch --note "continue from linked home"); rc=$?
  if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
    printf '# evidence begin: linked-home relaunch\n'
    printf '$ bin/fm-control.sh rl42 relaunch --note "continue from linked home"\n%s\nexit=%s\n' "$out" "$rc"
    printf 'worker HEAD before=%s after=%s\n' "$head" "$(git -C "$dir/wt" rev-parse HEAD)"
    printf 'saved task metadata:\n'; cat "$dir/home/state/rl42.meta"
    printf 'worker status:\n'; git -C "$dir/wt" status --short
    printf 'preserved task.txt:\n'; cat "$dir/wt/task.txt"
    if [ -e "$fetch_head" ]; then
      printf 'worker FETCH_HEAD:\n'; cat "$fetch_head"
    else
      printf 'worker FETCH_HEAD absent\n'
    fi
    printf '# evidence end\n'
  fi
  expect_code 0 "$rc" "a linked spawning home should relaunch its recorded copy"$'\n'"$out"
  [ "$(meta_field "$dir" rl42 worktree)" = "$dir/wt" ] || fail "relaunch replaced the recorded copy"
  [ "$(meta_field "$dir" rl42 project)" = "$dir/secondmate" ] || fail "relaunch replaced the linked spawning home"
  [ "$(git -C "$dir/wt" rev-parse HEAD)" = "$head" ] || fail "relaunch reset committed task work"
  assert_grep 'unfinished task work' "$dir/wt/task.txt" "relaunch discarded unfinished task work"
  [ ! -e "$fetch_head" ] || fail "relaunch fetched instead of preserving the recorded copy"
  pass "fm-control relaunch: a linked spawning home preserves committed and unfinished work in the recorded copy"
}

test_relaunch_preserves_durable_task_metadata() {
  local dir out rc
  dir=$(new_case durable-meta rl19)
  add_ship_task "$dir" rl19 claude
  {
    printf '%s\n' 'pr=https://github.com/example/repo/pull/19'
    printf '%s\n' 'pr_head=feature/relaunch'
    printf '%s\n' 'x_request=request-19'
    printf '%s\n' 'decisions_reviewed=1'
  } >> "$dir/home/state/rl19.meta"

  out=$(run_control "$dir" rl19 relaunch --note "continuing review work"); rc=$?
  expect_code 0 "$rc" "relaunch should preserve durable metadata"$'\n'"$out"
  [ "$(meta_field "$dir" rl19 pr)" = "https://github.com/example/repo/pull/19" ] \
    || fail "the task PR must survive relaunch"
  [ "$(meta_field "$dir" rl19 pr_head)" = "feature/relaunch" ] \
    || fail "the task PR head must survive relaunch"
  [ "$(meta_field "$dir" rl19 x_request)" = "request-19" ] \
    || fail "the task X request must survive relaunch"
  [ "$(meta_field "$dir" rl19 decisions_reviewed)" = 1 ] \
    || fail "the task decision state must survive relaunch"
  pass "fm-control relaunch: durable task metadata survives replacement launch publication"
}

test_relaunch_serializes_concurrent_durable_metadata_publication() {
  local dir control_pid link_pid rc i=0 wait_limit traceparent prepare launch_release waiting ready release
  dir=$(new_case metadata-race rl28)
  add_ship_task "$dir" rl28 claude
  printf '%s\n' "$$" > "$dir/home/state/.lock"
  printf '%s on\n' "$$" > "$dir/home/state/.trace-context-effective"
  make_mv_failure_stub "$dir"
  prepare="$dir/trace-prepare"
  launch_release="$dir/trace-release"
  waiting="$dir/meta-writer-waiting"
  ready="$dir/meta-writer-ready"
  release="$dir/meta-writer-release"
  FM_REAL_MV=$(command -v mv) \
    FM_FAKE_TRACE_PREPARE="$prepare" \
    FM_FAKE_TRACE_RELEASE="$launch_release" \
    run_control "$dir" rl28 relaunch --note "continue after publication" > "$dir/control.out" &
  control_pid=$!
  wait_limit=$((FM_TEST_STUB_MAX_BLOCK_SECONDS * 20))
  while [ ! -e "$prepare" ] && [ "$i" -lt "$wait_limit" ]; do
    kill -0 "$control_pid" 2>/dev/null || {
      : > "$launch_release"
      wait "$control_pid" 2>/dev/null || true
      fail "relaunch exited before trace delivery: $(cat "$dir/control.out")"
    }
    /bin/sleep 0.05
    i=$((i + 1))
  done
  [ -e "$prepare" ] || {
    : > "$launch_release"
    wait "$control_pid" 2>/dev/null || true
    fail "relaunch did not reach trace delivery within ${FM_TEST_STUB_MAX_BLOCK_SECONDS}s"
  }
  env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" \
    FM_REAL_MV="$(command -v mv)" \
    FM_FAKE_LOCK_WAITING="$waiting" \
    FM_FAKE_META_WRITER_TARGET="$dir/home/state/rl28.meta" \
    FM_FAKE_META_WRITER_READY="$ready" \
    FM_FAKE_META_WRITER_RELEASE="$release" \
    "$X_LINK" rl28 request-28 --carry-count 1 --carry-ts 1700000000 \
      --carry-platform x --carry-max 280 > "$dir/link.out" 2>&1 &
  link_pid=$!
  i=0
  while [ ! -e "$waiting" ] && [ "$i" -lt "$wait_limit" ]; do
    kill -0 "$link_pid" 2>/dev/null || {
      : > "$launch_release"
      : > "$release"
      wait "$link_pid" 2>/dev/null || true
      wait "$control_pid" 2>/dev/null || true
      fail "durable metadata writer exited before its lock wait: $(cat "$dir/link.out")"
    }
    /bin/sleep 0.05
    i=$((i + 1))
  done
  if [ ! -e "$waiting" ] || [ -e "$ready" ]; then
    : > "$launch_release"
    : > "$release"
    wait "$link_pid" 2>/dev/null || true
    wait "$control_pid" 2>/dev/null || true
    fail "a durable metadata writer was not blocked during relaunch delivery within ${FM_TEST_STUB_MAX_BLOCK_SECONDS}s"
  fi
  : > "$launch_release"
  i=0
  while [ ! -e "$ready" ] && [ "$i" -lt "$wait_limit" ]; do
    kill -0 "$link_pid" 2>/dev/null || {
      : > "$release"
      wait "$link_pid" 2>/dev/null || true
      wait "$control_pid" 2>/dev/null || true
      fail "durable metadata writer exited before resuming: $(cat "$dir/link.out")"
    }
    /bin/sleep 0.05
    i=$((i + 1))
  done
  [ -e "$ready" ] || {
    : > "$release"
    wait "$link_pid" 2>/dev/null || true
    wait "$control_pid" 2>/dev/null || true
    fail "durable metadata writer did not resume after relaunch delivery committed within ${FM_TEST_STUB_MAX_BLOCK_SECONDS}s"
  }
  : > "$release"
  wait "$link_pid"; rc=$?
  expect_code 0 "$rc" "concurrent X metadata publication should serialize"$'\n'"$(cat "$dir/link.out")"
  wait "$control_pid"; rc=$?
  expect_code 0 "$rc" "relaunch should complete before serialized metadata publication"$'\n'"$(cat "$dir/control.out")"
  [ "$(meta_field "$dir" rl28 x_request)" = request-28 ] \
    || fail "relaunch erased metadata published concurrently through the X interface"
  [ "$(meta_field "$dir" rl28 x_followups)" = 1 ] \
    || fail "relaunch erased the concurrent follow-up count"
  traceparent=$(meta_field "$dir" rl28 traceparent)
  fm_trace_context_valid "$traceparent" \
    || fail "concurrent metadata publication erased the replacement's trace carrier"
  pass "fm-control relaunch: delivery and concurrent task metadata publication serialize"
}

test_disabled_relaunch_clears_prior_trace_context() {
  local dir out rc
  dir=$(new_case trace-off rl33)
  add_ship_task "$dir" rl33 claude
  printf '%s\n' 'traceparent=00-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-bbbbbbbbbbbbbbbb-01' \
    >> "$dir/home/state/rl33.meta"
  printf '%s\n' "$$" > "$dir/home/state/.lock"
  printf '%s off\n' "$$" > "$dir/home/state/.trace-context-effective"

  out=$(run_control "$dir" rl33 relaunch --note "crossing trace boundary"); rc=$?
  expect_code 0 "$rc" "disabled relaunch should succeed"$'\n'"$out"
  [ -z "$(meta_field "$dir" rl33 traceparent)" ] \
    || fail "disabled relaunch must remove the prior trace carrier from metadata"
  recorded_launch "$dir" | grep -Eq '(^|; )unset TRACEPARENT; .*claude' \
    || fail "disabled relaunch must clear the pane carrier before replacement launch"
  ! recorded_launch "$dir" | grep -Eq '(^|; )export TRACEPARENT=' \
    || fail "disabled relaunch must not export a replacement trace carrier"
  pass "fm-control relaunch: disabling tracing clears metadata and pane context"
}

test_relaunch_appends_the_progress_note_to_the_instructions() {
  local dir out rc brief launch_brief first_line role_line task_line
  dir=$(new_case note rl2)
  add_ship_task "$dir" rl2 claude
  cp "$ROOT/AGENTS.md" "$dir/wt/AGENTS.md"
  mkdir -p "$dir/home/state/rl2.jobs"
  printf '{"state":"running","pid":1234}\n' > "$dir/home/state/rl2.jobs/validation.json"
  out=$(run_control "$dir" rl2 relaunch --note "reproduced the crash in parser.go"); rc=$?
  expect_code 0 "$rc" "relaunch should succeed"$'\n'"$out"
  brief="$dir/home/data/rl2/launch-brief.md"
  assert_grep "Exercise relaunch behavior for rl2." "$brief" "the original instructions must survive"
  assert_grep "## Progress note" "$brief" "the note should be a dated section in the instructions"
  assert_grep "$dir/home/state/rl2.jobs/validation.json: running" "$brief" "the replacement must see the active job record and state"
  assert_grep "reproduced the crash in parser.go" "$brief" "the note text should reach the replacement"
  assert_grep "a paused status for this handoff request" "$brief" "a consumed handoff wait must be explicitly satisfied"
  assert_grep "Do not wait for another handoff request" "$brief" "the replacement must continue without another request"
  assert_grep "other explicit task holds and unresolved decisions" "$brief" "external holds and decisions must survive"
  assert_grep "reproduced the crash in parser.go" "$dir/home/state/rl2.control-relaunch.note" \
    "the note should also be preserved beside the transaction record"
  launch_brief="$dir/home/data/rl2/launch-brief.md"
  first_line=$(sed -n '1p' "$launch_brief")
  [ "$first_line" = '# Current worker role contract' ] ||
    fail "a Firstmate-worktree relaunch did not establish the crewmate identity first"
  role_line=$(grep -n '^# Current worker role contract$' "$launch_brief" | cut -d: -f1)
  task_line=$(grep -n '^# Task$' "$launch_brief" | head -1 | cut -d: -f1)
  [ "$role_line" -lt "$task_line" ] || fail "the relaunched worker identity followed its task content"
  assert_grep "$dir/home/state/rl2.inbox" "$launch_brief" \
    "the Firstmate-worktree relaunch omitted the worker's exact steering inbox"
  assert_grep 'do not reject it as another home' "$launch_brief" \
    "the Firstmate-worktree relaunch did not distinguish its inbox from cross-home state"
  pass "fm-control relaunch: progress and the Firstmate-worktree worker identity reach the replacement"
}

test_relaunch_keeps_each_claude_delivery() {
  local dir home id=rl-delivery owner previous launch first second out
  dir=$(new_case brief-delivery "$id")
  home="$dir/home"
  owner="$ROOT/bin/fm-operational-input.sh"
  add_ship_task "$dir" "$id" claude
  # Retained briefs may already contain many old generated notes. Preserve the
  # exact source bytes for authority receipts while omitting them from launches.
  python3 - "$home/data/$id/brief.md" <<'PYFIXTURE'
import sys
with open(sys.argv[1], 'a') as out:
    for index in range(4):
        out.write('\n## Progress note (2026-12-01T00:00:00Z)\n\n')
        out.write('Continue from this saved progress note; the local copy and every\n')
        out.write('uncommitted change are exactly as the previous worker left them.\n\n')
        out.write('legacy marker %d: ' % index + 'x' * 4096 + '\n')
        out.write('This is the replacement session; the relaunch is already complete.\n')
        out.write('After checking the inbox, continue the pending work from the note.\n')
        out.write('Any earlier wait in this note or a paused status for this handoff request\n')
        out.write('or this relaunch is satisfied by the replacement now running.\n')
        out.write('Do not wait for another handoff request before continuing.\n')
        out.write('Keep all other explicit task holds and unresolved decisions in force.\n')
    out.write('\n# Later task instruction\nPreserve this instruction.\n')
    out.write('```text\n## Progress note (2026-12-01T00:00:00Z)\n\n')
    out.write('Continue from this saved progress note; the local copy and every\n')
    out.write('uncommitted change are exactly as the previous worker left them.\n')
    out.write('quoted example must remain\n')
    out.write('This is the replacement session; the relaunch is already complete.\n')
    out.write('After checking the inbox, continue the pending work from the note.\n')
    out.write('Any earlier wait in this note or a paused status for this handoff request\n')
    out.write('or this relaunch is satisfied by the replacement now running.\n')
    out.write('Do not wait for another handoff request before continuing.\n')
    out.write('Keep all other explicit task holds and unresolved decisions in force.\n```\n')
PYFIXTURE
  cp "$home/data/$id/brief.md" "$dir/source-before"
  # A pre-upgrade record can remain pending without any matching current brief.
  printf 'Original pending body\n\n' > "$dir/old"
  previous=$(FM_STATE_OVERRIDE="$home/state" "$owner" record launch-brief < "$dir/old")
  previous=${previous#*read \'}; previous=${previous%%\'*}
  touch -t 200001010000 "$previous"
  printf 'Distinct pre-upgrade brief\n' > "$home/data/$id/launch-brief.md"

  out=$(run_control "$dir" "$id" relaunch --note 'First handoff marker')
  expect_code 0 "$?" "first replacement failed: $out"
  launch=$(recorded_launch "$dir")
  first=${launch#*"$home/state/operational-inbox/"}; first="$home/state/operational-inbox/${first%%.msg*}.msg"
  FM_HOME="$home" FM_TASK_ID="$id" "$owner" open "$first" > "$dir/first" || fail "could not open the launch record"
  assert_grep 'First handoff marker' "$dir/first" "first reference lost its handoff note"
  touch -t 200001010000 "$first"

  out=$(run_control "$dir" "$id" relaunch --note 'Second handoff marker')
  expect_code 0 "$?" "second replacement failed: $out"
  launch=$(recorded_launch "$dir")
  second=${launch#*"$home/state/operational-inbox/"}; second="$home/state/operational-inbox/${second%%.msg*}.msg"
  [ "$first" != "$second" ] || fail "two launches used the same record"
  FM_HOME="$home" FM_TASK_ID="$id" "$owner" open "$second" > "$dir/second" || fail "could not open the launch record"
  assert_grep 'Second handoff marker' "$dir/second" "replacement reference lost its handoff note"
  assert_grep 'Preserve this instruction.' "$dir/second" "later task instructions must survive"
  ! grep -q 'legacy marker' "$dir/second" || fail "legacy progress notes reached the replacement"
  cmp -s "$dir/source-before" "$home/data/$id/brief.md" || fail "relaunch changed receipt-bound brief bytes"
  printf 'brief size before=%s after=%s bytes\n' "$(wc -c < "$dir/source-before" | tr -d ' ')" "$(wc -c < "$dir/second" | tr -d ' ')"
  assert_grep 'quoted example must remain' "$dir/second" "a fenced example must remain intact"
  [ "$(grep -c '^## Progress note (' "$dir/second")" -eq 2 ] || fail "replacement must contain one current note and its quoted example"
  ! grep -q 'First handoff marker' "$dir/second" || fail "replacement received the previous handoff"
  assert_grep 'First handoff marker' "$home/data/$id/progress-notes.md" "previous handoff must remain recoverable"
  cmp -s "$home/data/$id/launch-brief.md" "$dir/second" || fail "replacement did not read the current expediente"
  FM_HOME="$home" FM_TASK_ID="$id" "$owner" open "$first" > "$dir/replay" || fail "could not open the launch record"
  cmp -s "$dir/first" "$dir/replay" || fail "first reference changed after the second launch"
  FM_HOME="$home" FM_TASK_ID="$id" "$owner" open "$previous" > "$dir/legacy-read" || fail "could not open the launch record"
  cmp -s "$dir/old" "$dir/legacy-read" || fail "pending legacy record changed or expired"
  grep -q -x 'Distinct pre-upgrade brief' "$home/data/$id"/launch-brief.*.md ||
    fail "pre-upgrade brief without a verified match was lost"
  pass "Claude relaunch preserves pending legacy bytes and replays each immutable delivery"
}

test_relaunch_note_inbox_listing_is_safe_on_empty_inbox() {
  local dir out rc brief cmd inbox shell_name status
  dir=$(new_case notelist rl2b)
  add_ship_task "$dir" rl2b claude
  out=$(run_control "$dir" rl2b relaunch --note "resume"); rc=$?
  expect_code 0 "$rc" "relaunch should succeed"$'\n'"$out"
  brief="$dir/home/data/rl2b/launch-brief.md"
  # shellcheck disable=SC2016
  cmd=$(sed -n 's/^`\(find [^`]*\)`.*/\1/p' "$brief" | head -1)
  [ -n "$cmd" ] || fail "the progress note does not give a find-based inbox listing command"
  inbox="$dir/home/state/rl2b.inbox"
  for shell_name in bash zsh; do
    command -v "$shell_name" >/dev/null 2>&1 || continue
    rm -rf "$inbox"
    status=0
    out=$("$shell_name" -c "$cmd" 2>&1) || status=$?
    [ "$status" -eq 0 ] && [ -z "$out" ] || fail "$shell_name: absent inbox listing was not silent success (exit $status): $out"
    mkdir -p "$inbox"
    status=0
    out=$("$shell_name" -c "$cmd" 2>&1) || status=$?
    [ "$status" -eq 0 ] && [ -z "$out" ] || fail "$shell_name: empty inbox listing was not silent success (exit $status): $out"
    : > "$inbox/1000.msg"
    : > "$inbox/999.msg"
    out=$("$shell_name" -c "$cmd" 2>&1 | sed 's#.*/##' | tr '\n' ' ')
    [ "$out" = "999.msg 1000.msg " ] || fail "$shell_name: messages not listed in numeric order: $out"
  done
  pass "fm-control relaunch: the progress note's inbox listing is silent on an empty inbox"
}

test_relaunch_requires_a_note_for_a_ship_task() {
  local dir out rc before
  dir=$(new_case nonote rl3)
  add_ship_task "$dir" rl3 claude
  before=$(cat "$dir/home/data/rl3/brief.md")
  out=$(run_control "$dir" rl3 relaunch); rc=$?
  expect_code 1 "$rc" "a ship relaunch without a note should refuse"
  assert_contains "$out" "requires --note" "the refusal should name the missing note"
  [ "$(cat "$dir/home/data/rl3/brief.md")" = "$before" ] \
    || fail "a refused relaunch must not touch the instructions"
  [ -z "$(cat "$dir/fake/literal")" ] || fail "a refused relaunch must send nothing"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a refused relaunch must not stop the agent"
  pass "fm-control relaunch: a ship task refuses without the progress note its replacement needs"
}

# --- 2. harness switch -------------------------------------------------------

test_harness_switch_moves_the_record_and_clears_prior_wiring() {
  local dir out rc
  dir=$(new_case switch rl4)
  add_ship_task "$dir" rl4 claude
  # A repository-local settings file belongs to the project and survives relaunch.
  mkdir -p "$dir/wt/.claude"
  printf '{"permissions":{"allow":["Bash(*)"]}}\n' > "$dir/wt/.claude/settings.local.json"
  printf '{"hooks":{}}\n' > "$dir/home/state/rl4.claude-settings.json"
  printf 'codex' > "$dir/fake/becomes"
  out=$(run_control "$dir" rl4 relaunch --harness codex --note "switching runtime"); rc=$?
  expect_code 0 "$rc" "a harness switch should succeed"$'\n'"$out"
  assert_contains "$out" "harness=codex from=claude" "the outcome should name both harnesses"
  [ "$(meta_field "$dir" rl4 harness)" = codex ] || fail "the record should follow the switch"
  [ ! -e "$dir/home/state/rl4.claude-settings.json" ] \
    || fail "the previous harness's firstmate-owned settings file must be cleared on a switch"
  assert_grep 'Bash(*)' "$dir/wt/.claude/settings.local.json" \
    "relaunch removed the repository's native local settings"
  assert_grep "codex" "$dir/fake/literal" "the replacement launch should be the new harness"
  [ "$(journal_field "$dir" rl4 from_harness)" = claude ] || fail "the journal should record the origin harness"
  [ "$(journal_field "$dir" rl4 to_harness)" = codex ] || fail "the journal should record the target harness"
  pass "fm-control relaunch: switching harness is one ordinary relaunch, and the old wiring goes with the old agent"
}

test_harness_switch_does_not_carry_the_old_profile_axes() {
  local dir out rc
  dir=$(new_case profile rl5)
  add_ship_task "$dir" rl5 claude
  sed 's/^model=default$/model=opus/; s/^effort=default$/effort=xhigh/' \
    "$dir/home/state/rl5.meta" > "$dir/home/state/rl5.meta.tmp"
  mv "$dir/home/state/rl5.meta.tmp" "$dir/home/state/rl5.meta"
  printf 'codex' > "$dir/fake/becomes"
  out=$(run_control "$dir" rl5 relaunch --harness codex --note "switching runtime"); rc=$?
  expect_code 0 "$rc" "a harness switch should succeed"$'\n'"$out"
  [ "$(meta_field "$dir" rl5 model)" = default ] \
    || fail "a model chosen for the old harness must not carry to a different one"
  [ "$(meta_field "$dir" rl5 effort)" = default ] \
    || fail "an effort chosen for the old harness must not carry to a different one"
  pass "fm-control relaunch: a harness switch resets model and effort unless they are named too"
}


test_prefixed_recorded_harness_requires_explicit_replacement() {
  local dir out rc meta brief
  dir=$(new_case prefixrefuse rl34)
  add_ship_task "$dir" rl34 codex-cli
  printf 'codex-cli' > "$dir/fake/command"
  meta="$dir/home/state/rl34.meta"
  brief="$dir/home/data/rl34/brief.md"
  cp "$meta" "$dir/meta.before"
  cp "$brief" "$dir/brief.before"

  out=$(run_control "$dir" rl34 relaunch --note "continue safely"); rc=$?
  expect_code 1 "$rc" "implicit relaunch from a prefixed command should refuse"
  assert_contains "$out" "original launch command cannot be reconstructed from its recorded basename" \
    "the refusal should name the missing launch identity"
  assert_contains "$out" "would substitute the canonical adapter 'codex'" \
    "the refusal should name the unsafe substitution"
  assert_contains "$out" "Pass an explicit --harness" \
    "the refusal should name the deliberate replacement path"
  cmp -s "$meta" "$dir/meta.before" \
    || fail "a refused prefixed relaunch must leave metadata byte-identical"
  cmp -s "$brief" "$dir/brief.before" \
    || fail "a refused prefixed relaunch must leave instructions byte-identical"
  [ "$(cat "$dir/fake/command")" = codex-cli ] \
    || fail "a refused prefixed relaunch must leave the original agent alive"
  [ -z "$(cat "$dir/fake/literal")" ] && [ -z "$(cat "$dir/fake/keys")" ] \
    || fail "a refused prefixed relaunch must deliver no lifecycle input"
  [ ! -e "$dir/home/state/rl34.control-relaunch" ] \
    || fail "a refused prefixed relaunch must not create a durable journal"
  pass "fm-control relaunch: a prefixed command requires an explicit replacement harness"
}

test_same_harness_relaunch_keeps_the_profile_axes() {
  local dir out rc
  dir=$(new_case keepprofile rl6)
  add_ship_task "$dir" rl6 claude
  sed 's/^model=default$/model=opus/; s/^effort=default$/effort=high/' \
    "$dir/home/state/rl6.meta" > "$dir/home/state/rl6.meta.tmp"
  mv "$dir/home/state/rl6.meta.tmp" "$dir/home/state/rl6.meta"
  out=$(run_control "$dir" rl6 relaunch --note "same runtime"); rc=$?
  expect_code 0 "$rc" "a same-harness relaunch should succeed"$'\n'"$out"
  [ "$(meta_field "$dir" rl6 model)" = opus ] || fail "the model should carry across a same-harness relaunch"
  [ "$(meta_field "$dir" rl6 effort)" = high ] || fail "the effort should carry across a same-harness relaunch"
  pass "fm-control relaunch: a same-harness relaunch keeps the profile axes it was running with"
}


# A fake claude that answers `claude auth status` the way the real runner
# does: signed in only when the selected config root holds a stored login.
make_claude_auth_stub() {  # <case-dir>
  cat > "$1/fakebin/claude" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = auth ] && [ "${2:-}" = status ] || exit 0
[ -f "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/.credentials.json" ]
SH
  chmod +x "$1/fakebin/claude"
}

test_signed_out_worker_account_pin_refuses_before_stop() {
  local dir out rc id=rl-acct-out
  dir=$(new_case acct-out "$id")
  add_ship_task "$dir" "$id" claude
  make_claude_auth_stub "$dir"
  mkdir -p "$dir/home/config" "$dir/work"
  printf '%s\n' "$dir/work" > "$dir/home/config/claude-account"
  cp "$dir/home/state/$id.meta" "$dir/meta-before"
  out=$(run_control "$dir" "$id" relaunch --note "account signed out"); rc=$?
  expect_code 1 "$rc" "a relaunch under a signed-out account pin must refuse"
  assert_contains "$out" "config/claude-account pins Claude workers to $dir/work, which is not signed in" \
    "the refusal should name the pin and the signed-out root"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a signed-out pin must refuse before the running agent stops"
  [ ! -s "$dir/fake/literal" ] || fail "a signed-out pin must refuse before any lifecycle input is sent"
  cmp -s "$dir/meta-before" "$dir/home/state/$id.meta" || fail "a refused relaunch must leave the task record untouched"
  pass "fm-control relaunch: a signed-out worker account pin refuses before the old agent stops"
}

test_worker_account_pin_follows_the_relaunch() {
  local dir out rc id=rl-acct
  dir=$(new_case acct "$id")
  add_ship_task "$dir" "$id" claude
  make_claude_auth_stub "$dir"
  mkdir -p "$dir/home/config" "$dir/work"
  : > "$dir/work/.credentials.json"
  printf '%s\n' "$dir/work" > "$dir/home/config/claude-account"
  out=$(run_control "$dir" "$id" relaunch --note "pinned account"); rc=$?
  expect_code 0 "$rc" "a relaunch under a signed-in account pin should succeed"$'\n'"$out"
  [ "$(meta_field "$dir" "$id" account)" = "$dir/work" ] || fail "the relaunched record should carry the pinned account"
  assert_contains "$(recorded_launch "$dir")" "CLAUDE_CONFIG_DIR='$dir/work'" \
    "the replacement should launch under the pinned root"
  rm "$dir/home/config/claude-account"
  : > "$dir/fake/literal"
  out=$(run_control "$dir" "$id" relaunch --note "pin removed"); rc=$?
  expect_code 0 "$rc" "a relaunch after the pin is removed should succeed"$'\n'"$out"
  assert_no_grep "account=" "$dir/home/state/$id.meta" "a relaunch without a pin must drop the previous account from the record"
  assert_not_contains "$(recorded_launch "$dir")" "CLAUDE_CONFIG_DIR=" \
    "an unpinned replacement must launch exactly as before"
  pass "fm-control relaunch: the replacement follows the home's current worker account pin"
}

test_secondmate_account_pin_follows_relaunch_and_refuses_before_stop() {
  local dir out rc id=rl-sm-acct harness file variable pin
  harness=claude
  {
    dir=$(new_case "sm-account-$harness" "$id")
    add_ship_task "$dir" "$id" "$harness"
    make_claude_auth_stub "$dir"
    file=claude-account; variable=CLAUDE_CONFIG_DIR
    printf '%s' "$harness" > "$dir/fake/command"
    printf '%s' "$harness" > "$dir/fake/becomes"
    mkdir -p "$dir/wt/state" "$dir/wt/data" "$dir/wt/bin" \
      "$dir/home/config/secondmate-accounts/$id" "$dir/primary" "$dir/mate" "$dir/new-mate"
    printf '%s\n' "$id" > "$dir/wt/.fm-secondmate-home"
    printf '# agents\n' > "$dir/wt/AGENTS.md"
    printf '# charter\n' > "$dir/wt/data/charter.md"
    printf '%s openai-codex/gpt-5.5\n' "$harness" > "$dir/home/config/secondmate-harness"
    {
      printf 'window=fmses:fm-%s\nendpoint_task_id=%s\n' "$id" "$id"
      printf 'worktree=%s\nproject=%s\nhome=%s\n' "$dir/wt" "$dir/wt" "$dir/wt"
      printf 'harness=%s\nkind=secondmate\nmode=secondmate\nyolo=off\nmodel=default\neffort=default\n' "$harness"
    } > "$dir/home/state/$id.meta"
    : > "$dir/primary/.credentials.json"
    : > "$dir/mate/.credentials.json"
    : > "$dir/new-mate/.credentials.json"
    printf 'openai-codex\n' > "$dir/primary/signed-in"
    printf 'openai-codex\n' > "$dir/mate/signed-in"
    printf 'openai-codex\n' > "$dir/new-mate/signed-in"
    printf '%s\n' "$dir/primary" > "$dir/home/config/$file"
    pin="$dir/home/config/secondmate-accounts/$id/$file"
    printf '%s\n' "$dir/mate" > "$pin"
    out=$(run_control "$dir" "$id" relaunch); rc=$?
    expect_code 0 "$rc" "the secondmate should relaunch on its $harness pin: $out"
    assert_contains "$(recorded_launch "$dir")" "$variable='$dir/mate'" "the replacement must use the mate's pin"
    [ "$(meta_field "$dir" "$id" account)" = "$dir/mate" ] || fail "the record must name the mate's account"
    printf '%s\n' "$dir/new-mate" > "$pin"
    : > "$dir/fake/literal"
    out=$(run_control "$dir" "$id" relaunch); rc=$?
    expect_code 0 "$rc" "a changed durable pin should govern relaunch: $out"
    assert_contains "$(recorded_launch "$dir")" "$variable='$dir/new-mate'" "relaunch must not reuse the old recorded account"
    rm "$dir/new-mate/.credentials.json" "$dir/new-mate/signed-in"
    cp "$dir/home/state/$id.meta" "$dir/meta-before"
    : > "$dir/fake/literal"
    out=$(run_control "$dir" "$id" relaunch); rc=$?
    expect_code 1 "$rc" "a signed-out mate account must refuse before stop"
    assert_contains "$out" "$pin" "the refusal must name the mate setting"
    assert_contains "$out" 'not signed in' "the refusal must name the reason"
    [ "$(cat "$dir/fake/command")" = "$harness" ] || fail "the running mate must remain alive"
    [ ! -s "$dir/fake/literal" ] || fail "the refused relaunch must send no lifecycle input"
    cmp -s "$dir/meta-before" "$dir/home/state/$id.meta" || fail "the refused relaunch must preserve metadata"
    rm "$pin"
    out=$(run_control "$dir" "$id" relaunch); rc=$?
    expect_code 0 "$rc" "removing the mate pin should restore the primary's pin: $out"
    assert_contains "$(recorded_launch "$dir")" "$variable='$dir/primary'" "an absent mate setting must restore the primary's pin"
  }
  pass "fm-control relaunch: mate pins are re-read for Claude, and unusable pins refuse before stopping the agent"
}

test_exclude_tools_refusals_happen_before_the_agent_stops() {
  local dir out rc id=rl-excl-refuse
  dir=$(new_case excl-refuse "$id")
  add_ship_task "$dir" "$id" claude
  printf claude > "$dir/fake/command"
  printf claude > "$dir/fake/becomes"
  mkdir -p "$dir/home/config"
  printf '%s\n' 'two words' > "$dir/home/config/crew-exclude-tools"
  out=$(run_control "$dir" "$id" relaunch --note "bad list"); rc=$?
  expect_code 1 "$rc" "a malformed exclusion list must refuse the relaunch"
  assert_contains "$out" "config/crew-exclude-tools has a malformed entry" "refusal must name the entry"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a malformed exclusion list stopped the running agent"
  [ ! -s "$dir/fake/literal" ] || fail "a refused relaunch sent lifecycle input"
  printf '%s\n' 'mcp__srv__writeTool' > "$dir/home/config/crew-exclude-tools"
  out=$(run_control "$dir" "$id" relaunch --harness codex --note "switch runtime"); rc=$?
  expect_code 1 "$rc" "relaunching onto a runtime that cannot hide tools must refuse"
  assert_contains "$out" "config/crew-exclude-tools" "refusal must name the config file"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "an unhonorable exclusion list stopped the running agent"
  [ ! -s "$dir/fake/literal" ] || fail "a refused relaunch sent lifecycle input"
  pass "fm-control relaunch: exclusion-list refusals happen before the running agent stops"
}

test_host_relaunch_preserves_scratch() {
  local dir out wt target
  dir=$(new_case host-relaunch host1)
  add_ship_task "$dir" host1 claude
  wt="$dir/home/data/host1/work"
  target="$dir/host-target"
  mkdir -p "$wt" "$dir/home/config" "$dir/home/projects"
  printf 'keep\n' > "$wt/keep"
  printf '%s\n' "$target" > "$dir/home/data/host1/host-paths"
  printf '\n%s\n' "$target" >> "$dir/home/data/host1/brief.md"
  sed -i.bak "s|^worktree=.*|worktree=$wt|; s|^project=.*|project=$wt|; s/^kind=.*/kind=host/" "$dir/home/state/host1.meta"
  printf '%s' "$wt" > "$dir/fake/cwd"
  printf 'spawned_at=before-relaunch\nsessions_file=%s\n' "$dir/home/data/host1/sessions.jsonl" >> "$dir/home/state/host1.meta"
  python3 "$ROOT/bin/fm_task_sessions.py" start "$dir/home/state" host1
  out=$(run_control "$dir" host1 relaunch --model sonnet --effort low --note 'continue host work') || fail "host relaunch failed: $out"
  [ "$(cat "$wt/keep")" = keep ] || fail 'host scratch was not preserved'
  [ "$(meta_field "$dir" host1 model)" = sonnet ] || fail 'host model was not updated'
  [ "$(meta_field "$dir" host1 effort)" = low ] || fail 'host effort was not updated'
  jq -e -s 'length == 2 and .[0].status == "archived" and .[1].status == "active"
    and all(.[]; .project == null) and .[1].model == "sonnet" and .[1].effort == "low"' \
    "$dir/home/data/host1/sessions.jsonl" >/dev/null || fail 'host relaunch lost session lifecycle metadata'
  pass 'host relaunch preserves scratch, session history and changes model and effort'
}

test_resume_restores_the_parked_profile() {
  local dir home state out launch harness model native effort_flag rev task_rev rc tasks_cli now
  local id=resume-profile uuid=11111111-2222-4333-8444-555555555555
  for harness in codex claude; do
    dir=$(new_case "$harness-profile" "$id")
    add_ship_task "$dir" "$id" "$harness"
    home="$dir/home"; state="$home/state"
    mkdir -p "$home/config"
    case "$harness" in
      codex)
        tasks_cli=$(command -v tasks-axi) || fail 'tasks-axi is required for this case'
        printf '%s\n' 'backend = "beads"' '[beads]' 'path = ".beads"' 'prefix = "fixture"' > "$home/.tasks.toml"
        cat > "$dir/fakebin/tasks-axi" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = show ] && [ "\${2:-}" = "$id" ]; then
  [ "\${3:-}" != --file ] || exit 1
  printf '%s\n' 'task:' '  id: $id' '  title: Legacy parked work' '  kind: ship' \
    '  state: in_flight' '  held: no' '  blocked: no'
else
  exec "$tasks_cli" "\$@"
fi
SH
        chmod +x "$dir/fakebin/tasks-axi"
        model=gpt-6.2-astra; native="codex resume $uuid"; effort_flag='model_reasoning_effort="high"'
        printf '%s\n' '{"gpt-6.2-astra":1000000}' >"$home/config/codex-context-windows.json"
        printf '{"type":"session_meta","payload":{"id":"%s"}}\n' "$uuid" > "$dir/chat.jsonl" ;;
      claude)
        printf '# Backlog\n\n## In flight\n\n- [ ] %s - Legacy parked work (kind: ship) (since 2000-01-01)\n\n## Queued\n\n## Done\n' \
          "$id" > "$home/data/backlog.md"
        model=sonnet; native="--resume $uuid"; effort_flag='--effort high'
        printf '{"sessionId":"%s"}\n' "$uuid" > "$dir/chat.jsonl" ;;
    esac
    printf 'Dispatch category: critical\nDispatch effort: low\n' >> "$home/data/$id/brief.md"
    printf '{"rules":[{"category":"critical","use":[{"harness":"codex","model":"different"},{"harness":"claude"}]}]}\n' \
      > "$home/config/crew-dispatch.json"
    printf 'model=%s\neffort=high\nspawn_gen=original\nsessions_file=%s\n' \
      "$model" "$home/data/$id/sessions.jsonl" >> "$state/$id.meta"
    printf '{"launch":"original","harness":"%s","session":"%s","status":"active"}\n' \
      "$harness" "$dir/chat.jsonl" > "$home/data/$id/sessions.jsonl"
    printf 'paused: waiting until 2099-01-01T00:00Z\n' > "$state/$id.status"
    printf 'dirty work\n' > "$dir/wt/changes"
    printf zsh > "$dir/fake/command"
    printf '%s\n' "$harness" > "$dir/fake/becomes"
    out=$(run_control "$dir" "$id" park) || fail "could not park the original worker: $out"
    mkdir -p "$state/$id.inbox"
    printf 'pending response\n' > "$state/$id.inbox/001.msg"
    if [ "$harness" = codex ]; then
      cp "$state/$id.parked" "$dir/parked-complete"
      sed 's/^park_phase=parked$/park_phase=stopping/' "$dir/parked-complete" > "$state/$id.parked"
      rc=0
      out=$(run_control "$dir" "$id" resume) || rc=$?
      expect_code 1 "$rc" 'an incomplete park cannot dodge plan review'
      assert_contains "$out" 'plan_alignment' 'the incomplete park reaches the same review gate'
      grep -Fxq 'park_phase=stopping' "$state/$id.parked" || fail 'the refused recovery must preserve the original phase'
      mv "$dir/parked-complete" "$state/$id.parked"
    fi
    if [ "$harness" = claude ]; then
      # A previous replacement may have published its generation before failing.
      printf 'spawn_gen=replacement\nmodel=opus\neffort=low\n' >> "$state/$id.meta"
    fi

    rc=0
    out=$(run_control "$dir" "$id" resume) || rc=$?
    expect_code 1 "$rc" 'the saved chat must remain parked without current plan review'
    assert_contains "$out" 'plan_alignment' 'resume must explain why the task cannot continue'
    [ -f "$state/$id.parked" ] || fail 'refused resume lost the parked record'
    rev=$(FM_HOME="$home" PATH="$dir/fakebin:$PATH" bash "$ROOT/bin/fm-tasks-axi.sh" work plan.status | jq -er '.rev') ||
      fail 'could not read the plan revision token'
    rev=$(jq -nc --arg rev "$rev" '{expected_rev:$rev, source:"Resume fixture", revision:"current-v1"}' |
      FM_HOME="$home" PATH="$dir/fakebin:$PATH" bash "$ROOT/bin/fm-tasks-axi.sh" work plan.set | jq -er 'select(.state == "applied") | .rev') ||
      fail 'could not register the plan'
    task_rev=$(FM_HOME="$home" PATH="$dir/fakebin:$PATH" bash "$ROOT/bin/fm-tasks-axi.sh" work plan.status --task "$id" | jq -er '.task_revision') ||
      fail 'could not read the scope revision token'
    jq -nc --arg rev "$rev" --arg task_rev "$task_rev" --arg id "$id" '{expected_rev:$rev, task:$id, task_revision:$task_rev, aligned:true, reason:"Still delivers the active goal"}' |
      FM_HOME="$home" PATH="$dir/fakebin:$PATH" bash "$ROOT/bin/fm-tasks-axi.sh" work plan.review |
      jq -e '.state == "applied"' >/dev/null || fail 'could not review the parked work against the plan'
    if [ "$harness" = codex ]; then
      printf 'park_cause=codex-weekly-quota\n' >> "$state/$id.parked"
      now=$(date +%s)
      printf '%s low 6 %s %s low\n' "$now" "$now" "$now" > "$state/.codex-weekly-quota"
      rc=0; out=$(run_control "$dir" "$id" resume) || rc=$?
      expect_code 75 "$rc" "Codex resume must wait at the floor: $out"
      rc=0; out=$(run_control "$dir" "$id" relaunch --note 'Resume') || rc=$?
      expect_code 1 "$rc" "relaunch must preserve the parked worker: $out"
      printf '%s available 100 %s %s available\n' "$now" "$now" "$now" > "$state/.codex-weekly-quota"
      printf '0\n' > "$home/config/lane-capacity"
      rc=0; out=$(run_control "$dir" "$id" resume) || rc=$?
      expect_code 75 "$rc" "the recovered account still needs a free lane: $out"
      [ -f "$state/$id.parked" ] && [ "$(cat "$dir/fake/command")" = zsh ] ||
        fail 'the unadmitted resume lost the checkpoint or opened a worker'
      rm -f -- "$home/config/lane-capacity"
    fi
    out=$(run_control "$dir" "$id" resume) || fail "saved $harness launch could not resume: $out"
    assert_contains "$out" "resumed $id chat=$uuid" 'resume must confirm the saved native chat'
    launch=$(recorded_launch "$dir")
    assert_contains "$launch" "$native" 'launch must address the original chat'
    assert_contains "${launch//\'/}" "--model $model" 'launch must pass the saved model to the harness'
    assert_contains "${launch//\'/}" "$effort_flag" 'launch must pass the saved effort to the harness'
    case "$harness" in
      codex) assert_contains "$launch" 'model_context_window=1000000' 'resumed Codex lost the managed window' ;;
      claude) assert_contains "$launch" 'DISABLE_AUTO_COMPACT=1' 'resumed Claude lost the compaction setting' ;;
    esac
    [ "$(meta_field "$dir" "$id" harness)" = "$harness" ] || fail 'resume lost the saved harness'
    [ "$(meta_field "$dir" "$id" model)" = "$model" ] || fail 'resume lost the saved model'
    [ "$(meta_field "$dir" "$id" effort)" = high ] || fail 'resume lost the saved effort'
    [ "$(meta_field "$dir" "$id" worktree)" = "$dir/wt" ] || fail 'resume moved the worktree'
    [ "$(cat "$dir/wt/changes")" = 'dirty work' ] || fail 'resume changed pending edits'
    [ "$(cat "$state/$id.inbox/001.msg")" = 'pending response' ] || fail 'resume changed pending steering'
    grep -Fxq 'paused: waiting until 2099-01-01T00:00Z' "$state/$id.status" || fail 'resume cleared the declared wait'
    [ ! -e "$state/$id.parked" ] || fail 'successful resume kept the worker parked'
  done
  pass 'native resume keeps the parked chat, all profile axes, the worktree and pending steering'
}

# A host checkpoint proves its scratch without journal lines, so the empty
# checkpoint list must survive stock Bash 3.2's set -u through park and resume.
test_host_park_and_resume_preserves_scratch() {
  local dir out wt
  dir=$(new_case host-resume host2)
  add_ship_task "$dir" host2 claude
  wt="$dir/home/data/host2/work"
  mkdir -p "$wt" "$dir/home/config" "$dir/home/projects"
  printf 'claude\n' > "$dir/home/config/crew-harness"
  printf 'keep\n' > "$wt/keep"
  printf '%s\n' "$dir/host-target" > "$dir/home/data/host2/host-paths"
  printf '\n%s\n' "$dir/host-target" >> "$dir/home/data/host2/brief.md"
  sed -i.bak "s|^worktree=.*|worktree=$wt|; s|^project=.*|project=$wt|; s/^kind=.*/kind=host/" "$dir/home/state/host2.meta"
  # Every spawn records its generation; an incomplete park is resumed only for it.
  printf 'spawn_gen=host-fixture\n' >> "$dir/home/state/host2.meta"
  printf '%s' "$wt" > "$dir/fake/cwd"
  printf 'done [at=1]: host work ready\n' > "$dir/home/state/host2.status"
  # Model a stop interrupted after the endpoint disappeared, preserving the
  # socket identity recorded before the stop.
  { cat "$dir/home/state/host2.meta"; printf 'park_phase=stopping\npark_tmux_socket=fakepane\n'; } > "$dir/home/state/host2.parked"
  : > "$dir/fake/windows"
  printf 'Resume host work from saved scratch.\n' > "$dir/home/data/host2/park-note.md"
  printf zsh > "$dir/fake/command"
  out=$(run_control "$dir" host2 resume) || fail "host resume failed: $out"
  assert_contains "$out" 'resumed host2' "host resume did not complete: $out"
  grep -qx 'ledger_origin_gen=host-fixture' "$dir/home/state/host2.meta" ||
    fail 'host resume lost the generation of the existing completion'
  [ "$(cat "$dir/fake/startup-reads")" = active ] || fail 'expected one startup read of the resumed harness'
  [ ! -e "$dir/home/state/host2.parked" ] || fail "host resume kept the parking record: $out"
  [ "$(cat "$wt/keep")" = keep ] || fail 'host resume did not preserve scratch'
  grep -qx 'phase=complete' "$dir/home/state/host2.control-relaunch" \
    || fail "host resume journal did not complete: $out"
  pass 'host resume finishes interrupted parking and preserves scratch'
}

test_host_scope_survives_park_and_resume() {
  local id=host-scope dir home meta brief work target source receipt renewed generation out
  local scope='The host task may update its additional installation path.'
  dir=$(new_case "$id" "$id")
  add_ship_task "$dir" "$id" claude
  home="$dir/home"
  meta="$home/state/$id.meta"
  brief="$home/data/$id/brief.md"
  work="$home/data/$id/work"
  target="$dir/install"
  mkdir -p "$work" "$target" "$home/config"
  printf 'claude\n' > "$home/config/crew-harness"
  printf '%s\n' "$target" > "$home/data/$id/host-paths"
  printf '\n%s\n\n# Authorized outside paths\n%s\n' "$scope" "$target" >> "$brief"
  cp "$brief" "$dir/original-brief"
  sed -i.bak "s|^worktree=.*|worktree=$work|; s|^project=.*|project=$work|; s/^kind=.*/kind=host/" "$meta"
  printf 'spawn_gen=before-upgrade\n' >> "$meta"
  printf '%s' "$work" > "$dir/fake/cwd"
  printf 'paused [at=100]: waiting until 2099-01-01T00:00Z\n' > "$home/state/$id.status"

  source=$(printf '%s' "$scope" | FM_HOME="$home" bash "$BRIEF" --record-source "$id" captain 'chat/install')
  receipt=$(printf '%s' "$scope" | FM_HOME="$home" bash "$BRIEF" --authorize "$id" scope-change "$source") ||
    fail 'could not authorize the host scope before parking'

  out=$(run_control "$dir" "$id" park) || fail "could not park the host worker: $out"
  out=$(run_control_fixture "$dir" "$ROOT/bin/fm-send.sh" "$id" --scope-change --authority "$receipt" "$scope") ||
    fail "authorized send could not resume the host worker: $out"
  [ ! -e "$home/state/$id.parked" ] || fail 'send left the host worker parked'
  generation=$(meta_field "$dir" "$id" spawn_gen)
  [ -n "$generation" ] && [ "$generation" != before-upgrade ] || fail 'send did not replace the launch'
  out=$(FM_HOME="$home" python3 -I "$ROOT/bin/fm-task-authority.py" verify-steer "$id" 001.msg scope-change 2>&1) ||
    fail "the worker could not verify scope after send resumed it: $out"

  mv "$home/state/$id.inbox/001.msg" "$home/state/$id.inbox/handled/"
  printf 'paused [at=101]: waiting again until 2099-01-01T00:00Z\n' >> "$home/state/$id.status"
  out=$(run_control "$dir" "$id" park) || fail "could not park the host worker again: $out"
  out=$(run_control "$dir" "$id" resume) || fail "could not resume the host worker: $out"
  [ "$(meta_field "$dir" "$id" spawn_gen)" != "$generation" ] || fail 'manual resume did not replace the launch'
  renewed=$(printf '%s' "$scope" | FM_HOME="$home" bash "$BRIEF" --authorize "$id" scope-change "$source") ||
    fail 'could not authorize the scope again after resume'
  [ "$renewed" = "$receipt" ] || fail 'the scope decision changed despite the same brief and task phase'
  out=$(run_control_fixture "$dir" "$ROOT/bin/fm-send.sh" "$id" --authority "$receipt" "$scope") ||
    fail "the receipt recorded before parking was refused after manual resume: $out"
  out=$(FM_HOME="$home" python3 -I "$ROOT/bin/fm-task-authority.py" verify-steer "$id" 002.msg scope-change 2>&1) ||
    fail "the worker could not verify scope after manual resume: $out"
  cmp -s "$brief" "$dir/original-brief" || fail 'resume modified the durable scope brief'
  assert_grep 'waiting again until 2099' "$home/data/$id/launch-brief.md" 'resume lost the saved progress'

  printf '\n# Changed instructions\n' >> "$brief"
  if out=$(FM_HOME="$home" python3 -I "$ROOT/bin/fm-task-authority.py" verify-steer "$id" 002.msg scope-change 2>&1); then
    fail 'the worker accepted a receipt for an older brief'
  fi
  assert_contains "$out" 'authority receipt does not cover' 'wrong brief rejection'
  cp "$dir/original-brief" "$brief"
  sed -i.bak 's/^kind=host$/kind=ship/' "$meta"
  if out=$(FM_HOME="$home" python3 -I "$ROOT/bin/fm-task-authority.py" verify-steer "$id" 002.msg scope-change 2>&1); then
    fail 'the worker accepted a receipt from another task phase'
  fi
  assert_contains "$out" 'authorized scope or phase' 'wrong phase rejection'
  sed -i.bak 's/^kind=ship$/kind=host/' "$meta"
  out=$(run_control "$dir" "$id" relaunch --note 'Start a deliberate replacement.') ||
    fail "could not start a deliberate replacement: $out"
  cp "$dir/original-brief" "$brief"
  if out=$(FM_HOME="$home" python3 -I "$ROOT/bin/fm-task-authority.py" verify-steer "$id" 002.msg scope-change 2>&1); then
    fail 'the old scope receipt survived a deliberate replacement with the same brief'
  fi
  assert_contains "$out" 'authority receipt does not cover' 'wrong launch rejection'
  pass 'host scope survives manual and send-triggered resumes and still binds the brief, phase and task continuity'
}

test_interrupted_park_finishes_the_original_checkpoint() {
  local dir id=interrupted-park state saved note out rc=0
  dir=$(new_case "$id" "$id")
  add_ship_task "$dir" "$id" claude
  state="$dir/home/state"
  saved="$state/$id.parked"
  note="$dir/home/data/$id/park-note.md"
  printf 'spawn_gen=original\nprocess_scope=%s/%s:original\n' "$state" "$id" >> "$state/$id.meta"
  printf 'zsh' > "$dir/fake/command"
  printf 'paused [at=1]: waiting until 2099-01-01T00:00Z\n' > "$state/$id.status"
  mkdir -p "$state/$id.inbox"
  printf 'pending response\n' > "$state/$id.inbox/001.msg"
  printf 'original recoverable progress\n' > "$note"
  printf 'preserve edits\n' > "$dir/wt/changes"
  {
    sed 's/^spawn_gen=original$/spawn_gen=another/' "$state/$id.meta"
    printf 'park_phase=stopping\npark_wait=original wait\npark_tmux_socket=fakepane\n'
  } > "$saved"
  out=$(run_control "$dir" "$id" park --when-idle) || rc=$?
  expect_code 1 "$rc" 'the controller must refuse a checkpoint for another launch'
  assert_contains "$out" 'different or unverified worker' 'the mismatch must be reported before touching the endpoint'
  [ -s "$dir/fake/windows" ] || fail 'the stale checkpoint closed the current worker pane'
  sed -i.bak 's/^spawn_gen=another$/spawn_gen=original/' "$saved"
  printf 'working [at=2]: reconciled the original wait\n' >> "$state/$id.status"
  out=$(run_control "$dir" "$id" park --when-idle) || fail "could not finish the interrupted park: $out"
  [ ! -s "$dir/fake/windows" ] || fail 'recovery left the old endpoint open'
  grep -qx 'park_phase=parked' "$saved" || fail 'recovery did not confirm the park'
  grep -qx 'park_wait=original wait' "$saved" &&
    [ "$(cat "$note")" = 'original recoverable progress' ] &&
    [ "$(cat "$dir/wt/changes")" = 'preserve edits' ] &&
    [ "$(cat "$state/$id.inbox/001.msg")" = 'pending response' ] ||
    fail 'finishing the stop rewrote the checkpoint, working copy or pending order'
  pass 'park finishes the original checkpoint for the same launch despite a changed wait and pending order'
}

test_parked_task_recovers_without_tasktmp() {
  local dir home id=scratch-pause scratch out
  dir=$(new_case scratch-pause "$id")
  add_ship_task "$dir" "$id" claude
  home="$dir/home"
  scratch="$dir/fm-$id"
  mkdir -m 700 "$scratch"
  printf 'simulated native task scratch\n' > "$scratch/transient"
  sed -i.bak '/^tasktmp=/d; /^spawn_gen=/d' "$home/state/$id.meta"
  printf 'tasktmp=%s\nspawn_gen=scratch-fixture\n' "$scratch" >> "$home/state/$id.meta"
  mkdir -p "$home/config"
  printf 'claude\n' > "$home/config/crew-harness"
  printf 'Read durable input from input.txt and continue the checkout.\n' > "$home/data/$id/reproduction.md"
  printf 'unique test input\n' > "$home/data/$id/input.txt"
  printf 'paused [at=100]: waiting until 2099-01-01T00:00Z\n' > "$home/state/$id.status"

  out=$(run_control "$dir" "$id" park) || fail "scratch park failed: $out"
  assert_contains "$out" "parked $id" 'native park confirmed the dated pause'
  assert_present "$home/data/$id/scratch-recovery.json" "parking did not record recovery: $out"
  mv "$scratch" "$dir/disconnected"
  out=$(FM_HOME="$home" bash "$ROOT/bin/fm-cleanup.sh" --verify-recovery "$id") \
    || fail "parked recovery depends on scratch: $out"
  assert_contains "$out" '"phase": "parked"' 'durable checkpoint identifies the parked route'
  [ ! -e "$scratch" ] || fail 'verification recreated missing scratch'
  mkdir -p "$dir/resume-tmp"
  out=$(TMPDIR="$dir/resume-tmp" run_control "$dir" "$id" resume) || fail "native resume without scratch failed: $out"
  assert_contains "$out" "resumed $id" 'native resume reused the recorded task'
  assert_grep 'waiting until 2099' "$home/data/$id/launch-brief.md" 'resume lost saved progress'
  [ "$(cat "$home/data/$id/input.txt")" = 'unique test input' ] || fail 'durable input was lost'
  [ ! -e "$scratch" ] && [ -d "$dir/resume-tmp/fm-$id/gotmp" ] \
    || fail 'resume did not start with fresh scratch'
  pass 'a dated pause resumes using durable context and input after tasktmp is disconnected'
}

test_expired_parked_pause_retries_after_enqueue() {
  local dir home state id=timed-park out line
  dir=$(new_case timed-park "$id")
  add_ship_task "$dir" "$id" claude
  home="$dir/home"; state="$home/state"
  mkdir -p "$home/config" "$dir/user-home"
  fm_test_tasks_toml "$home/.tasks.toml"
  seed_backlog "$dir" "$id" in_flight || fail 'could not seed the parked worker backlog item'
  printf '{"rules":[{"use":{"harness":"claude"}}],"default":{"harness":"codex"}}\n' > "$home/config/crew-dispatch.json"
  line='paused [at=100]: wait until 2000-01-01T00:00Z'
  printf '%s\n' "$line" > "$state/$id.status"
  { cat "$state/$id.meta"; printf 'park_phase=parked\npark_wait=%s\n' "$line"; } > "$state/$id.parked"
  printf 'Resume from the saved progress.\n' > "$home/data/$id/park-note.md"
  printf zsh > "$dir/fake/command"
  mv "$home/data/$id/brief.md" "$dir/brief.md"
  check_expired_parked_pause() {
    # shellcheck disable=SC2016 # the child shell expands the watcher arguments
    env -u HERDR_ENV -u HERDR_PANE_ID -u HERDR_SESSION -u HERDR_SOCKET_PATH \
      -u HERDR_TAB_ID -u HERDR_WORKSPACE_ID \
      PATH="$dir/fakebin:$PATH" HOME="$dir/user-home" CLAUDE_CONFIG_DIR='' FM_FAKE_DIR="$dir/fake" \
      FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
      FM_SPAWN_NO_GUARD=1 FM_CONTROL_POLL=0.01 FM_TASK_INBOX_GRACE_SECS=900 FM_DIAGNOSTICS=0 \
      bash -c '
        . "$1"
        paused_until_resume "fmses:fm-$2" "$2" "$(status_declared_wait_line "$STATE/$2.status")" || exit $?
        [ -z "${!:-}" ] || wait "$!"
      ' \
      _ "$ROOT/bin/fm-watch.sh" "$id" 2>&1
  }
  out=$(check_expired_parked_pause) || fail "initial deadline check failed: $out"
  assert_contains "$(cat "$state/.watch-triage.log")" 'has no instructions' 'fixture must refuse after the inbox enqueue'
  [ -f "$state/$id.parked" ] && [ -f "$state/$id.inbox/001.msg" ] \
    || fail "failed resume must retain the parking record and the notice: $out"
  assert_contains "$(cat "$state/.watch-triage.log")" 'watcher owns resume retries after 900s' 'failed resume names the retry owner and cadence'

  # Model an installed home updating while the original notice is queued.
  mv "$state/.pause-notice-$id" "$state/.paused-resumed-fmses_fm-$id"
  mv "$dir/brief.md" "$home/data/$id/brief.md"
  check_expired_parked_pause >/dev/null || fail 'deadline check inside the retry grace failed'
  [ -e "$state/$id.parked" ] || fail 'watcher retried inside the grace period'
  touch -t 202001010000 "$state/.pause-notice-$id"
  out=$(check_expired_parked_pause) || fail "deadline retry failed: $out"
  [ ! -e "$state/$id.parked" ] || fail "watcher left the worker parked after the launch prerequisite was restored: $out"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "the replacement agent did not start: $out"
  [ -f "$state/$id.inbox/001.msg" ] && [ ! -e "$state/$id.inbox/002.msg" ] \
    || fail 'watcher lost or duplicated the deadline notice on retry'
  pass 'watcher retries an expired parked worker with a durable notice after a launch refusal'
}

test_explicit_model_wins_over_the_recorded_one() {
  local dir out rc
  dir=$(new_case explicit rl7)
  add_ship_task "$dir" rl7 claude
  out=$(run_control "$dir" rl7 relaunch --model sonnet --effort low --note "dialling down"); rc=$?
  expect_code 0 "$rc" "relaunch with explicit axes should succeed"$'\n'"$out"
  [ "$(meta_field "$dir" rl7 model)" = sonnet ] || fail "an explicit model should be recorded"
  [ "$(meta_field "$dir" rl7 effort)" = low ] || fail "an explicit effort should be recorded"
  pass "fm-control relaunch: explicit model and effort win over the recorded ones"
}

test_control_relaunch_explicitly_resets_profile() {
  local dir out
  dir=$(new_case controlreset rlreset)
  add_ship_task "$dir" rlreset claude
  sed -i.bak 's/^model=.*/model=sonnet/; s/^effort=.*/effort=high/' "$dir/home/state/rlreset.meta"
  out=$(run_control "$dir" rlreset relaunch --model default --effort default --note reset) \
    || fail "control reset failed: $out"
  [ "$(meta_field "$dir" rlreset model)" = default ] || fail "control lost model reset"
  [ "$(meta_field "$dir" rlreset effort)" = default ] || fail "control lost effort reset"
  pass "fm-control relaunch carries explicit resets through spawn"
}

test_relaunch_onto_an_unverified_harness_is_refused() {
  local dir out rc
  dir=$(new_case badharness rl8)
  add_ship_task "$dir" rl8 claude
  out=$(run_control "$dir" rl8 relaunch --harness someagent --note "x"); rc=$?
  expect_code 1 "$rc" "an unverified target harness should refuse"
  assert_contains "$out" "not a verified harness" "the refusal should name the unverified adapter"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a refused relaunch must not stop the agent"
  pass "fm-control relaunch: refuses to relaunch onto an adapter with no verified mechanics"
}


test_wiring_removal_failure_refuses_before_replacement_arm() {
  local dir hook out rc real_rm
  dir=$(new_case wiring-failure rl29)
  add_ship_task "$dir" rl29 claude
  hook="$dir/home/state/rl29.claude-settings.json"
  printf '{}\n' > "$hook"
  real_rm=$(command -v rm)
  make_rm_failure_stub "$dir"
  out=$(FM_REAL_RM="$real_rm" FM_FAKE_RM_FAIL_PATH="$hook" \
    run_control "$dir" rl29 relaunch --note "retry after wiring cleanup"); rc=$?
  expect_code 1 "$rc" "an undeletable prior hook must fail closed"$'\n'"$out"
  assert_contains "$out" "could not retire claude wiring" \
    "the failure should identify prior wiring cleanup"
  [ -e "$hook" ] || fail "the fixture should retain the undeletable prior hook"
  assert_no_grep "Firstmate operational input waiting: read" "$dir/fake/literal" \
    "replacement launch must not be armed after wiring cleanup fails"
  [ "$(journal_field "$dir" rl29 phase)" = failed:launching ] \
    || fail "the transaction should record the partial launch failure"
  [ "$(journal_field "$dir" rl29 rollback)" = prior-record-kept ] \
    || fail "unpublished rollback should retain the live durable record"
  pass "fm-control relaunch: wiring cleanup failure refuses replacement arming"
}

test_turnend_auth_paths_are_owned_by_the_control_adapter() {
  local dir state grok_path kimi_path token_path
  dir=$(fm_test_tmproot fm-control-auth)
  state="$dir/state"
  mkdir -p "$state"
  printf 'fm.111111111111\n' > "$state/x.grok-turnend-token"
  printf 'fm.222222222222\n' > "$state/x.kimi-turnend-token"
  token_path=$(fm_control_harness_turnend_token_path grok "$state" x)
  [ "$token_path" = "$state/x.grok-turnend-token" ] \
    || fail "the grok token path should be computed without reading it"
  grok_path=$(GROK_HOME="$dir/gh" fm_control_harness_turnend_auth_path grok fm.111111111111)
  [ "$grok_path" = "$dir/gh/hooks/fm-turn-end.d/fm.111111111111" ] \
    || fail "grok's registry path should resolve under GROK_HOME, got '$grok_path'"
  kimi_path=$(HOME="$dir/kh" fm_control_harness_turnend_auth_path kimi fm.222222222222)
  [ "$kimi_path" = "$dir/kh/.kimi-code/fm-turn-end.d/fm.222222222222" ] \
    || fail "kimi's registry path should resolve under the home store, got '$kimi_path'"
  grok_path=$(GROK_HOME="$dir/gh" fm_control_harness_turnend_auth_path grok 'not a token/../..')
  [ -z "$grok_path" ] || fail "a malformed token must resolve to no path, got '$grok_path'"
  pass "fm-control-lib: one owner resolves each harness's turn-end registry entry, and refuses a malformed token"
}

test_secondmate_relaunch_picks_up_the_configured_harness_pin() {
  local dir home out rc
  dir=$(new_case smpin sm3)
  home="$dir/home"
  mkdir -p "$home/config"
  printf 'codex some-model high\n' > "$home/config/secondmate-harness"
  mkdir -p "$home/data/sm3"
  printf '# secondmate brief\n' > "$home/data/sm3/brief.md"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin"
  printf 'sm3\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  {
    echo "window=fmses:fm-sm3"
    echo "endpoint_task_id=sm3"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$dir/smhome"
  } > "$home/state/sm3.meta"
  printf '%s\n' "fm-sm3" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  printf 'codex' > "$dir/fake/becomes"
  out=$(run_control "$dir" sm3 relaunch); rc=$?
  expect_code 0 "$rc" "a configured secondmate harness should relaunch"$'\n'"$out"
  [ "$(journal_field "$dir" sm3 to_harness)" = codex ] \
    || fail "a secondmate relaunch should pick up the configured harness pin, got '$(journal_field "$dir" sm3 to_harness)'"
  [ "$(journal_field "$dir" sm3 to_model)" = some-model ] \
    || fail "the configured model token should come with the pin"
  [ "$(journal_field "$dir" sm3 to_effort)" = high ] \
    || fail "the configured effort token should come with the pin"
  assert_not_contains "$out" "not a verified harness" "codex is a verified harness"
  pass "fm-control relaunch: a secondmate relaunch re-resolves its durable configured harness pin"
}

# The relaunch half of the opt-in scope: a pin file that declares no
# "mate <id>:" line is read exactly as it was before that grammar existed, so a
# second default line and a fourth token must not stop the relaunch. The mate
# still lands on the first line's runtime.
test_secondmate_relaunch_with_a_legacy_pin_file_uses_the_first_line() {
  local dir home out rc
  dir=$(new_case smlegacy sml2)
  home="$dir/home"
  mkdir -p "$home/config" "$home/data/sml2"
  printf 'codex some-model high extra\ngrok other-model low\n' > "$home/config/secondmate-harness"
  printf '# secondmate brief\n' > "$home/data/sml2/brief.md"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin"
  printf 'sml2\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  {
    echo "window=fmses:fm-sml2"
    echo "endpoint_task_id=sml2"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$dir/smhome"
  } > "$home/state/sml2.meta"
  printf '%s\n' "fm-sml2" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  printf 'codex' > "$dir/fake/becomes"
  out=$(run_control "$dir" sml2 relaunch); rc=$?
  expect_code 0 "$rc" "a legacy pin file must not refuse a secondmate relaunch"$'\n'"$out"
  [ "$(journal_field "$dir" sml2 to_harness)" = codex ] \
    || fail "the relaunch should take the first line's harness, got '$(journal_field "$dir" sml2 to_harness)'"
  [ "$(journal_field "$dir" sml2 to_model)" = some-model ] \
    || fail "the relaunch should take the first line's model token, got '$(journal_field "$dir" sml2 to_model)'"
  [ "$(journal_field "$dir" sml2 to_effort)" = high ] \
    || fail "the relaunch should take the first line's effort token, got '$(journal_field "$dir" sml2 to_effort)'"
  pass "fm-control relaunch: a legacy secondmate pin file still relaunches the mate onto its first line"
}

test_secondmate_claude_relaunch_keeps_local_settings() {
  local dir home prior settings out rc
  dir=$(new_case smlocal sml)
  home="$dir/home"
  mkdir -p "$home/config" "$home/data/sml"
  printf 'codex\n' > "$home/config/secondmate-harness"
  printf '# secondmate brief\n' > "$home/data/sml/brief.md"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-local-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin" "$dir/smhome/.claude"
  printf 'sml\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  prior='{"permissions":{"allow":["Bash(echo hi)"]}}'
  printf '%s\n' "$prior" > "$dir/smhome/.claude/settings.local.json"
  printf '%s\n' '{"feedbackDrafts":"on"}' > "$home/state/sml.claude-settings.json"
  printf 'gen=retired\n' > "$dir/smhome/.fm-busy-stop"
  {
    echo "window=fmses:fm-sml"
    echo "endpoint_task_id=sml"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$dir/smhome"
  } > "$home/state/sml.meta"
  printf '%s\n' "fm-sml" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  printf 'codex' > "$dir/fake/becomes"
  out=$(run_control "$dir" sml relaunch); rc=$?
  expect_code 0 "$rc" "a claude secondmate relaunch should retire wiring without touching local settings"$'\n'"$out"
  settings="$dir/smhome/.claude/settings.local.json"
  [ "$(cat "$settings")" = "$prior" ] \
    || fail "relaunch rewrote the mate home's settings.local.json"
  [ ! -e "$home/state/sml.claude-settings.json" ] \
    || fail "relaunch left the retired claude settings file in place"
  [ ! -e "$dir/smhome/.fm-busy-stop" ] \
    || fail "relaunch left the retired Stop pointer in the mate home"
  pass "fm-control relaunch: a claude secondmate keeps settings.local.json and retires the state settings file and the Stop pointer"
}

# The captain's per-mate override line must win at the relaunch decision, so a
# later change to the default pin cannot migrate a mate that has its own runtime
# ruling onto the default. Synthetic mate ids only - no real home's pin values.
test_secondmate_relaunch_lands_on_the_per_mate_pin() {
  local dir home out rc
  dir=$(new_case smpinmate smp1)
  home="$dir/home"
  mkdir -p "$home/config" "$home/data/smp1"
  printf 'codex default-model high\nmate smp1: claude mate-model xhigh\n' > "$home/config/secondmate-harness"
  printf '# secondmate brief\n' > "$home/data/smp1/brief.md"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin"
  printf 'smp1\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  {
    echo "window=fmses:fm-smp1"
    echo "endpoint_task_id=smp1"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=codex"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$dir/smhome"
  } > "$home/state/smp1.meta"
  printf '%s\n' "fm-smp1" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  printf 'claude' > "$dir/fake/becomes"
  out=$(run_control "$dir" smp1 relaunch); rc=$?
  expect_code 0 "$rc" "a per-mate pin should relaunch that mate onto its own runtime"$'\n'"$out"
  [ "$(journal_field "$dir" smp1 to_harness)" = claude ] \
    || fail "the mate's own override should win over the default pin, got '$(journal_field "$dir" smp1 to_harness)'"
  [ "$(journal_field "$dir" smp1 to_model)" = mate-model ] \
    || fail "the override's model token should be used, got '$(journal_field "$dir" smp1 to_model)'"
  [ "$(journal_field "$dir" smp1 to_effort)" = xhigh ] \
    || fail "the override's effort token should be used, got '$(journal_field "$dir" smp1 to_effort)'"
  pass "fm-control relaunch: a mate with a per-mate override line lands on that override, not the default pin"
}

# A mate with no override line keeps resolving through the default line, so
# adding the override grammar cannot change any other mate's resolution.
test_secondmate_relaunch_uses_the_default_for_an_unpinned_mate() {
  local dir home out rc
  dir=$(new_case smdefault smp2)
  home="$dir/home"
  mkdir -p "$home/config" "$home/data/smp2"
  printf 'codex default-model high\nmate some-other-mate: claude opus max\n' > "$home/config/secondmate-harness"
  printf '# secondmate brief\n' > "$home/data/smp2/brief.md"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin"
  printf 'smp2\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  {
    echo "window=fmses:fm-smp2"
    echo "endpoint_task_id=smp2"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=codex"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$dir/smhome"
  } > "$home/state/smp2.meta"
  printf '%s\n' "fm-smp2" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  printf 'codex' > "$dir/fake/becomes"
  out=$(run_control "$dir" smp2 relaunch); rc=$?
  expect_code 0 "$rc" "an unpinned mate should relaunch onto the default pin"$'\n'"$out"
  [ "$(journal_field "$dir" smp2 to_harness)" = codex ] \
    || fail "a mate with no override must take the default harness, got '$(journal_field "$dir" smp2 to_harness)'"
  [ "$(journal_field "$dir" smp2 to_model)" = default-model ] \
    || fail "the default model token should be used, got '$(journal_field "$dir" smp2 to_model)'"
  [ "$(journal_field "$dir" smp2 to_effort)" = high ] \
    || fail "the default effort token should be used, got '$(journal_field "$dir" smp2 to_effort)'"
  pass "fm-control relaunch: a mate with no override line still resolves the default pin"
}

# A pin file this home cannot parse must stop the relaunch, because the
# alternative is launching the mate onto whatever it happened to run last time -
# the silent migration the override grammar exists to prevent.
test_secondmate_relaunch_refuses_an_unreadable_configured_pin_before_stop() {
  local dir home out rc
  dir=$(new_case smbadminpin smp3)
  home="$dir/home"
  mkdir -p "$home/config" "$home/data/smp3"
  printf 'codex default-model high\nmate smp3: claude mate-model xhigh\nmate smp3: codex other-model max\n' > "$home/config/secondmate-harness"
  printf '# secondmate brief\n' > "$home/data/smp3/brief.md"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin"
  printf 'smp3\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  {
    echo "window=fmses:fm-smp3"
    echo "endpoint_task_id=smp3"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$dir/smhome"
  } > "$home/state/smp3.meta"
  printf '%s\n' "fm-smp3" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  out=$(run_control "$dir" smp3 relaunch); rc=$?
  expect_code 1 "$rc" "an unparseable configured pin must refuse the relaunch"$'\n'"$out"
  assert_contains "$out" "config/secondmate-harness" \
    "the refusal should name the pin file the mate cannot be resolved from"
  assert_contains "$out" "line 3" "the refusal should name the offending line"
  [ "$(cat "$dir/fake/command")" = claude ] \
    || fail "a refused relaunch must not stop or replace the running agent"
  [ "$(meta_field "$dir" smp3 harness)" = claude ] \
    || fail "a refused relaunch must leave the durable record on the recorded harness"
  pass "fm-control relaunch: an unparseable secondmate pin refuses before anything is stopped"
}

test_secondmate_relaunch_ignores_invalid_configured_effort_before_stop() {
  local dir home out rc
  dir=$(new_case invalid-effort sm6)
  home="$dir/home"
  mkdir -p "$home/config" "$home/data/sm6"
  printf 'codex some-model impossible\n' > "$home/config/secondmate-harness"
  printf '# secondmate brief\n' > "$home/data/sm6/brief.md"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin"
  printf 'sm6\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  {
    echo "window=fmses:fm-sm6"
    echo "endpoint_task_id=sm6"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$dir/smhome"
  } > "$home/state/sm6.meta"
  printf '%s\n' "fm-sm6" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  printf 'codex' > "$dir/fake/becomes"
  out=$(run_control "$dir" sm6 relaunch); rc=$?
  expect_code 0 "$rc" "an invalid configured effort should be ignored before stop"$'\n'"$out"
  assert_contains "$out" "effort token 'impossible'" \
    "relaunch should surface the same warning as a normal secondmate spawn"
  [ "$(journal_field "$dir" sm6 to_effort)" = default ] \
    || fail "invalid configured effort should normalize to default"
  pass "fm-control relaunch: invalid configured effort is ignored before stop"
}

# An unverified adapter must be refused before stopping a secondmate.
# That refusal alone is not enough here, because the launch owner is reached
# only AFTER the running agent has been stopped - a secondmate would be left
# with no agent at all. The control plane asks the same capability question
# before it touches anything, so the refusal lands while the agent is still up.
test_secondmate_relaunch_onto_a_crewmate_only_adapter_refuses_before_stop() {
  local dir home out rc
  dir=$(new_case smkind sm7)
  home="$dir/home"
  mkdir -p "$home/config" "$home/data/sm7"
  printf '# secondmate brief\n' > "$home/data/sm7/brief.md"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin"
  printf 'sm7\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  {
    echo "window=fmses:fm-sm7"
    echo "endpoint_task_id=sm7"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$dir/smhome"
  } > "$home/state/sm7.meta"
  printf '%s\n' "fm-sm7" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  out=$(run_control "$dir" sm7 relaunch --harness polytoken); rc=$?
  expect_code 1 "$rc" "a crewmate-only adapter should refuse a secondmate relaunch"
  assert_contains "$out" "not a verified harness" \
    "the refusal should name the kind the adapter cannot run"
  [ "$(cat "$dir/fake/command")" = claude ] \
    || fail "the refusal must land before the running agent is stopped"
  [ "$(meta_field "$dir" sm7 harness)" = claude ] \
    || fail "a refused relaunch must leave the durable record on the recorded harness"
  pass "fm-control relaunch: an adapter unverified for this task kind refuses before the agent is stopped"
}

test_explicit_secondmate_harness_ignores_configured_profile_axes() {
  local dir home out rc
  dir=$(new_case smexplicit sm4)
  home="$dir/home"
  mkdir -p "$home/config"
  printf 'claude opus high\n' > "$home/config/secondmate-harness"
  mkdir -p "$home/data/sm4"
  printf '# secondmate brief\n' > "$home/data/sm4/brief.md"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin"
  printf 'sm4\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  {
    echo "window=fmses:fm-sm4"
    echo "endpoint_task_id=sm4"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=opus"
    echo "effort=high"
    echo "home=$dir/smhome"
  } > "$home/state/sm4.meta"
  printf '%s\n' "fm-sm4" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  printf 'codex' > "$dir/fake/becomes"
  out=$(run_control "$dir" sm4 relaunch --harness codex); rc=$?
  expect_code 0 "$rc" "an explicit secondmate harness should relaunch"$'\n'"$out"
  [ "$(meta_field "$dir" sm4 model)" = default ] \
    || fail "an explicit secondmate harness must not inherit the configured model"
  [ "$(meta_field "$dir" sm4 effort)" = default ] \
    || fail "an explicit secondmate harness must not inherit the configured effort"
  printf 'claude opus high\nmate sm4: claude opus high\nmate sm4: codex other-model max\n' > "$home/config/secondmate-harness"
  out=$(run_control "$dir" sm4 relaunch --harness codex --model explicit-model --effort xhigh); rc=$?
  expect_code 0 "$rc" "an explicit profile must ignore an unreadable configured pin"$'\n'"$out"
  [ "$(meta_field "$dir" sm4 harness)" = codex ] \
    || fail "the explicit harness must be published"
  [ "$(meta_field "$dir" sm4 model)" = explicit-model ] \
    || fail "the explicit model must be published"
  [ "$(meta_field "$dir" sm4 effort)" = xhigh ] \
    || fail "the explicit effort must be published"
  # The same explicit profile must succeed whatever the file holds, including a
  # legacy file whose later lines and fourth token the strict rules would have
  # rejected, and a file with no usable line at all.
  printf 'claude opus high extra\ngrok other-model low\n' > "$home/config/secondmate-harness"
  out=$(run_control "$dir" sm4 relaunch --harness codex --model explicit-model --effort xhigh); rc=$?
  expect_code 0 "$rc" "an explicit profile must ignore a legacy configured pin"$'\n'"$out"
  [ "$(meta_field "$dir" sm4 harness)" = codex ] \
    || fail "the explicit harness must be published"
  [ "$(meta_field "$dir" sm4 model)" = explicit-model ] \
    || fail "the explicit model must be published"
  [ "$(meta_field "$dir" sm4 effort)" = xhigh ] \
    || fail "the explicit effort must be published"
  printf '# only a comment\n' > "$home/config/secondmate-harness"
  out=$(run_control "$dir" sm4 relaunch --harness codex --model explicit-model --effort xhigh); rc=$?
  expect_code 0 "$rc" "an explicit profile must ignore a configured pin with no usable line"$'\n'"$out"
  [ "$(meta_field "$dir" sm4 harness)" = codex ] \
    || fail "the explicit harness must be published"
  [ "$(meta_field "$dir" sm4 model)" = explicit-model ] \
    || fail "the explicit model must be published"
  [ "$(meta_field "$dir" sm4 effort)" = xhigh ] \
    || fail "the explicit effort must be published"
  pass "fm-control relaunch: explicit secondmate harness resets unnamed profile axes"
}

test_ship_relaunch_ignores_the_crew_harness_config() {
  local dir out
  dir=$(new_case crewcfg rl20)
  add_ship_task "$dir" rl20 claude
  mkdir -p "$dir/home/config"
  printf 'codex\n' > "$dir/home/config/crew-harness"
  out=$(run_control "$dir" rl20 relaunch --note "same worker, same runtime")
  assert_contains "$out" "harness=claude from=claude" \
    "a ship relaunch must keep its recorded harness rather than re-reading crew config"
  [ "$(meta_field "$dir" rl20 harness)" = claude ] \
    || fail "a ship relaunch must not silently move onto the configured crew harness"
  pass "fm-control relaunch: a ship task keeps its recorded harness instead of re-reading crew config"
}

test_spawn_relaunch_without_a_harness_reuses_the_recorded_one() {
  local dir out
  dir=$(new_case spawnharness rl21)
  add_ship_task "$dir" rl21 claude
  mkdir -p "$dir/home/config"
  printf 'codex\n' > "$dir/home/config/crew-harness"
  printf 'zsh' > "$dir/fake/command"
  out=$(run_spawn "$dir" rl21 --relaunch)
  [ "$(meta_field "$dir" rl21 harness)" = claude ] \
    || fail "fm-spawn --relaunch without --harness must reuse the recorded harness, got '$(meta_field "$dir" rl21 harness)'"
  assert_contains "$out" "spawned rl21 harness=claude" "the launch should report the recorded harness"
  pass "fm-spawn --relaunch: with no explicit harness it reuses the task's recorded one, never the crew default"
}

test_spawn_relaunch_preserves_profile_axes() {
  local dir out
  dir=$(new_case spawnprofile rlprofile)
  add_ship_task "$dir" rlprofile claude
  sed -i.bak 's/^model=.*/model=sonnet/; s/^effort=.*/effort=high/' "$dir/home/state/rlprofile.meta"
  printf 'zsh' > "$dir/fake/command"
  out=$(run_spawn "$dir" rlprofile --relaunch)
  [ "$(meta_field "$dir" rlprofile model)" = sonnet ] || fail "omitted model was lost: $out"
  [ "$(meta_field "$dir" rlprofile effort)" = high ] || fail "omitted effort was lost: $out"
  printf 'zsh' > "$dir/fake/command"
  out=$(run_spawn "$dir" rlprofile --relaunch --effort low)
  [ "$(meta_field "$dir" rlprofile model)" = sonnet ] || fail "omitted model was lost: $out"
  [ "$(meta_field "$dir" rlprofile effort)" = low ] || fail "explicit effort was lost: $out"
  printf 'zsh' > "$dir/fake/command"
  out=$(run_spawn "$dir" rlprofile --relaunch --model opus)
  [ "$(meta_field "$dir" rlprofile model)" = opus ] || fail "explicit model was lost: $out"
  [ "$(meta_field "$dir" rlprofile effort)" = low ] || fail "omitted effort was lost: $out"
  printf 'zsh' > "$dir/fake/command"
  out=$(run_spawn "$dir" rlprofile --relaunch --model default --effort default)
  [ "$(meta_field "$dir" rlprofile model)" = default ] || fail "explicit model reset was lost: $out"
  [ "$(meta_field "$dir" rlprofile effort)" = default ] || fail "explicit effort reset was lost: $out"
  pass "fm-spawn relaunch preserves omitted axes and honors explicit resets"
}

# A promoted scout records kind=ship and a custom ship branch in its meta, but
# its brief is the scout scaffold: it never gained a Ship branch line, and a
# relaunch cannot regenerate the brief (--branch-prefix is refused there). The
# recorded branch is authoritative, so the relaunch must proceed on it.
test_spawn_relaunch_of_promoted_scout_uses_the_recorded_branch() {
  local dir out
  dir=$(new_case promotebranch rl42)
  add_ship_task "$dir" rl42 claude
  printf 'branch=fix/rl42\n' >> "$dir/home/state/rl42.meta"
  printf 'zsh' > "$dir/fake/command"
  out=$(run_spawn "$dir" rl42 --relaunch)
  assert_contains "$out" "spawned rl42" "the relaunch should complete on the recorded branch"
  assert_contains "$out" "records no ship branch" "the brief gap should be reported, not silent"
  assert_contains "$out" "recorded branch fix/rl42" "the relaunch should name the branch it adopted"
  [ "$(meta_field "$dir" rl42 branch)" = "fix/rl42" ] \
    || fail "the recorded branch must survive the relaunch"
  pass "fm-spawn --relaunch: a promoted scout with a recorded custom branch relaunches on it instead of being refused"
}

test_promoted_scout_relaunch_receives_the_current_delivery_contract() {
  local dir home id brief launch out mode rule
  for mode in no-mistakes direct-PR local-only; do
    id="rl-promoted-${mode}"
    dir=$(new_case "promoted-scout-$mode" "$id")
    home="$dir/home"
    fm_git_worktree "$dir/proj" "$dir/wt" "task-$id"
    FM_HOME="$home" "$BRIEF" "$id" firstmate --scout >/dev/null \
      || fail "$mode: could not scaffold the scout brief"
    brief="$home/data/$id/brief.md"
    sed 's/{TASK}/Fix the promotion relaunch contract./; s/{FIRSTMATE_SPEC}/Preserve the current delivery mode./; s/{CAPTAIN_REQUIREMENTS}/1. Fixture requirement./' \
      "$brief" > "$brief.filled"
    mv "$brief.filled" "$brief"
    {
      echo "window=fmses:fm-$id"
      echo "endpoint_task_id=$id"
      echo "worktree=$dir/wt"
      echo "project=$dir/proj"
      echo "harness=claude"
      echo "kind=scout"
      echo "tasktmp=/tmp/fm-$id"
      echo "model=default"
      echo "effort=default"
    } > "$home/state/$id.meta"
    printf '%s\n' "fm-$id" > "$dir/fake/windows"
    printf '%s' "$dir/wt" > "$dir/fake/cwd"

    printf 'spawned_at=before-promotion\nsessions_file=%s\n' "$home/data/$id/sessions.jsonl" >> "$home/state/$id.meta"
    python3 "$ROOT/bin/fm_task_sessions.py" start "$home/state" "$id"
    cp "$home/data/$id/sessions.jsonl" "$dir/scout-sessions.jsonl"
    out=$(FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
      "$PROMOTE" "$id" --mode "$mode" --yolo off --authority "$(fm_test_promotion_authority "$home" "$id")" 2>&1) \
      || fail "$mode: scout promotion should succeed: $out"
    cmp "$dir/scout-sessions.jsonl" "$home/data/$id/sessions.jsonl" || fail "$mode: promotion rewrote the current session"
    assert_grep 'This is a SCOUT task' "$brief" \
      "$mode: the reproduction fixture lost the original scout delivery text"
    # For local-only the current ship safety rule repeats the scout phrase (aa921774).
    assert_grep 'Any earlier "Never push" or scout-only delivery language in this file is superseded.' "$brief" \
      "$mode: promotion omitted the delivery-rule precedence contract (aa921774)"
    if [ "$mode" != local-only ]; then
      assert_no_grep 'Never push to any remote and never open a PR' "$brief" \
        "$mode: promotion retained the superseded scout delivery rule (aa921774)"
    fi

    printf 'zsh' > "$dir/fake/command"
    out=$(run_spawn "$dir" "$id" --relaunch) \
      || fail "$mode: promoted scout relaunch should succeed: $out"
    jq -e -s --arg project "$dir/proj" 'length == 2 and .[0].status == "archived"
      and .[1].status == "active" and all(.[]; .project == $project)' \
      "$home/data/$id/sessions.jsonl" >/dev/null || fail "$mode: promoted relaunch lost session project/history"
    launch="$home/data/$id/launch-brief.md"
    assert_grep "This task is now kind=ship with mode=$mode" "$launch" \
      "$mode: the replacement launch did not receive the promoted task identity"
    assert_grep 'Any earlier "Never push" or scout-only delivery language in this file is superseded' "$launch" \
      "$mode: the replacement launch left the stale scout prohibition readable at face value"
    case "$mode" in
      direct-PR)
        rule="1. Never push to the default branch (push only your \`fm/$id\` branch). Never merge a PR." ;;
      local-only)
        rule="1. Never push to any remote and never open a PR. Work only on your \`fm/$id\` branch; firstmate handles the merge into local \`main\`." ;;
      *)
        rule='1. Never push to the default branch. Never merge a PR.' ;;
    esac
    assert_grep "$rule" "$launch" \
      "$mode: the replacement launch did not receive the current ship push and merge safety rule"
    assert_grep "git checkout -b fm/$id" "$launch" \
      "$mode: the replacement launch did not receive its promoted branch name"
    assert_grep 'Inventory this worktree' "$launch" \
      "$mode: the replacement launch did not receive the scratch-state inventory step"
    assert_grep 'Carry over only the intended fix changes' "$launch" \
      "$mode: the replacement launch did not receive the carry-over boundary"
    assert_grep "Delivery contract: mode=$mode" "$launch" \
      "$mode: the replacement launch did not receive the actual ship delivery mode"
  done
  pass "fm-promote/fm-spawn --relaunch: the current ship contract supersedes stale scout delivery text"
}

# fm-spawn arms per-task wiring on harness PREFIXES, because a task launched
# from a raw command records that command's basename rather than the exact
# adapter name. Retirement must resolve the same way, or a task recorded as
# `codex-cli` would have its turn-end token and hook pointer armed and never
# retired - leaving a registry entry that outlives the agent that owned it.


# --- 3 and 4. refusals before the agent is touched ---------------------------

test_missing_worktree_refuses_before_stopping_anything() {
  local dir out rc
  dir=$(new_case nowt rl10)
  add_ship_task "$dir" rl10 claude
  rm -rf "$dir/wt"
  out=$(run_control "$dir" rl10 relaunch --note "x"); rc=$?
  expect_code 1 "$rc" "a missing worktree should refuse"
  assert_contains "$out" "recorded worktree" "the refusal should name the missing local copy"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a refused relaunch must not stop the agent"
  [ -z "$(cat "$dir/fake/literal")" ] || fail "a refused relaunch must send nothing"
  pass "fm-control relaunch: an unaccountable local copy refuses before the agent is touched"
}

test_missing_instructions_refuse_before_stopping_anything() {
  local dir out rc
  dir=$(new_case nobrief rl11)
  add_ship_task "$dir" rl11 claude
  rm -f "$dir/home/data/rl11/brief.md"
  out=$(run_control "$dir" rl11 relaunch --note "x"); rc=$?
  expect_code 1 "$rc" "missing instructions should refuse"
  assert_contains "$out" "no instructions" "the refusal should name the missing instructions"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a refused relaunch must not stop the agent"
  pass "fm-control relaunch: a worker with nothing to work from is never launched"
}

test_checkpoint_refusal_leaves_the_record_byte_identical() {
  local dir before after
  dir=$(new_case bytes rl12)
  add_ship_task "$dir" rl12 claude
  before=$(cat "$dir/home/state/rl12.meta")
  rm -rf "$dir/wt/.git"
  run_control "$dir" rl12 relaunch --note "x" >/dev/null 2>&1
  after=$(cat "$dir/home/state/rl12.meta")
  [ "$before" = "$after" ] || fail "a refused relaunch must leave the durable record byte-identical"
  pass "fm-control relaunch: a refusal before the agent is stopped leaves the durable record untouched"
}

test_checkpoint_refuses_uninspectable_head_and_status() {
  local dir out rc real_git
  real_git=$(command -v git)

  dir=$(new_case badhead rl22)
  add_ship_task "$dir" rl22 claude
  make_git_failure_stub "$dir"
  out=$(FM_REAL_GIT="$real_git" FM_FAKE_GIT_FAILURE=head \
    run_control "$dir" rl22 relaunch --note "x"); rc=$?
  expect_code 1 "$rc" "an uninspectable HEAD should refuse"
  assert_contains "$out" "HEAD cannot be inspected" "the refusal should name the failed HEAD proof"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "HEAD inspection failure must not stop the agent"

  dir=$(new_case badstatus rl23)
  add_ship_task "$dir" rl23 claude
  make_git_failure_stub "$dir"
  out=$(FM_REAL_GIT="$real_git" FM_FAKE_GIT_FAILURE=status \
    run_control "$dir" rl23 relaunch --note "x"); rc=$?
  expect_code 1 "$rc" "an uninspectable worktree status should refuse"
  assert_contains "$out" "status cannot be inspected" "the refusal should name the failed dirty-state proof"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "status inspection failure must not stop the agent"
  pass "fm-control relaunch: checkpoint inspection failures refuse before stopping"
}

# --- 5. failure after the agent is stopped -----------------------------------

test_launch_failure_keeps_the_prior_record_and_reports_it() {
  local dir out rc before
  dir=$(new_case rollback rl13)
  add_ship_task "$dir" rl13 claude
  before=$(cat "$dir/home/state/rl13.meta")
  # The endpoint's shell is not in the recorded worktree, so the launch owner
  # refuses AFTER the previous agent has already been stopped.
  printf '%s' "$dir/proj" > "$dir/fake/cwd"
  out=$(run_control "$dir" rl13 relaunch --harness codex --note "carry this forward"); rc=$?
  expect_code 1 "$rc" "a failed launch should fail closed"$'\n'"$out"
  assert_contains "$out" "no agent is running" "the failure should say no agent is running"
  assert_contains "$out" "$dir/wt" "the failure should say where the work is preserved"
  [ "$(cat "$dir/home/state/rl13.meta")" = "$before" ] \
    || fail "a failed launch must keep the prior durable record"
  [ "$(journal_field "$dir" rl13 phase)" = "failed:launching" ] \
    || fail "the journal should record the failed phase, got '$(journal_field "$dir" rl13 phase)'"
  [ "$(journal_field "$dir" rl13 rollback)" = "prior-record-kept" ] \
    || fail "the journal should record what the rollback did"
  assert_grep "carry this forward" "$dir/home/data/rl13/progress-notes.md" \
    "the progress note must survive so a later recovery still has it"
  pass "fm-control relaunch: a launch failure after the stop keeps the prior record and reports the real state"
}

test_prepublication_failure_keeps_concurrent_durable_metadata() {
  local dir control_pid link_pid rc i=0 wait_limit
  dir=$(new_case rollback-race rl30)
  add_ship_task "$dir" rl30 claude
  printf '%s' "$dir/proj" > "$dir/fake/cwd"
  FM_FAKE_CWD_RACE_READY="$dir/cwd-race-ready" \
    run_control "$dir" rl30 relaunch --harness codex --note "preserve concurrent metadata" \
      > "$dir/control.out" &
  control_pid=$!
  wait_limit=$((FM_TEST_STUB_MAX_BLOCK_SECONDS * 20))
  while [ ! -e "$dir/cwd-race-ready" ] && [ "$i" -lt "$wait_limit" ]; do
    kill -0 "$control_pid" 2>/dev/null \
      || { : > "$dir/cwd-race-ready.release"; wait "$control_pid" 2>/dev/null || true;
        fail "relaunch exited before its pre-publication endpoint check: $(cat "$dir/control.out")"; }
    /bin/sleep 0.05
    i=$((i + 1))
  done
  if [ ! -e "$dir/cwd-race-ready" ]; then
    : > "$dir/cwd-race-ready.release"
    wait "$control_pid" 2>/dev/null || true
    fail "relaunch never reached its pre-publication endpoint check within ${FM_TEST_STUB_MAX_BLOCK_SECONDS}s"
  fi
  env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" \
    FM_FAKE_LOCK_WAITING="$dir/writer-waiting" \
    "$X_LINK" rl30 request-30 --carry-count 2 --carry-ts 1700000000 \
      --carry-platform x --carry-max 280 > "$dir/link.out" 2>&1 &
  link_pid=$!
  i=0
  while [ ! -e "$dir/writer-waiting" ] && [ "$i" -lt "$wait_limit" ]; do
    kill -0 "$link_pid" 2>/dev/null \
      || { : > "$dir/cwd-race-ready.release"; wait "$control_pid" 2>/dev/null || true;
        wait "$link_pid" 2>/dev/null || true;
        fail "metadata writer exited before waiting for relaunch: $(cat "$dir/link.out")"; }
    /bin/sleep 0.05
    i=$((i + 1))
  done
  if [ ! -e "$dir/writer-waiting" ]; then
    : > "$dir/cwd-race-ready.release"
    wait "$control_pid" 2>/dev/null || true
    wait "$link_pid" 2>/dev/null || true
    fail "metadata writer never waited for relaunch within ${FM_TEST_STUB_MAX_BLOCK_SECONDS}s"
  fi
  [ -z "$(meta_field "$dir" rl30 x_request)" ] \
    || fail "the metadata writer bypassed the relaunch lock"
  : > "$dir/cwd-race-ready.release"
  wait "$control_pid"; rc=$?
  expect_code 1 "$rc" "the staged pre-publication launch failure should fail closed"
  wait "$link_pid"; rc=$?
  expect_code 0 "$rc" "concurrent durable metadata publication should succeed"$'\n'"$(cat "$dir/link.out")"
  [ "$(meta_field "$dir" rl30 x_request)" = request-30 ] \
    || fail "rollback erased the concurrent X request"
  [ "$(meta_field "$dir" rl30 x_followups)" = 2 ] \
    || fail "rollback erased the concurrent follow-up count"
  [ "$(journal_field "$dir" rl30 rollback)" = prior-record-kept ] \
    || fail "pre-publication rollback should leave the live record untouched"
  pass "fm-control relaunch: unpublished rollback keeps concurrent durable metadata"
}

test_post_publication_launch_failure_keeps_the_new_record() {
  local dir out rc
  dir=$(new_case published rl24)
  add_ship_task "$dir" rl24 claude
  printf 'codex' > "$dir/fake/becomes"
  out=$(FM_FAKE_LAUNCH_TRANSPORT_FAIL_AFTER_START=1 \
    run_control "$dir" rl24 relaunch --harness codex --note "keep the published record"); rc=$?
  expect_code 1 "$rc" "a post-publication launch failure should fail closed"$'\n'"$out"
  [ "$(meta_field "$dir" rl24 harness)" = codex ] \
    || fail "a published replacement record must not be rewritten to the prior harness"
  [ -n "$(meta_field "$dir" rl24 control_relaunch_tx)" ] \
    || fail "the published replacement record should identify its relaunch transaction"
  [ "$(journal_field "$dir" rl24 rollback)" = none-new-record-kept ] \
    || fail "the journal should record that the published replacement record was kept"
  pass "fm-control relaunch: post-publication failure keeps the new durable record"
}

test_stop_transport_failure_reconciles_a_dead_agent() {
  local dir out rc
  dir=$(new_case stopfail rl25)
  add_ship_task "$dir" rl25 claude
  out=$(FM_FAKE_EXIT_TRANSPORT_FAIL_AFTER_STOP=1 \
    run_control "$dir" rl25 relaunch --note "preserve this after stop"); rc=$?
  expect_code 1 "$rc" "a stop transport failure should fail closed"$'\n'"$out"
  [ "$(cat "$dir/fake/command")" = zsh ] || fail "the fixture should stop the old agent before reporting transport failure"
  [ "$(journal_field "$dir" rl25 phase)" = failed:stopping ] \
    || fail "the journal should retain the pre-stop phase on a partial stop"
  [ "$(journal_field "$dir" rl25 rollback)" = prior-record-kept-agent-dead ] \
    || fail "rollback should reconcile the observed dead agent"
  assert_contains "$out" "no agent is running" "the failure should report the reconciled dead state"
  assert_grep "preserve this after stop" "$dir/home/data/rl25/progress-notes.md" \
    "the progress note should survive once the old agent has stopped"
  pass "fm-control relaunch: partial stop reconciles actual agent state"
}

test_complete_journal_failure_rolls_back_from_durable_phase() {
  local dir out rc real_mv
  dir=$(new_case completejournal rl27)
  add_ship_task "$dir" rl27 claude
  printf 'codex' > "$dir/fake/becomes"
  real_mv=$(command -v mv)
  make_mv_failure_stub "$dir"
  out=$(FM_REAL_MV="$real_mv" FM_FAKE_COMPLETE_JOURNAL_MV_FAIL=1 \
    run_control "$dir" rl27 relaunch --harness codex --note "keep durable phase honest"); rc=$?
  expect_code 1 "$rc" "a failed complete journal replacement should fail closed"$'\n'"$out"
  [ "$(journal_field "$dir" rl27 phase)" = failed:launching ] \
    || fail "rollback should start from the last durable launching phase"
  [ "$(journal_field "$dir" rl27 rollback)" = none-new-agent-confirmed ] \
    || fail "rollback should retain the confirmed-running replacement"
  [ "$(meta_field "$dir" rl27 harness)" = codex ] \
    || fail "journal failure must not rewrite the published replacement record"
  assert_contains "$out" "replacement is running" \
    "journal failure should report the confirmed-running replacement"
  assert_not_contains "$out" "no running agent could be confirmed" \
    "journal failure should not contradict the confirmed agent state"
  pass "fm-control relaunch: failed journal replacement preserves durable phase"
}

test_prepublication_abort_retires_replacement_wiring_and_busy_state() {
  local dir out rc real_mv meta
  dir=$(new_case prepublishcleanup rl28)
  add_ship_task "$dir" rl28 claude
  meta="$dir/home/state/rl28.meta"
  real_mv=$(command -v mv)
  make_mv_failure_stub "$dir"
  out=$(FM_REAL_MV="$real_mv" FM_FAKE_META_PUBLISH_MV_FAIL="$meta" \
    run_control "$dir" rl28 relaunch --note "clean partial replacement state"); rc=$?
  expect_code 1 "$rc" "a failed metadata publication should fail closed"$'\n'"$out"
  [ "$(meta_field "$dir" rl28 harness)" = claude ] \
    || fail "a failed publication should retain the prior durable record"
  [ ! -e "$dir/home/state/rl28.claude-settings.json" ] \
    || fail "an aborted replacement should remove its firstmate-owned settings"
  [ ! -e "$dir/home/state/rl28.busy-gen" ] \
    || fail "an aborted replacement should retire its busy generation"
  [ ! -e "$dir/home/state/rl28.busy-state" ] \
    || fail "an aborted replacement should remove its seeded busy record"
  [ "$(journal_field "$dir" rl28 rollback)" = prior-record-kept ] \
    || fail "the journal should record the unpublished replacement rollback"
  pass "fm-spawn relaunch: prepublication abort removes replacement state"
}

test_journal_records_the_checkpoint_it_proved() {
  local dir head
  dir=$(new_case journal rl14)
  add_ship_task "$dir" rl14 claude
  printf 'scratch\n' > "$dir/wt/uncommitted.txt"
  head=$(git -C "$dir/wt" rev-parse HEAD)
  run_control "$dir" rl14 relaunch --note "keeping the scratch file" >/dev/null
  [ "$(journal_field "$dir" rl14 worktree_head)" = "$head" ] \
    || fail "the checkpoint should record the head it preserved"
  [ "$(journal_field "$dir" rl14 worktree_dirty)" = yes ] \
    || fail "the checkpoint should record that uncommitted work was present"
  [ -f "$dir/wt/uncommitted.txt" ] || fail "uncommitted work must survive a relaunch"
  pass "fm-control relaunch: the checkpoint records the exact unlanded work it preserved"
}

# --- secondmate child-work safety -------------------------------------------

test_secondmate_relaunch_checkpoints_child_work_and_spares_the_charter() {
  local dir home out rc
  dir=$(new_case sm sm1)
  home="$dir/home"
  mkdir -p "$home/config"
  printf 'claude\n' > "$home/config/secondmate-harness"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin"
  printf 'sm1\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# charter\n' > "$dir/smhome/data/charter.md"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  printf 'window=x:fm-c1\n' > "$dir/smhome/state/c1.meta"
  printf 'window=x:fm-c2\n' > "$dir/smhome/state/c2.meta"
  {
    echo "window=fmses:fm-sm1"
    echo "endpoint_task_id=sm1"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$dir/smhome"
    echo "projects="
  } > "$home/state/sm1.meta"
  printf '%s\n' "fm-sm1" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  # No --note: a secondmate reconciles its own home's records at startup, so
  # the note is optional there.
  out=$(run_control "$dir" sm1 relaunch); rc=$?
  expect_code 0 "$rc" "a checkpointed secondmate should relaunch"$'\n'"$out"
  [ "$(journal_field "$dir" sm1 children)" = 2 ] \
    || fail "the checkpoint must account for the secondmate's child work, got '$(journal_field "$dir" sm1 children)'"
  assert_not_contains "$out" "requires --note" "a secondmate relaunch must not demand a progress note"
  [ "$(cat "$dir/smhome/data/charter.md")" = "# charter" ] \
    || fail "a secondmate's standing charter must never be rewritten by a relaunch"
  assert_present "$dir/smhome/state/c1.meta" "child records must survive the relaunch"
  assert_present "$dir/smhome/state/c2.meta" "child records must survive the relaunch"
  pass "fm-control relaunch: a secondmate's child work is accounted for and its charter is left alone"
}

test_secondmate_relaunch_refuses_an_unmarked_home() {
  local dir home out rc
  dir=$(new_case smbad sm2)
  home="$dir/home"
  mkdir -p "$home/config"
  printf 'claude\n' > "$home/config/secondmate-harness"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state"
  printf 'someone-else\n' > "$dir/smhome/.fm-secondmate-home"
  {
    echo "window=fmses:fm-sm2"
    echo "endpoint_task_id=sm2"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
  } > "$home/state/sm2.meta"
  printf '%s\n' "fm-sm2" > "$dir/fake/windows"
  out=$(run_control "$dir" sm2 relaunch); rc=$?
  expect_code 1 "$rc" "a home marked for another secondmate should refuse"
  assert_contains "$out" "not marked as its own seeded secondmate home" \
    "the refusal should name the identity mismatch"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a refused relaunch must not stop the agent"
  pass "fm-control relaunch: a secondmate home that is not this secondmate's is refused"
}

test_secondmate_checkpoint_refuses_unreadable_child_state() {
  local dir home out rc
  dir=$(new_case smchildren sm5)
  home="$dir/home"
  mkdir -p "$home/config"
  printf 'claude\n' > "$home/config/secondmate-harness"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state/bad.meta"
  printf 'sm5\n' > "$dir/smhome/.fm-secondmate-home"
  {
    echo "window=fmses:fm-sm5"
    echo "endpoint_task_id=sm5"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "home=$dir/smhome"
  } > "$home/state/sm5.meta"
  printf '%s\n' "fm-sm5" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  out=$(run_control "$dir" sm5 relaunch); rc=$?
  expect_code 1 "$rc" "a non-readable child record should refuse"
  assert_contains "$out" "not a readable regular file" "the refusal should name the unreadable child record"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "child record failure must not stop the secondmate"
  pass "fm-control relaunch: unreadable child records fail checkpoint"
  if [ "$(id -u)" = 0 ]; then
    pass "fm-control relaunch: unlistable state check skipped as root (mode 000 does not restrict root)"
    return 0
  fi
  rmdir "$dir/smhome/state/bad.meta"
  printf 'window=x:c1\n' > "$dir/smhome/state/c1.meta"
  chmod 000 "$dir/smhome/state"
  out=$(run_control "$dir" sm5 relaunch); rc=$?
  chmod 755 "$dir/smhome/state"
  expect_code 1 "$rc" "an unlistable state directory should refuse"
  assert_contains "$out" "no readable state directory" \
    "the refusal should name the unlistable home state directory"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "unlistable child state must not stop the secondmate"
  pass "fm-control relaunch: unlistable state fails checkpoint"
}

test_secondmate_checkpoint_ignores_a_vanished_scratch_find_walk() {
  local dir home out rc real_find
  dir=$(new_case smfindrace sm6)
  home="$dir/home"
  mkdir -p "$home/config"
  printf 'claude\n' > "$home/config/secondmate-harness"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin"
  printf 'sm6\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# charter\n' > "$dir/smhome/data/charter.md"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  printf 'window=x:fm-c1\n' > "$dir/smhome/state/c1.meta"
  printf 'window=x:fm-c2\n' > "$dir/smhome/state/c2.meta"
  : > "$dir/smhome/state/.hash-0"
  : > "$dir/smhome/state/.count-0"
  : > "$dir/smhome/state/.last-0"
  {
    echo "window=fmses:fm-sm6"
    echo "endpoint_task_id=sm6"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$dir/smhome"
    echo "projects="
  } > "$home/state/sm6.meta"
  printf '%s\n' "fm-sm6" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  real_find=$(command -v find)
  cat > "$dir/fakebin/find" <<SH
#!/usr/bin/env bash
for arg in "\$@"; do
  if [ "\$arg" = "$dir/smhome/state" ]; then
    echo "find: \$arg/.hash-0: No such file or directory" >&2
    exit 1
  fi
done
exec "$real_find" "\$@"
SH
  chmod +x "$dir/fakebin/find"
  out=$(run_control "$dir" sm6 relaunch); rc=$?
  expect_code 0 "$rc" "a vanished watcher scratch file must not refuse relaunch"$'\n'"$out"
  assert_contains "$out" "relaunched sm6" "readable child metas must still allow the replacement launch"
  [ "$(journal_field "$dir" sm6 children)" = 2 ] \
    || fail "readable child metas must still be counted, got '$(journal_field "$dir" sm6 children)'"
  pass "fm-control relaunch: a vanished watcher scratch file does not fail the child-record checkpoint"
}

test_concurrent_relaunch_is_refused() {
  local dir out rc lock holder i
  dir=$(new_case lock rl19)
  add_ship_task "$dir" rl19 claude
  lock="$dir/home/state/.control-rl19.lock"
  # A live holder of this task's control lock, taken through the same lock
  # library fm-control uses.
  (
    # shellcheck source=/dev/null
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$lock" || exit 1
    sleep 30
  ) &
  holder=$!
  i=0
  while [ ! -e "$lock" ] && [ "$i" -lt 100 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  [ -e "$lock" ] || { kill "$holder" 2>/dev/null; fail "could not stage a held control lock"; }
  printf 'held\n' > "$dir/home/state/rl19.composer-dialog"
  out=$(run_control "$dir" rl19 relaunch --note "concurrent"); rc=$?
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  expect_code 1 "$rc" "a second concurrent control action should refuse"
  assert_contains "$out" "another lifecycle action is already running" \
    "the refusal should name the concurrent action"
  [ "$(cat "$dir/fake/command")" = claude ] \
    || fail "a refused concurrent relaunch must not stop the agent"
  [ "$(cat "$dir/home/state/rl19.composer-dialog" 2>/dev/null)" = held ] \
    || fail "a refused concurrent relaunch must not remove the lock holder's dialog file"
  pass "fm-control relaunch: two control actions on one task serialize instead of interleaving"
}

# shellcheck disable=SC2031
test_direct_spawn_relaunch_participates_in_the_lifecycle_lock() {
  local dir out rc lock holder i=0
  dir=$(new_case spawnlock rl26)
  add_ship_task "$dir" rl26 claude
  printf 'zsh' > "$dir/fake/command"
  lock="$dir/home/state/.control-rl26.lock"
  (
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$lock" || exit 1
    sleep 30
  ) &
  holder=$!
  while [ ! -e "$lock" ] && [ "$i" -lt 100 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  [ -e "$lock" ] || fail "could not stage the lifecycle lock"
  out=$(run_spawn "$dir" rl26 --relaunch --harness claude); rc=$?
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  expect_code 1 "$rc" "direct relaunch spawn should refuse a held lifecycle lock"
  assert_contains "$out" "another lifecycle action is already running" \
    "direct relaunch spawn should name lifecycle contention"
  [ -z "$(cat "$dir/fake/literal")" ] || fail "contended direct relaunch spawn must deliver no launch bytes"
  pass "fm-spawn relaunch: direct entry participates in lifecycle serialization"
}

# shellcheck disable=SC2031
test_promotion_participates_in_the_lifecycle_lock_before_metadata_resolution() {
  local dir out rc lock holder i=0
  dir=$(new_case promotelock rl29)
  add_ship_task "$dir" rl29 claude
  lock="$dir/home/state/.control-rl29.lock"
  (
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$lock" || exit 1
    sleep 30
  ) &
  holder=$!
  while [ ! -e "$lock" ] && [ "$i" -lt 100 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  [ -e "$lock" ] || fail "could not stage the promotion lifecycle lock"
  out=$(FM_HOME="$dir/home" "$PROMOTE" rl29 --mode direct-PR --yolo on 2>&1); rc=$?
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  expect_code 1 "$rc" "promotion should refuse a concurrent lifecycle action"
  assert_contains "$out" "another lifecycle action is already running" \
    "promotion should lock before interpreting the task metadata"
  [ "$(meta_field "$dir" rl29 kind)" = ship ] \
    || fail "a contended promotion must leave task metadata unchanged"
  pass "fm-promote: promotion participates in lifecycle serialization"
}

# --- 6. fm-spawn --relaunch's own refusals -----------------------------------

test_spawn_relaunch_refuses_a_live_agent() {
  local dir out rc
  dir=$(new_case live rl15)
  add_ship_task "$dir" rl15 claude
  out=$(run_spawn "$dir" rl15 --relaunch --harness claude); rc=$?
  expect_code 1 "$rc" "relaunching into a live endpoint should refuse"
  assert_contains "$out" "positively agent-free endpoint" "the refusal should demand an agent-free endpoint"
  assert_contains "$out" "fm-control.sh rl15 exit" "the refusal should point at the way to stop it"
  pass "fm-spawn --relaunch: refuses to launch a second agent into a live endpoint"
}

test_spawn_relaunch_refuses_a_symlinked_task_record_before_inspection() {
  local dir meta target out rc
  dir=$(new_case symlink-meta rl37)
  add_ship_task "$dir" rl37 claude
  meta="$dir/home/state/rl37.meta"
  target="$dir/foreign-task-record"
  mv "$meta" "$target"
  ln -s "$target" "$meta"
  mv "$dir/fakebin/tmux" "$dir/fakebin/tmux-real"
  cat > "$dir/fakebin/tmux" <<SH
#!/usr/bin/env bash
: > "$dir/relaunch-endpoint-inspected"
exec "$dir/fakebin/tmux-real" "\$@"
SH
  chmod +x "$dir/fakebin/tmux"

  out=$(run_spawn "$dir" rl37 --relaunch --harness claude); rc=$?
  expect_code 1 "$rc" "relaunching from symlinked metadata should refuse"
  assert_contains "$out" "task record resolves outside its authorized directory" \
    "relaunch did not identify the unsafe task record"
  [ -L "$meta" ] || fail "relaunch replaced or removed the symlinked record"
  assert_present "$target" "relaunch removed the foreign record target"
  assert_absent "$dir/relaunch-endpoint-inspected" \
    "relaunch inspected or acted on an endpoint from unsafe metadata"
  pass "fm-spawn --relaunch: symlinked records refuse before inspection"
}

test_spawn_relaunch_keeps_its_early_meta_lock_continuous() {
  local dir lock out rc
  dir=$(new_case continuous-meta-lock rl38)
  add_ship_task "$dir" rl38 claude
  printf 'zsh' > "$dir/fake/command"
  lock="$dir/home/state/.meta-rl38.lock"
  mv "$dir/fakebin/tmux" "$dir/fakebin/tmux-real"
  cat > "$dir/fakebin/tmux" <<SH
#!/usr/bin/env bash
if [ -d "$lock" ]; then
  if [ ! -e "$dir/lock-observation-started" ]; then
    : > "$dir/lock-observation-started"
    : > "$lock/continuity-sentinel"
  elif [ ! -e "$lock/continuity-sentinel" ]; then
    : > "$dir/meta-lock-was-recreated"
  fi
fi
exec "$dir/fakebin/tmux-real" "\$@"
SH
  chmod +x "$dir/fakebin/tmux"

  out=$(run_spawn "$dir" rl38 --relaunch --harness claude); rc=$?
  expect_code 0 "$rc" "relaunch with one continuous meta lock should succeed"$'\n'"$out"
  assert_present "$dir/lock-observation-started" \
    "test did not observe the relaunch-held meta lock"
  assert_absent "$dir/meta-lock-was-recreated" \
    "relaunch released or recreated its already-held meta lock"
  pass "fm-spawn --relaunch: keeps its early meta lock continuous"
}

test_spawn_relaunch_refuses_a_pending_authoritative_close() {
  local dir meta marker out rc
  dir=$(new_case pending-close rl36)
  add_ship_task "$dir" rl36 claude
  meta="$dir/home/state/rl36.meta"
  printf 'spawn_gen=spawn-pending\n' >> "$meta"
  cp "$meta" "$dir/meta.before"
  mkdir -p "$dir/wt/.claude"
  printf 'prior wiring\n' > "$dir/wt/.claude/settings.local.json"
  marker="$dir/home/state/rl36.backlog-close"
  printf 'id=rl36\ndata=%s\nspawn_gen=spawn-pending\narg=--note\narg=local%%20main\n' \
    "$dir/home/data" > "$marker"
  printf 'zsh' > "$dir/fake/command"

  out=$(run_spawn "$dir" rl36 --relaunch --harness claude); rc=$?
  expect_code 1 "$rc" "relaunching over a pending close should refuse"
  assert_contains "$out" "pending authoritative backlog close" \
    "the refusal should identify the close that still owns the task"
  cmp -s "$dir/meta.before" "$meta" \
    || fail "pending-close refusal replaced the task incarnation"
  assert_grep 'prior wiring' "$dir/wt/.claude/settings.local.json" \
    "pending-close refusal cleared the prior worker wiring"
  assert_present "$marker" "pending-close refusal discarded the authoritative close"
  pass "fm-spawn --relaunch: pending closes refuse before replacement begins"
}

test_spawn_relaunch_refuses_contradicting_flags() {
  local dir out rc
  dir=$(new_case flags rl16)
  add_ship_task "$dir" rl16 claude
  printf 'zsh' > "$dir/fake/command"
  out=$(run_spawn "$dir" rl16 --relaunch --backend herdr); rc=$?
  expect_code 1 "$rc" "--backend should be refused alongside --relaunch"
  assert_contains "$out" "recorded backend" "the refusal should name the recorded backend rule"
  out=$(run_spawn "$dir" rl16 --relaunch --scout); rc=$?
  expect_code 1 "$rc" "--scout should be refused alongside --relaunch"
  assert_contains "$out" "recorded kind" "the refusal should name the recorded kind rule"
  out=$(run_spawn "$dir" rl16 "$dir/proj" --relaunch); rc=$?
  expect_code 1 "$rc" "a project positional should be refused alongside --relaunch"
  assert_contains "$out" "takes the task id only" "the refusal should name the positional rule"
  pass "fm-spawn --relaunch: every identity axis comes from the record, and a contradicting flag refuses"
}

test_spawn_relaunch_refuses_an_unrecorded_task() {
  local dir out rc
  dir=$(new_case norecord rl17)
  add_ship_task "$dir" rl17 claude
  out=$(run_spawn "$dir" nosuchtask --relaunch); rc=$?
  expect_code 1 "$rc" "an unrecorded task should refuse"
  assert_contains "$out" "needs an existing task record" "the refusal should name the missing record"
  pass "fm-spawn --relaunch: an unrecorded task is refused"
}

test_spawn_relaunch_refuses_a_pane_outside_the_worktree() {
  local dir out rc
  dir=$(new_case wrongcwd rl18)
  add_ship_task "$dir" rl18 claude
  printf 'zsh' > "$dir/fake/command"
  printf '%s' "$dir/proj" > "$dir/fake/cwd"
  out=$(run_spawn "$dir" rl18 --relaunch --harness claude); rc=$?
  expect_code 1 "$rc" "a pane outside the worktree should refuse"
  assert_contains "$out" "not its recorded worktree" "the refusal should name the wrong location"
  [ ! -s "$dir/fake/keys" ] || fail "a refused tmux relaunch must send nothing to the pane"
  pass "fm-spawn --relaunch: refuses to start a replacement outside the copy holding its work"
}

# --- 7. reclaiming a task whose endpoint is gone ----------------------------
#
# Before this, `missing` was a terminal state: fm-spawn --relaunch accepted only
# `dead` and told the caller to stop the agent first, while fm-control exit
# refused `missing` outright and told the caller to reconcile the task first -
# and there is no reconcile verb. Each command named the other as its
# prerequisite, so a task whose pane or workspace was destroyed could not be
# reclaimed by anything, and any no-mistakes approval it was parked on had no
# seat left to answer it.

# strand_endpoint <case-dir> <id>: make a tmux endpoint read `missing` the way
# a destroyed window does - a successful session inventory that omits the exact
# window.
strand_endpoint() {  # <case-dir> <id>
  : > "$1/fake/windows"
}

# Every tmux `missing` refuses on BOTH verbs, whatever produced it. tmux is the
# one verified backend whose absence cannot be proven from a task record: the
# record carries no socket identity for the endpoint, and any inventory
# describes only the server this process happens to address. So a window that
# is merely on a server this seat cannot reach is indistinguishable from one
# that was destroyed, and neither verb will guess.
assert_tmux_missing_refuses() {  # <case-dir> <id> <what-was-staged>
  local dir=$1 id=$2 what=$3 out rc brief_before

  out=$(run_spawn "$dir" "$id" --relaunch --harness claude); rc=$?
  expect_code 1 "$rc" "relaunch must refuse a tmux endpoint whose absence cannot be proven ($what)"$'\n'"$out"
  assert_absent "$dir/fake/created-windows" "a refused relaunch must not create a window ($what)"
  assert_absent "$dir/fake/created-sessions" "a refused relaunch must not create a session ($what)"
  [ ! -s "$dir/fake/literal" ] || fail "a refused relaunch must send nothing into any pane ($what)"

  brief_before=$(cat "$dir/home/data/$id/brief.md")
  out=$(run_control "$dir" "$id" exit); rc=$?
  expect_code 1 "$rc" "exit must refuse a tmux endpoint whose absence cannot be proven ($what)"$'\n'"$out"
  assert_not_contains "$out" "endpoint-gone" \
    "exit must not report a stop it cannot see ($what)"
  [ ! -s "$dir/fake/literal" ] || fail "a refused exit must send nothing into any pane ($what)"

  out=$(run_control "$dir" "$id" relaunch --note "this note must never reach a live agent"); rc=$?
  expect_code 1 "$rc" "the relaunch transaction must fail closed ($what)"$'\n'"$out"
  [ "$(cat "$dir/home/data/$id/brief.md")" = "$brief_before" ] \
    || fail "a refused relaunch edited instructions an agent that may still be running is reading ($what)"
  assert_absent "$dir/fake/created-windows" "a refused transaction must not create a window ($what)"
  assert_absent "$dir/fake/created-sessions" "a refused transaction must not create a session ($what)"
  [ ! -s "$dir/fake/literal" ] || fail "a refused transaction must launch nothing ($what)"
}

test_tmux_refuses_a_window_missing_from_its_session() {
  local dir
  dir=$(new_case tmux-gone rl60)
  add_ship_task "$dir" rl60 claude
  strand_endpoint "$dir" rl60
  assert_tmux_missing_refuses "$dir" rl60 "window absent from a readable session inventory"
  pass "tmux: a window absent from its session refuses both verbs rather than being assumed gone"
}

test_tmux_refuses_a_session_that_cannot_be_found() {
  local dir
  dir=$(new_case tmux-nosession rl61)
  add_ship_task "$dir" rl61 claude
  # Real tmux's answer to a renamed session, and to a different
  # TMUX_TMPDIR/socket: definitive about the SESSION, silent about whether the
  # window and its agent survived elsewhere.
  : > "$dir/fake/session-missing"
  assert_tmux_missing_refuses "$dir" rl61 "recorded session not found"
  pass "tmux: an unfindable session refuses both verbs, so a live agent is never duplicated"
}

test_tmux_refuses_when_the_server_is_gone() {
  local dir
  dir=$(new_case tmux-noserver rl62)
  add_ship_task "$dir" rl62 claude
  # No server on the socket this process addresses. Another server may still be
  # running the task's window, and the record cannot say which socket is its.
  : > "$dir/fake/server-dead"
  assert_tmux_missing_refuses "$dir" rl62 "no tmux server on this socket"
  pass "tmux: a dead server on this socket refuses both verbs rather than proving absence"
}

test_reclaim_refuses_an_unreadable_endpoint() {
  local dir out rc
  dir=$(new_case gone-unreadable rl63)
  add_ship_task "$dir" rl63 claude
  # The inventory itself fails non-definitively. That is not evidence of
  # absence, and reading it as one is exactly how two agents end up in one
  # endpoint.
  : > "$dir/fake/inventory-broken"

  out=$(run_spawn "$dir" rl63 --relaunch --harness claude); rc=$?
  expect_code 1 "$rc" "an unreadable endpoint must still refuse"
  assert_contains "$out" "positively agent-free endpoint" \
    "only a POSITIVELY proven agent-free endpoint may be relaunched into"
  assert_absent "$dir/fake/created-windows" \
    "a refused relaunch must not create an endpoint"
  [ ! -s "$dir/fake/literal" ] || fail "a refused relaunch must launch nothing"
  pass "reclaim: an unclassifiable endpoint is still refused, so two agents cannot share one"
}

# --- herdr: a stopped server is not a destroyed endpoint --------------------
#
# Stopping and restarting a named Herdr server preserves workspace, tab, pane
# and label ids; only the harness processes and their registrations die
# (docs/herdr-backend.md "Restart and liveness behavior"). The recovery-grade
# classifier still reads a stopped server as `missing`, so a reclaim that
# believed that verdict would abandon a pane that was about to come back and
# open a second tab beside it.
#
# Canned/stateful fake only - never a real herdr session.
make_herdr_stub() {  # <case-dir>
  local fb="$1/fakebin"
  mkdir -p "$fb"
  # The herdr server-ensure poll must actually wait between reads, so this case
  # keeps the real sleep rather than the tmux cases' instant stub.
  rm -f "$fb/sleep"
  cat > "$fb/herdr" <<'SH'
#!/usr/bin/env bash
set -u
D=$FM_FAKE_DIR
fixture_home="$D/../home"
printf '%s\n' "$*" >> "$D/herdr-log"
if [ "${1:-}" = status ] && [ "${2:-}" = --json ]; then
  if [ -f "$D/herdr-stopped" ]; then
    printf '{"client":{"version":"0.9.0","protocol":22},"server":{"running":false}}\n'
  else
    printf '{"client":{"version":"0.9.0","protocol":22},"server":{"running":true}}\n'
  fi
  exit 0
fi
if [ "${1:-}" = server ]; then
  rm -f "$D/herdr-stopped"
  exit 0
fi
if [ -f "$D/herdr-stopped" ]; then
  # Every operational call against a stopped server fails at the transport,
  # with no JSON body to classify.
  echo 'error: could not connect to the herdr server' >&2
  exit 1
fi
case "${1:-} ${2:-}" in
  'session list')
    printf '{"sessions":[{"name":"fmlab","running":true,"socket_path":"%s/server.sock"}]}\n' "$D"
    exit 0 ;;
  'pane get')
    if [ "${3:-}" = "$(cat "$D/herdr-pane")" ]; then
      printf '{"result":{"pane":{"pane_id":"%s","foreground_cwd":"%s"}}}\n' \
        "${3:-}" "$(cat "$D/cwd")"
    else
      # Only the pane this case says survived can be read back. Any other pane
      # id is structurally gone, which is herdr's `pane_not_found`.
      printf '{"error":{"code":"pane_not_found"}}\n'
    fi
    exit 0 ;;
  'agent get')
    if [ -f "$D/herdr-agent-registration" ]; then
      cat "$D/herdr-agent-registration"
    elif [ -f "$D/herdr-agent-live" ]; then
      # The agent came back with its server. Nothing here is reclaimable.
      printf '{"result":{"agent":{"agent_status":"idle"}}}\n'
    else
      # A pane that comes back holding no agent is the adoptable state.
      printf '{"error":{"code":"agent_not_found"}}\n'
    fi
    exit 0 ;;
  'pane process-info')
    # A retained registration with a shell-only pane models an exited agent
    # whose Herdr status authority still belongs to its previous session.
    if [ ! -f "$D/herdr-agent-live" ]; then
      printf '{"result":{"type":"pane_process_info","process_info":{"pane_id":"%s","shell_pid":4242,"foreground_processes":[]}}}\n' \
        "$(cat "$D/herdr-pane")"
    else
      printf '{"result":{"type":"pane_process_info","process_info":{"pane_id":"%s","shell_pid":4242,"foreground_processes":[{"pid":4243,"name":"claude","argv":["claude"],"cmdline":"claude"}]}}}\n' \
        "$(cat "$D/herdr-pane")"
    fi
    exit 0 ;;
  'pane send-text')
    # Mirrors the tmux fake's `becomes`: delivering the launch brief is what
    # makes an agent exist on this pane, so the control plane's alive-wait can
    # observe the replacement come up. A launch arrives as a short line sourcing
    # the staged launch file rather than the literal command, so read that file
    # back before deciding what was delivered - exactly as the tmux fake above
    # and tests/fixtures.sh do.
    payload=${4:-}
    case "$payload" in
      ". '"*"'") staged=${payload#". '"}; staged=${staged%"'"}; [ ! -f "$staged" ] || payload=$(cat "$staged") ;;
    esac
    case "$payload" in
      *'encode launch-brief'* | *'Firstmate operational input waiting: read'*)
        printf '%s\n' "$payload" > "$D/launched-command"
        : > "$D/herdr-agent-live" ;;
    esac
    exit 0 ;;
  'workspace list')
    if [ -f "$D/linked-duplicate" ]; then
      printf '{"result":{"workspaces":[{"workspace_id":"other","label":"other · p:AbCdEfGhIjKlMnOpQrStUv"}]}}\n'
      exit 0
    fi
    printf '{"result":{"workspaces":[]}}\n'
    exit 0 ;;
  'pane list')
    [ ! -f "$D/linked-duplicate" ] || printf '{"result":{"panes":[{"pane_id":"%%duplicate","tab_id":"other-tab"}]}}\n'
    exit 0 ;;
  'workspace get')
    printf '{"result":{"workspace":{"workspace_id":"%s","label":"custom launcher"}}}\n' "$3"
    exit 0 ;;
  'workspace create')
    if [ -f "$D/herdr-workspace-create-fails" ]; then
      echo 'error: workspace create failed' >&2
      exit 1
    fi
    printf '{"result":{"workspace":{"workspace_id":"wsnew"},"tab":{"tab_id":"seedtab"}}}\n'
    exit 0 ;;
  'tab list')
    printf '{"result":{"tabs":[]}}\n'
    exit 0 ;;
  'tab create')
    # The re-created endpoint. Recording it lets a case prove the pane the
    # record ends up naming is the one this call minted.
    printf '%s\n' "$*" >> "$D/herdr-created-tabs"
    printf '{"result":{"tab":{"tab_id":"tabnew"},"root_pane":{"pane_id":"%%9"}}}\n'
    # From here on the new pane is the one that reads back.
    printf '%s' '%9' > "$D/herdr-pane"
    exit 0 ;;
esac
exit 0
SH
  chmod +x "$fb/herdr"
  cat > "$fb/ps" <<'SH'
#!/usr/bin/env bash
if [ ! -f "$FM_FAKE_DIR/herdr-agent-live" ]; then
  case "$*" in
    '-axo pid=,ppid=,comm=') printf '4242 1 bash\n' ;;
    '-p 4242 -o args=') printf 'bash\n' ;;
    *) exec /bin/ps "$@" ;;
  esac
else
  exec /bin/ps "$@"
fi
SH
  chmod +x "$fb/ps"
}

# add_herdr_ship_task <case-dir> <id> [session] [surviving-pane]: a ship task
# recorded on the herdr backend, with its server stopped so its endpoint
# classifies `missing`. <surviving-pane> is the pane id the fake will answer for
# once that server is back; default is the recorded one (it survived the
# restart). Pass a different id to model a pane that genuinely did not.
add_herdr_ship_task() {  # <case-dir> <id> [session] [surviving-pane]
  local dir=$1 id=$2 ses=${3:-fmlab} survivor=${4:-'%7'}
  local home="$dir/home" proj="$dir/proj" wt="$dir/wt"
  fm_git_worktree "$proj" "$wt" "task-$id"
  mkdir -p "$home/data/$id"
  cat > "$home/data/$id/brief.md" <<EOF
# Task
## Captain's intent
Exercise a herdr reclaim safely.

## Firstmate spec
Keep the recorded endpoint when it outlives its server.
EOF
  {
    echo "window=$ses:%7"
    echo "endpoint_task_id=$id"
    echo "worktree=$wt"
    echo "project=$proj"
    echo "harness=claude"
    echo "kind=ship"
    echo "mode=no-mistakes"
    echo "yolo=off"
    echo "tasktmp=/tmp/fm-$id"
    echo "model=default"
    echo "effort=default"
    echo "backend=herdr"
    echo "herdr_session=$ses"
    echo "herdr_workspace_id=ws1"
    echo "herdr_tab_id=tab1"
    echo "herdr_pane_id=%7"
  } > "$home/state/$id.meta"
  printf '%s' "$wt" > "$dir/fake/cwd"
  printf '%s' "$survivor" > "$dir/fake/herdr-pane"
  : > "$dir/fake/herdr-log"
  : > "$dir/fake/herdr-stopped"
  TASK_TMPS+=("/tmp/fm-$id")
}

# Sets HERDR_CASE_DIR rather than echoing it, so callers invoke it as a plain
# statement. A `dir=$(herdr_case_or_skip ...)` would run add_herdr_ship_task in
# a command-substitution subshell, where its TASK_TMPS registration would
# mutate a discarded copy and the EXIT trap would never remove the
# out-of-tmproot /tmp/fm-<id> root the spawn creates.
HERDR_CASE_DIR=
herdr_case_or_skip() {  # <name> <id> [session] [surviving-pane]
  HERDR_CASE_DIR=
  command -v jq >/dev/null 2>&1 || return 1
  HERDR_CASE_DIR=$(new_case "$1" "$2")
  add_herdr_ship_task "$HERDR_CASE_DIR" "$2" "${3:-fmlab}" "${4:-%7}"
  make_herdr_stub "$HERDR_CASE_DIR"
  return 0
}

test_pause_confirms_already_absent_herdr_pane() {
  local dir saved out rc=0
  herdr_case_or_skip absent-park rl-absent-park fmlab '%9' || {
    echo "skip - Herdr confirmation requires jq"
    return 0
  }
  dir=$HERDR_CASE_DIR
  saved="$dir/home/state/rl-absent-park.parked"
  printf '1\nGeneral pause\n' > "$dir/home/state/.pause-general"
  out=$(FM_GENERAL_PAUSE_EPOCH=1 run_control "$dir" rl-absent-park park) || rc=$?
  expect_code 0 "$rc" "the general pause must accept structured proof that the pane is already gone: $out"
  grep -Fxq 'park_phase=parked' "$saved" || fail "missing pane was not confirmed parked"
  grep -Fxq 'park_pause_epoch=1' "$saved" || fail "pause epoch was not acknowledged"
  [ -s "$dir/home/data/rl-absent-park/park-note.md" ] || fail "missing checkpoint"
  pass "general pause completes for an already absent Herdr pane"
}

test_herdr_unbound_attempt_recovery() {
  local mode id dir state journal saved log out rc pane before
  for mode in missing surviving duplicate malformed bound; do
    id="attempt-$mode"
    pane='%none'
    [ "$mode" != surviving ] || pane='%7'
    [ "$mode" != duplicate ] || pane='%duplicate'
    herdr_case_or_skip "$mode" "$id" fmlab "$pane" || fail 'legacy journal checks require jq'
    dir=$HERDR_CASE_DIR
    state=$dir/home/state
    mkdir -p "$dir/home/config" "$state/$id.inbox"
    echo on > "$dir/home/config/herdr-presentation-spaces"
    journal=$state/$id.herdr-presentation
    printf 'version=1\ntask_id=%s\nprojection_id=AbCdEfGhIjKlMnOpQrStUv\n' "$id" > "$journal"
    case "$mode" in
      duplicate)
        : > "$dir/fake/linked-duplicate"
        echo '{"result":{"agent":{"agent_status":"idle"}}}' > "$dir/fake/herdr-agent-registration" ;;
      malformed) echo 'projection_id=duplicate' >> "$journal" ;;
      bound)
        FM_HOME=$dir/home bash -eu -c '
          . "$1/bin/backends/herdr.sh"
          label=$(fm_backend_herdr_projection_workspace_label "$2" AbCdEfGhIjKlMnOpQrStUv)
          fm_backend_herdr_projection_journal_bind "$3" "$2" "$(cd "$FM_HOME" && pwd -P)" fmlab ws1 tab1 %7 ws-parent firstmate "$label" "fm-$2"
        ' _ "$ROOT" "$id" "$journal" || fail 'could not bind the version 2 control' ;;
    esac
    cp "$journal" "$dir/original-journal"
    before=$(git -C "$dir/wt" rev-parse HEAD)
    printf 'retain this draft\n' > "$dir/wt/untracked"
    printf 'queued instruction\n' > "$state/$id.inbox/001.msg"
    printf 'worktree handoff\n' > "$dir/note"
    rc=0
    out=$(run_control "$dir" "$id" relaunch --if-dead --note-file "$dir/note") || rc=$?
    log=$(cat "$dir/fake/herdr-log")
    cmp "$dir/original-journal" "$journal" || fail "recovery rewrote $mode evidence"
    [ "$(cat "$state/$id.inbox/001.msg")" = 'queued instruction' ] || fail 'lost steering'
    [ "$(git -C "$dir/wt" rev-parse HEAD)" = "$before" ] && [ -s "$dir/wt/untracked" ] || fail 'lost the worktree'
    case "$mode" in
      missing|surviving)
        expect_code 0 "$rc" "unbound journal prevented $mode recovery: $out"
        assert_not_contains "$log" 'workspace get' 'an attempt has no original parent to verify'
        assert_contains "$log" 'workspace list' 'the duplicate guard was skipped'
        assert_grep 'worktree handoff' "$dir/home/data/$id/launch-brief.md" 'handoff missing'
        [ "$(meta_field "$dir" "$id" worktree)" = "$dir/wt" ] || fail 'worktree changed'
        [ "$(journal_field "$dir" "$id" phase)" = complete ] || fail 'nonterminal recovery'
        if [ "$mode" = missing ]; then
          [ "$(wc -l < "$dir/fake/herdr-created-tabs")" -eq 1 ] || fail 'expected one new pane'
          saved='fmlab:%9'
        else
          assert_not_contains "$log" 'tab create' 'the surviving pane was duplicated'
          saved='fmlab:%7'
        fi
        [ "$(meta_field "$dir" "$id" window)" = "$saved" ] || fail "wrong $mode endpoint"
        rc=0
        run_control "$dir" "$id" relaunch --if-dead --note 'do not repeat' >/dev/null || rc=$?
        [ "$rc" != 0 ] || fail 'repeat recovery replaced a live worker' ;;
      *)
        [ "$rc" != 0 ] && [ ! -f "$dir/fake/launched-command" ] || fail "unsafe $mode recovery"
        assert_not_contains "$log" 'tab create' 'a rejected recovery opened a new pane'
        case "$mode" in
          duplicate) assert_contains "$out" 'stale-agent' 'duplicate protection did not run' ;;
          bound) assert_contains "$out" 'original presentation parent' 'bound parent check lost' ;;
        esac ;;
    esac
  done
  pass 'Herdr recovery: unbound attempts preserve surviving or missing endpoints while bound, ambiguous and stale routes refuse'
}

test_herdr_reclaim_adopts_a_pane_that_outlived_its_server() {
  local dir out rc=0 log stray
  herdr_case_or_skip gone-herdr rl68 || {
    echo "skip - herdr reclaim needs jq (the herdr adapter parses JSON with it)"
    return 0
  }
  dir=$HERDR_CASE_DIR

  out=$(run_spawn "$dir" rl68 --relaunch --harness claude) || rc=$?
  log=$(cat "$dir/fake/herdr-log")
  expect_code 0 "$rc" "a pane that outlived its stopped server is adoptable"$'\n'"$out"$'\n'"$log"

  assert_contains "$log" "server --session fmlab" \
    "the reclaim must bring the RECORDED session's server back before deciding anything"
  assert_contains "$log" "agent get %7 --session fmlab" \
    "the reclaim must re-read the recorded pane once its server is running"
  assert_not_contains "$log" "workspace create" \
    "adopting a preserved pane must not create a workspace"
  assert_not_contains "$log" "tab create" \
    "adopting a preserved pane must not open a second tab beside it"
  # Every call belongs to the session the record names. A rebind resolves its
  # container from the ambient session instead, which is how the preserved pane
  # ends up orphaned in a workspace nothing points at.
  stray=$(printf '%s\n' "$log" | grep -v -- '--session fmlab$' | grep -v '^status --json$' || true)
  [ -z "$stray" ] || fail "a herdr reclaim touched a session the record does not name: $stray"
  assert_contains "$out" "window=fmlab:%7" "the reclaim should report the adopted endpoint"
  [ "$(meta_field "$dir" rl68 herdr_pane_id)" = '%7' ] \
    || fail "the adopted record's pane id changed, got $(meta_field "$dir" rl68 herdr_pane_id)"
  [ "$(meta_field "$dir" rl68 herdr_tab_id)" = tab1 ] \
    || fail "the adopted record's tab id changed, got $(meta_field "$dir" rl68 herdr_tab_id)"
  [ "$(meta_field "$dir" rl68 window)" = 'fmlab:%7' ] \
    || fail "the adopted record's endpoint moved, got $(meta_field "$dir" rl68 window)"
  assert_contains "$log" "pane send-text %7 " \
    "the replacement's launch brief must be delivered into the adopted pane"
  pass "reclaim: a herdr pane that outlived its stopped server is adopted, never orphaned beside a new tab"
}

test_herdr_exit_reports_already_stopped_when_the_pane_outlived_its_server() {
  local dir out rc=0
  herdr_case_or_skip gone-herdr-exit rl72 || {
    echo "skip - herdr exit needs jq (the herdr adapter parses JSON with it)"
    return 0
  }
  dir=$HERDR_CASE_DIR

  out=$(run_control "$dir" rl72 exit) || rc=$?
  expect_code 0 "$rc" "a pane that outlived its stopped server holds no agent, which is success"$'\n'"$out"
  assert_contains "$out" "already-stopped" \
    "the endpoint is there and idle, which is the ordinary already-stopped outcome"
  assert_not_contains "$out" "endpoint-gone" \
    "a pane that survived its server's restart was never gone"
  [ "$(meta_field "$dir" rl72 window)" = 'fmlab:%7' ] \
    || fail "exit must leave the recorded endpoint exactly as it found it"
  pass "fm-control exit: a herdr pane that outlived its stopped server is already-stopped, not gone"
}

test_herdr_rebind_stays_in_the_recorded_session() {
  local dir out rc=0 log
  # The record names session `fmlab`; this seat has no ambient HERDR_SESSION, so
  # the adapter's own default is `default`. The recorded pane does NOT come back
  # with the server, so this reclaim really does rebind - and the rebind must
  # land in `fmlab`, never in `default`.
  herdr_case_or_skip gone-herdr-pin rl73 fmlab '%none' || {
    echo "skip - herdr rebind needs jq (the herdr adapter parses JSON with it)"
    return 0
  }
  dir=$HERDR_CASE_DIR

  out=$(run_spawn "$dir" rl73 --relaunch --harness claude) || rc=$?
  log=$(cat "$dir/fake/herdr-log")
  expect_code 0 "$rc" "a herdr pane that did not survive its server should be rebound"$'\n'"$out"$'\n'"$log"

  assert_contains "$log" "tab create" "a destroyed pane must be replaced by a fresh tab"
  [ -z "$(grep -v -- '--session fmlab$' <<<"$log" | grep -v '^status --json$' || true)" ] \
    || fail "the rebind used a herdr session the record does not name: $log"
  [ "$(meta_field "$dir" rl73 herdr_session)" = fmlab ] \
    || fail "the rebound record left its recorded herdr session, got $(meta_field "$dir" rl73 herdr_session)"
  [ "$(meta_field "$dir" rl73 window)" = 'fmlab:%9' ] \
    || fail "the rebound endpoint should be the new pane in the recorded session, got $(meta_field "$dir" rl73 window)"
  [ "$(meta_field "$dir" rl73 herdr_pane_id)" = '%9' ] \
    || fail "the rebound record should name the pane the reclaim minted, got $(meta_field "$dir" rl73 herdr_pane_id)"
  pass "reclaim: a herdr rebind is created in the session the record names, never the ambient one"
}

test_herdr_reclaim_refuses_an_agent_that_came_back() {
  local dir out rc log
  herdr_case_or_skip gone-herdr-alive rl74 || {
    echo "skip - herdr reclaim needs jq (the herdr adapter parses JSON with it)"
    return 0
  }
  dir=$HERDR_CASE_DIR
  # The server was stopped, so the first read says `missing` - but starting it
  # brings the pane AND its agent back. A rebind here would put a second agent
  # in this task's worktree, which is the whole reason absence is re-proven.
  : > "$dir/fake/herdr-agent-live"

  out=$(run_spawn "$dir" rl74 --relaunch --harness claude); rc=$?
  log=$(cat "$dir/fake/herdr-log")
  expect_code 1 "$rc" "a returning agent must refuse, never be duplicated"$'\n'"$out"$'\n'"$log"
  assert_contains "$out" "alive" "the refusal should name the state it actually read"
  assert_not_contains "$log" "tab create" "a refused reclaim must not mint a second tab"
  assert_not_contains "$log" "workspace create" "a refused reclaim must not create a workspace"
  [ "$(meta_field "$dir" rl74 herdr_pane_id)" = '%7' ] \
    || fail "a refused reclaim rewrote the record's pane id"
  pass "reclaim: a herdr agent that came back with its server refuses, so one worktree keeps one agent"
}

test_herdr_reclaim_keeps_the_task_whole() {
  local dir out rc=0 head_before
  herdr_case_or_skip gone-herdr-work rl75 fmlab '%none' || {
    echo "skip - herdr reclaim needs jq (the herdr adapter parses JSON with it)"
    return 0
  }
  dir=$HERDR_CASE_DIR
  printf 'landed on the branch\n' > "$dir/wt/committed.txt"
  git -C "$dir/wt" add committed.txt
  git -C "$dir/wt" -c user.email=t@example.com -c user.name=t commit -qm "work in progress"
  head_before=$(git -C "$dir/wt" rev-parse HEAD)
  printf 'never committed\n' > "$dir/wt/dirty.txt"

  # A reclaim rebinds the ENDPOINT and nothing else. Everything that identifies
  # the task must come through untouched: a record row the reclaim does not
  # own, the armed watcher check and the private binding that authorizes it,
  # and the status log the supervisor reads.
  printf '%s\n' "pr=https://example.invalid/pr/7" >> "$dir/home/state/rl75.meta"
  printf '%s\n' '#!/usr/bin/env bash' 'exit 0' > "$dir/home/state/rl75.check.sh"
  chmod 0700 "$dir/home/state/rl75.check.sh"
  FM_HOME="$dir/home" "$ROOT/bin/fm-check-register.sh" rl75 >/dev/null \
    || fail "could not arm a custom check for the reclaim fixture"
  printf 'working: parked on an approval nobody can answer\n' >> "$dir/home/state/rl75.status"

  out=$(run_control "$dir" rl75 relaunch --note "the pane was destroyed; pick the work back up") || rc=$?
  expect_code 0 "$rc" "the owning seat should be able to reclaim a task whose pane is gone"$'\n'"$out"

  [ "$(git -C "$dir/wt" rev-parse HEAD)" = "$head_before" ] \
    || fail "a reclaim moved the worktree's HEAD"
  [ "$(git -C "$dir/wt" rev-parse --abbrev-ref HEAD)" = "task-rl75" ] \
    || fail "a reclaim changed the worktree's branch"
  assert_contains "$(cat "$dir/wt/dirty.txt")" "never committed" \
    "a reclaim destroyed or rewrote an uncommitted change"
  assert_present "$dir/wt/committed.txt" "a reclaim destroyed committed work"

  [ "$(meta_field "$dir" rl75 worktree)" = "$dir/wt" ] \
    || fail "a reclaim must keep the recorded worktree"
  [ "$(meta_field "$dir" rl75 pr)" = "https://example.invalid/pr/7" ] \
    || fail "a reclaim dropped a record row it does not own"
  assert_present "$dir/home/state/rl75.check.sh" "a reclaim retired the task's armed check"
  assert_present "$dir/home/state/rl75.check-trust" "a reclaim broke the armed check's registration"
  assert_contains "$(cat "$dir/home/state/rl75.status")" "parked on an approval nobody can answer" \
    "a reclaim truncated the status log"
  assert_contains "$(cat "$dir/home/data/rl75/launch-brief.md")" "the pane was destroyed" \
    "the replacement must inherit the progress note"
  [ "$(journal_field "$dir" rl75 exit_result)" = endpoint-gone ] \
    || fail "the transaction should record that the endpoint was already gone"
  pass "reclaim: a herdr reclaim rebinds the endpoint and leaves the whole rest of the task alone"
}

test_herdr_rebind_failure_from_a_plain_shell_names_the_real_cause() {
  local dir out rc
  # No HERDR_* env at all, which is how an operator reclaims from ssh or cron.
  # The adapter's ambient session then reads `default` while the record names
  # `fmlab`, but the cross-session launcher guard was never consulted - this
  # seat claims no launcher pane, so placement fell back to the recorded
  # session's labeled container and the container failed for its own reason.
  herdr_case_or_skip gone-herdr-plain rl77 fmlab '%none' || {
    echo "skip - herdr reclaim needs jq (the herdr adapter parses JSON with it)"
    return 0
  }
  dir=$HERDR_CASE_DIR
  : > "$dir/fake/herdr-workspace-create-fails"

  out=$(run_spawn "$dir" rl77 --relaunch --harness claude); rc=$?
  expect_code 1 "$rc" "a container that cannot be ensured must refuse"$'\n'"$out"
  assert_contains "$out" "fmlab" "the refusal should name the session the reclaim was targeting"
  assert_not_contains "$out" "this seat is running in herdr session" \
    "a seat with no launcher pane never hit the cross-session guard, so the refusal must not blame one"
  assert_not_contains "$out" "a reclaim never moves a task to another session" \
    "the operator must not be sent to re-run from another seat when that would not help"
  pass "reclaim: a rebind refused from a plain shell reports the real cause, not a fabricated session mismatch"
}

test_herdr_reclaim_of_a_secondmate_names_its_own_owner() {
  local dir out rc
  herdr_case_or_skip gone-herdr-secondmate rl76 fmlab '%none' || {
    echo "skip - herdr reclaim needs jq (the herdr adapter parses JSON with it)"
    return 0
  }
  dir=$HERDR_CASE_DIR
  printf '%s\n' "kind=secondmate" "home=$dir/wt" >> "$dir/home/state/rl76.meta"

  out=$(run_spawn "$dir" rl76 --relaunch --harness claude); rc=$?
  expect_code 1 "$rc" "a secondmate reclaim belongs to the secondmate respawn path"
  assert_contains "$out" "--secondmate" "the refusal should name the path that owns this recovery"
  assert_not_contains "$(cat "$dir/fake/herdr-log")" "tab create" \
    "the refusal must happen before any endpoint is created"
  pass "reclaim: a herdr secondmate whose endpoint is gone is sent to its own respawn owner"
}

test_relaunch_reverifies_an_already_in_flight_item_instead_of_rewriting_it() {
  local dir out rc=0
  command -v tasks-axi >/dev/null 2>&1 || {
    pass "skipped: tasks-axi is not installed, so the backlog transition is inert"
    return 0
  }
  fm_tasks_axi_compatible || {
    pass "skipped: installed tasks-axi predates ${FM_TASKS_AXI_MIN}, so dispatch refuses automatic backlog transitions"
    return 0
  }
  dir=$(new_case reverify rl40)
  add_ship_task "$dir" rl40 claude
  seed_backlog "$dir" rl40 in_flight
  break_tasks_axi_start "$dir"

  out=$(run_control "$dir" rl40 relaunch --note "picking the work back up") || rc=$?
  expect_code 0 "$rc" "a relaunch must not re-run a transition the row already reflects"$'\n'"$out"
  [ "$(backlog_state "$dir" rl40)" = in_flight ] \
    || fail "a relaunch changed an already In-flight item to $(backlog_state "$dir" rl40)"
  pass "relaunch re-reads the backlog item instead of blindly re-running the transition"
}

test_relaunch_preserves_an_external_hold_on_an_in_flight_task() {
  local dir out rc=0 id=rl-in-flight-hold meta backlog branch gen
  fm_tasks_axi_compatible || { pass "skipped: compatible tasks-axi is unavailable"; return 0; }
  dir=$(new_case in-flight-hold "$id")
  add_ship_task "$dir" "$id" claude
  seed_backlog "$dir" "$id" in_flight
  backlog="$dir/home/data/backlog.md"
  meta="$dir/home/state/$id.meta"
  branch="task-$id"
  tasks-axi hold "$id" --kind external --reason "integration waits for the worker's checks" \
    --file "$backlog" >/dev/null || fail "could not hold the In-flight row"
  cp "$backlog" "$dir/backlog.prior"
  break_tasks_axi_start "$dir"
  printf 'spawn_gen=fixture-prior\nbranch=%s\nmodel=sonnet\neffort=high\n' "$branch" >> "$meta"
  printf 'Ship branch: %s\n' "$branch" >> "$dir/home/data/$id/brief.md"
  printf 'uncommitted work\n' > "$dir/wt/unfinished.txt"
  printf 'zsh' > "$dir/fake/command"

  out=$(run_control "$dir" "$id" relaunch --note "finish the checks in this copy") || rc=$?
  expect_code 0 "$rc" "an externally held In-flight task should be recoverable"$'\n'"$out"
  gen=$(meta_field "$dir" "$id" spawn_gen)
  [ -n "$gen" ] && [ "$gen" != fixture-prior ] || fail "the replacement needs its own generation"
  [ "$(meta_field "$dir" "$id" endpoint_task_id)" = "$id" ] &&
    [ "$(meta_field "$dir" "$id" window)" = "fmses:fm-$id" ] &&
    [ "$(meta_field "$dir" "$id" worktree)" = "$dir/wt" ] &&
    [ "$(meta_field "$dir" "$id" branch)" = "$branch" ] &&
    [ "$(meta_field "$dir" "$id" harness)" = claude ] &&
    [ "$(meta_field "$dir" "$id" model)" = sonnet ] &&
    [ "$(meta_field "$dir" "$id" effort)" = high ] || fail "the replacement changed task identity or profile"
  cp "$meta" "$dir/meta.replacement"

  rc=0
  out=$(run_control "$dir" "$id" relaunch --if-dead --note "do not duplicate the worker") || rc=$?
  expect_code 1 "$rc" "automatic recovery must refuse the live replacement"
  assert_contains "$out" "no longer confirmed dead" "the live endpoint must cause the refusal"
  cmp "$meta" "$dir/meta.replacement" || fail "live refusal changed the replacement record"

  printf 'zsh' > "$dir/fake/command"
  printf '%s' "$dir/proj" > "$dir/fake/cwd"
  rc=0
  out=$(run_control "$dir" "$id" relaunch --note "retry from the preserved copy") || rc=$?
  expect_code 1 "$rc" "a replacement cannot be started from outside the recorded copy"
  [ "$(journal_field "$dir" "$id" rollback)" = prior-record-kept ] ||
    fail "the unsafe launch should be refused after preflight: $out"
  cmp "$meta" "$dir/meta.replacement" || fail "the failed launch changed the prior record"
  cmp "$backlog" "$dir/backlog.prior" || fail "recovery changed the backlog row or removed its hold"
  [ "$(git -C "$dir/wt" symbolic-ref --short HEAD)" = "$branch" ] &&
    [ "$(cat "$dir/wt/unfinished.txt")" = "uncommitted work" ] || fail "recovery changed the local work"
  [ "$(grep -c 'Firstmate operational input waiting: read' "$dir/fake/literal")" = 1 ] ||
    fail "exactly one replacement should be delivered"
  pass "fm-control relaunch: an external integration hold survives recovery, live refusal and launch failure"
}

test_relaunch_moves_a_drifted_item_back_in_flight() {
  local dir out rc=0
  command -v tasks-axi >/dev/null 2>&1 || {
    pass "skipped: tasks-axi is not installed, so the backlog transition is inert"
    return 0
  }
  fm_tasks_axi_compatible || {
    pass "skipped: installed tasks-axi predates ${FM_TASKS_AXI_MIN}, so dispatch refuses automatic backlog transitions"
    return 0
  }
  dir=$(new_case drifted rl41)
  add_ship_task "$dir" rl41 claude
  seed_backlog "$dir" rl41 queued

  out=$(run_control "$dir" rl41 relaunch --note "picking the work back up") || rc=$?
  expect_code 0 "$rc" "a relaunch onto a drifted item should succeed"$'\n'"$out"
  [ "$(backlog_state "$dir" rl41)" = in_flight ] \
    || fail "a relaunch left its item at $(backlog_state "$dir" rl41)"
  pass "relaunch heals an item that drifted out of In flight while the task stayed live"
}

test_away_branch_relaunch_accepts_existing_dispatchable_items() {
  local dir id out rc state
  command -v tasks-axi >/dev/null 2>&1 || {
    pass "skipped: tasks-axi is not installed, so the backlog transition is inert"
    return 0
  }
  fm_tasks_axi_compatible || {
    pass "skipped: installed tasks-axi predates ${FM_TASKS_AXI_MIN}, so dispatch refuses automatic backlog transitions"
    return 0
  }

  for state in in_flight queued; do
    id="rl-away-$state"
    dir=$(new_case "away-$state" "$id")
    add_ship_task "$dir" "$id" claude
    seed_backlog "$dir" "$id" "$state"
    FM_HOME="$dir/home" "$ROOT/bin/fm-afk-contract.sh" enter --spend 1 >/dev/null \
      || fail "away entry failed for a $state relaunch"

    rc=0
    out=$(FM_SUPERVISION_ACTOR=branch run_control "$dir" "$id" relaunch \
      --note "continue the existing task under away supervision") || rc=$?
    expect_code 0 "$rc" "the away branch must relaunch an existing $state item"$'\n'"$out"
    assert_contains "$out" "relaunched $id" \
      "the away branch did not complete the existing $state task's relaunch"
    [ "$(backlog_state "$dir" "$id")" = in_flight ] \
      || fail "the away branch left a relaunched $state item at $(backlog_state "$dir" "$id")"
  done
  pass "away supervision relaunches existing In-flight and queued items under the saturated fresh-spawn spend cap"
}

test_exit_and_relaunch_remove_the_dialog_file() {
  local dir out rc
  dir=$(new_case dialog-file-exit rl70)
  add_ship_task "$dir" rl70 claude
  out=$(run_control "$dir" rl70 exit); rc=$?
  expect_code 0 "$rc" "exit should stop the agent"$'\n'"$out"
  [ ! -e "$dir/home/state/rl70.composer-dialog" ] \
    || fail "exit should remove the dialog file"

  dir=$(new_case dialog-file-relaunch rl71)
  add_ship_task "$dir" rl71 claude
  out=$(run_control "$dir" rl71 relaunch --note "replace the agent"); rc=$?
  expect_code 0 "$rc" "relaunch should replace the agent"$'\n'"$out"
  [ ! -e "$dir/home/state/rl71.composer-dialog" ] \
    || fail "relaunch should remove the dialog file"
  pass "fm-control removes the dialog file after exit and after relaunch"
}

# The lock release removes paths at or under the control lock with rm, so a
# recording rm sees the state directory at the moment of release without a
# second overlapping command.
test_exit_removes_the_dialog_file_before_releasing_the_lock() {
  local dir out rc lock sink trace
  dir=$(new_case dialog-file-order rl72)
  add_ship_task "$dir" rl72 claude
  lock="$dir/home/state/.control-rl72.lock"
  sink="$dir/home/state/rl72.composer-dialog"
  trace="$dir/fake/rm-trace"
  cat > "$dir/fakebin/rm" <<SH
#!/usr/bin/env bash
for arg in "\$@"; do
  case "\$arg" in
    "$lock"|"$lock"/*)
      if [ -e "$sink" ]; then echo present; else echo absent; fi >> "$trace"
      break
      ;;
  esac
done
exec "$(command -v rm)" "\$@"
SH
  chmod +x "$dir/fakebin/rm"
  out=$(run_control "$dir" rl72 exit); rc=$?
  expect_code 0 "$rc" "exit should stop the agent"$'\n'"$out"
  [ ! -e "$lock" ] || fail "exit should release the control lock"
  [ "$(tail -n 1 "$trace" 2>/dev/null)" = absent ] \
    || fail "the dialog file must be gone when the control lock is released, got: $(cat "$trace" 2>/dev/null)"
  pass "fm-control exit removes the dialog file before it releases the control lock"
}


# Relaunch and context handoff retain the task's resolved profile even when
# current dispatch categories cannot validate its original brief.
test_relaunch_keeps_profile_without_revalidating_category() {
  local dir id flow declaration harness model out rc
  for flow in control handoff spawn; do
    harness=claude model=opus
    [ "$flow" != handoff ] || { harness=codex; model=gpt-6.1-sol; }
    for declaration in legacy stale; do
      id="rl-category-$flow-$declaration"
      dir=$(new_case "$id" "$id")
      add_ship_task "$dir" "$id" "$harness"
      printf '%s' "$harness" > "$dir/fake/command"
      printf '%s' "$harness" > "$dir/fake/becomes"
      sed "s/^model=.*/model=$model/; s/^effort=.*/effort=high/" \
        "$dir/home/state/$id.meta" > "$dir/meta-profile"
      mv "$dir/meta-profile" "$dir/home/state/$id.meta"
      mkdir -p "$dir/home/config"
      printf '%s\n' '{"rules":[{"when":"new work","category":"standard","reason_required":true,"use":{"harness":"codex","model":"gpt-6.1-terra"}}]}' \
        > "$dir/home/config/crew-dispatch.json"
      if [ "$declaration" = stale ]; then
        printf '\nDispatch category: standard\nDispatch rationale: Original dispatch.\n' \
          >> "$dir/home/data/$id/brief.md"
      fi
      printf 'Continue from the saved progress.\n' > "$dir/note.md"
      case "$flow" in
        control) out=$(unset FM_MODEL_CATEGORY_OVERRIDE; run_control "$dir" "$id" relaunch --note "Continue from the saved progress."); rc=$? ;;
        handoff) out=$(unset FM_MODEL_CATEGORY_OVERRIDE; run_control "$dir" "$id" relaunch --note-file "$dir/note.md"); rc=$? ;;
        spawn)
          printf 'zsh' > "$dir/fake/command"
          out=$(unset FM_MODEL_CATEGORY_OVERRIDE; run_spawn "$dir" "$id" --relaunch); rc=$?
          ;;
      esac
      expect_code 0 "$rc" "$flow must relaunch a $declaration brief without a category override"$'\n'"$out"
      [ "$(meta_field "$dir" "$id" harness)" = "$harness" ] || fail "recorded harness lost: $out"
      [ "$(meta_field "$dir" "$id" model)" = "$model" ] || fail "recorded model lost: $out"
      [ "$(meta_field "$dir" "$id" effort)" = high ] || fail "recorded effort lost: $out"
      [ "$(cat "$dir/fake/command")" = "$harness" ] || fail "replacement agent did not start: $out"
      assert_contains "$(recorded_launch "$dir")" "--model '$model'" "replacement must use the recorded model"
      if [ "$flow" != spawn ]; then
        assert_grep 'Continue from the saved progress.' "$dir/home/data/$id/launch-brief.md" "replacement must receive the progress note"
      fi
    done
  done
  pass "relaunch and context handoff retain resolved profiles without revalidating dispatch categories"
}

review_relay_fixture() {
  local home=$1 id=$2 revision=$3 status rev
  rev=$(FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" work plan.status | jq -er '.rev') || fail 'read plan revision'
  jq -nc --arg rev "$rev" --arg revision "$revision" '{expected_rev:$rev, source:"Relay fixture", revision:$revision}' |
    FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" work plan.set | jq -e '.state == "applied"' >/dev/null ||
    fail 'register current plan'
  status=$(FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" work plan.status --task "$id") || fail 'read relay task revision'
  jq -c --arg id "$id" \
    '{expected_rev:.rev, task:$id, task_revision, aligned:true, reason:"Work matches the active plan"}' <<< "$status" |
    FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" work plan.review | jq -e '.state == "applied"' >/dev/null ||
    fail 'record current alignment'
}

check_relay_alignment_refusal() {
  local timing=$1 dir home state id="relay-plan-$1" gen=old-relay out key wake
  dir=$(new_case "$id" "$id")
  add_ship_task "$dir" "$id" claude
  home="$dir/home"; state="$home/state"
  printf '# Backlog\n\n## In flight\n\n- [ ] %s - Legacy relay work (kind: ship) (since 2000-01-01)\n\n## Queued\n\n## Done\n' \
    "$id" > "$home/data/backlog.md"
  printf 'spawn_gen=original\nbusy_gen=%s\nprocess_scope=%s/%s:original\nsessions_file=%s/%s/sessions.jsonl\n' \
    "$gen" "$state" "$id" "$home/data" "$id" >> "$state/$id.meta"
  printf '{"launch":"original","harness":"claude","session":"%s/chat.jsonl","status":"active"}\n' \
    "$dir" > "$home/data/$id/sessions.jsonl"
  if [ "$timing" = early ]; then
    printf 'paused: waiting for an independent input until 2099-01-01T00:00Z\n' > "$state/$id.status"
  else
    printf 'working: keep the relay edits\n' > "$state/$id.status"
  fi
  printf 'uncommitted relay work\n' > "$dir/wt/changes"
  printf 'handoff for the next worker\n' > "$home/data/$id/relay-note-$gen.md"
  printf requested > "$home/data/$id/relay-request-$gen"
  printf '["%s","checker",0]\n' "$gen" > "$state/$id.relay-ready"
  if [ "$timing" = late ]; then
    review_relay_fixture "$home" "$id" current-v1
    jq '.current_plan.revision = "replacement-plan"' "$home/data/work-structure.json" > "$dir/fake/plan-on-exit" ||
      fail 'stage the plan change at the stop boundary'
  else
    printf zsh > "$dir/fake/command"
  fi
  relay_control_fixture "$dir" "$id" "$gen"

  assert_contains "$(cat "$home/data/$id/relay-control-$gen.log")" plan_alignment 'reach the native plan refusal'
  assert_contains "$(cat "$state/$id.relay-result")" 'parked for plan alignment' 'report the parked result'
  [ -f "$state/$id.parked" ] && [ ! -s "$dir/fake/windows" ] || fail 'the refused relay kept its pane'
  grep -Fxq 'park_phase=parked' "$state/$id.parked" || fail 'parking did not finish'
  grep -Fq "work dispatch-check --task $id --relaunch" "$state/$id.parked" || fail 'no checkable resume condition'
  grep -Fq 'handoff for the next worker' "$home/data/$id/park-note.md" || fail 'resume checkpoint lost handoff'
  [ "$(cat "$dir/wt/changes")" = 'uncommitted relay work' ] || fail 'parking changed the worktree'
  [ "$(cat "$home/data/$id/relay-note-$gen.md")" = 'handoff for the next worker' ] || fail 'parking changed the handoff'
  key="primary-wait-relay-$gen"
  out=$(FM_HOME="$home" bash "$ROOT/bin/fm-primary-action.sh" pending) || fail 'primary actions unavailable'
  assert_contains "$out" $'eligible\ttask='"$id"$'\tkey='"$key"$'\towner=primary' 'alignment decision is immediately eligible for the primary'
  wake=$(cat "$state/.wake-queue") || fail 'primary was not notified in the same control call'
  assert_contains "$wake" "primary-action:$id:$key" 'native check for the alignment decision'
  [ -f "$state/primary-actions/$id/.check-published-$key" ] || fail 'native check has no receipt'
  cp "$state/$id.parked" "$dir/parked-before-resume"
  if out=$(run_control "$dir" "$id" resume); then fail "resume bypassed plan alignment: $out"; fi
  assert_contains "$out" plan_alignment 'resume observes the same native refusal'
  cmp -s "$state/$id.parked" "$dir/parked-before-resume" || fail 'refused resume changed the parking checkpoint'
  printf '["%s","checker",0]\n' "$gen" > "$state/$id.relay-ready"
  relay_control_fixture "$dir" "$id" "$gen"
  [ "$(cat "$state/.wake-queue")" = "$wake" ] && [ ! -s "$dir/fake/windows" ] ||
    fail 'retry duplicated the decision or recreated the pane'

  review_relay_fixture "$home" "$id" reviewed-v2
  FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" work dispatch-check --task "$id" --relaunch |
    jq -e '.allowed == true' >/dev/null || fail 'the recorded condition did not clear after native review'
  pass "relay plan refusal ($timing) parks, preserves the handoff and publishes one immediately checkable primary decision"
}

relay_control_fixture() {
  local dir=$1 id=$2 gen=$3
  env -u HERDR_ENV -u HERDR_PANE_ID -u HERDR_SESSION -u HERDR_SOCKET_PATH \
    -u HERDR_TAB_ID -u HERDR_WORKSPACE_ID \
    PATH="$dir/fakebin:$PATH" FM_FAKE_DIR="$dir/fake" FM_CONFIG_OVERRIDE="$dir/home/config" \
    HOME="$dir/user-home" CLAUDE_CONFIG_DIR='' FM_SPAWN_NO_GUARD=1 \
    python3 "$ROOT/bin/fm-worker-relay.py" "$dir/home" "$dir/home/state" "$id" "$gen" checker --control 0
}

test_relay_parks_on_plan_alignment() {
  check_relay_alignment_refusal early
  check_relay_alignment_refusal late
}

# Real incident (10 Dec): a worker waiting on an independent review reached
# its context threshold. Its In-flight row was blocked by that review, so the
# relaunch was refused and the relay failed every half hour for two hours,
# waking the primary each time while the worker's pane stood idle.
test_relay_parks_a_blocked_row() {
  local dir home state id=relay-blocked gen=old-relay backlog
  fm_tasks_axi_compatible || { pass "skipped: compatible tasks-axi is unavailable"; return 0; }
  dir=$(new_case "$id" "$id")
  add_ship_task "$dir" "$id" claude
  home="$dir/home"; state="$home/state"; backlog="$home/data/backlog.md"
  seed_backlog "$dir" "$id" in_flight
  tasks-axi add rl-review "independent review" --kind scout --file "$backlog" >/dev/null
  tasks-axi block "$id" --by rl-review --file "$backlog" >/dev/null || fail 'could not block the In-flight row'
  printf 'spawn_gen=original\nbusy_gen=%s\nprocess_scope=%s/%s:original\nsessions_file=%s/%s/sessions.jsonl\n' \
    "$gen" "$state" "$id" "$home/data" "$id" >> "$state/$id.meta"
  printf '{"launch":"original","harness":"claude","session":"%s/chat.jsonl","status":"active"}\n' \
    "$dir" > "$home/data/$id/sessions.jsonl"
  printf 'working: keep the relay edits\n' > "$state/$id.status"
  printf 'uncommitted relay work\n' > "$dir/wt/changes"
  printf 'handoff for the next worker\n' > "$home/data/$id/relay-note-$gen.md"
  printf requested > "$home/data/$id/relay-request-$gen"
  printf '["%s","checker",0]\n' "$gen" > "$state/$id.relay-ready"
  printf zsh > "$dir/fake/command"
  relay_control_fixture "$dir" "$id" "$gen"

  assert_contains "$(cat "$home/data/$id/relay-control-$gen.log")" 'not dispatchable' 'reach the blocked-row refusal'
  assert_contains "$(cat "$state/$id.relay-result")" 'parked until its backlog blockers clear' 'report the parked result'
  [ -f "$state/$id.parked" ] && [ ! -s "$dir/fake/windows" ] || fail 'the blocked relay kept its pane'
  grep -Fxq 'park_phase=parked' "$state/$id.parked" || fail 'parking did not finish'
  grep -Fxq 'park_cause=backlog-blocked' "$state/$id.parked" || fail 'no resume condition on the backlog blockers'
  [ "$(cat "$dir/wt/changes")" = 'uncommitted relay work' ] || fail 'parking changed the worktree'
  [ "$(cat "$home/data/$id/relay-note-$gen.md")" = 'handoff for the next worker' ] || fail 'parking changed the handoff'
  pass 'a relay whose task waits on open backlog blockers parks it until they clear instead of failing'
}

# The fixture starts its background commands and reads their PIDs in the same shell.
# shellcheck disable=SC2031
check_lifecycle_waits_for_work_controls() {
  local flow=$1 id="work-busy-$1" dir home state gen=relay-fixture rc=0 holder attempt log
  dir=$(new_case "$id" "$id")
  add_ship_task "$dir" "$id" claude
  home="$dir/home"; state="$home/state"
  log="$dir/control.out"
  [ "$flow" != relay ] || log="$home/data/$id/relay-control-$gen.log"
  seed_backlog "$dir" "$id" in_flight || fail 'could not seed the lifecycle backlog row'
  review_relay_fixture "$home" "$id" work-controls
  mkdir -p "$dir/user-home"
  rm -f -- "$dir/fakebin/sleep"
  ln -s "$(command -v python3)" "$dir/fakebin/real-python3"
  cat > "$dir/fakebin/python3" <<'SH'
#!/usr/bin/env bash
real=${0%/*}/real-python3
case "$1:${2:-}" in
  */fm_work.py:dispatch-check|*/fm_work.py:dispatch-plan)
    rc=0
    output=$("$real" "$@") || rc=$?
    if [ "$rc" != 0 ] && jq -e '.state == "rejected" and .code == "busy"' <<< "$output" >/dev/null; then
      : > "$FM_FAKE_DIR/lifecycle-busy"
    fi
    printf '%s\n' "$output"
    exit "$rc"
    ;;
esac
exec "$real" "$@"
SH
  chmod +x "$dir/fakebin/python3"
  printf 'spawn_gen=original\nbusy_gen=%s\nsessions_file=%s/%s/sessions.jsonl\n' \
    "$gen" "$home/data" "$id" >> "$state/$id.meta"
  printf '{"launch":"original","harness":"claude","session":"fixture-session","status":"active"}\n' \
    > "$home/data/$id/sessions.jsonl"
  printf 'working: continue the preserved task\n' > "$state/$id.status"
  cat > "$dir/fake/hold-work.py" <<'PY'
import fcntl
from pathlib import Path
import sys
import time

directory = Path(sys.argv[1])
with (directory.parent / 'home' / 'data' / '.work.lock').open('a') as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    (directory / 'held').touch()
    for _ in range(900):
        if (directory / 'release').exists():
            break
        time.sleep(.1)
PY
  if [ "$flow" = relay ]; then
    printf requested > "$home/data/$id/relay-request-$gen"
    printf 'Continue from the relay handoff.\n' > "$home/data/$id/relay-note-$gen.md"
    printf '["%s","checker",0]\n' "$gen" > "$state/$id.relay-ready"
    # Contend only after the old worker is already down. A successful control
    # preflight cannot mask a failed preflight in the replacement spawn.
    cat > "$dir/fake/on-exit" <<'SH'
#!/usr/bin/env bash
D=$FM_FAKE_DIR
fixture_home="$D/../home"
python3 "$D/hold-work.py" "$D" </dev/null >"$D/holder.out" 2>&1 &
holder=$!
until [ -e "$D/held" ]; do
  kill -0 "$holder" 2>/dev/null || exit 1
  /bin/sleep .05
done
SH
    chmod +x "$dir/fake/on-exit"
    relay_control_fixture "$dir" "$id" "$gen" > "$dir/control.out" 2>&1 &
  else
    printf zsh > "$dir/fake/command"
    { cat "$state/$id.meta"; printf 'park_phase=parked\n'; } > "$state/$id.parked"
    printf 'Continue from the park note.\n' > "$home/data/$id/park-note.md"
    python3 "$dir/fake/hold-work.py" "$dir/fake" >"$dir/fake/holder.out" 2>&1 &
    holder=$!
    for ((attempt=0; attempt<300; attempt++)); do
      [ -e "$dir/fake/held" ] && break
      /bin/sleep .05
    done
    [ -e "$dir/fake/held" ] || fail "the resume writer did not acquire the lock: $(cat "$dir/fake/holder.out")"
    run_control "$dir" "$id" resume > "$dir/control.out" 2>&1 &
  fi
  local control_pid=$!
  for ((attempt=0; attempt<1200; attempt++)); do
    [ -e "$dir/fake/held" ] && break
    kill -0 "$control_pid" 2>/dev/null || break
    /bin/sleep .05
  done
  [ -e "$dir/fake/held" ] ||
    fail "the $flow writer did not acquire the lock: $(cat "$dir/control.out" "$log" "$dir/fake/holder.out" 2>/dev/null)"
  # Wait until the lifecycle command itself has received a busy verdict.
  # A separate probe could see the lock before a slower controller gets there.
  for ((attempt=0; attempt<1200; attempt++)); do
    [ -e "$dir/fake/lifecycle-busy" ] && break
    /bin/sleep .05
  done
  [ -e "$dir/fake/lifecycle-busy" ] || fail "lifecycle did not reach the contended admission: $(cat "$log")"
  [ "$(cat "$dir/fake/command")" = zsh ] || fail 'agent started while work controls were held'
  : > "$dir/fake/release"
  wait "$control_pid" || rc=$?
  if [ -n "${holder:-}" ]; then wait "$holder"; fi
  [ "$rc" = 0 ] && [ "$(cat "$dir/fake/command")" = claude ] ||
    fail "$flow left no successor (exit $rc): $(cat "$log")"
  [ "$(journal_field "$dir" "$id" phase)" = complete ] || fail "$flow did not complete its lifecycle transaction"
  if [ "$flow" = relay ]; then
    [ "$(journal_field "$dir" "$id" relay_generation)" = "$gen" ] ||
      fail "relay journal lost its generation: $(cat "$log")"
    jq -e --arg gen "$gen" --arg launch "$(meta_field "$dir" "$id" spawn_gen)" \
      --arg tx "$(journal_field "$dir" "$id" relaunch_tx)" \
      '.state == "launched" and .generation == $gen and .successor.spawn_gen == $launch
        and .successor.transaction == $tx and ($tx | length) > 0' \
      "$home/data/$id/relay-outcome-$gen.json" >/dev/null || fail "unverified relay successor: $(cat "$log")"
  fi
  [ "$(cat "$dir/fake/launches")" = started ] || fail "$flow did not launch exactly once"
  [ ! -e "$state/$id.parked" ] || fail "$flow left the task parked"
  pass "$flow launches exactly one successor after real work-controls contention"
}

test_dead_recovery_matches_the_failed_handoff() {
  local variant dir task meta data journal out
  for variant in legacy replaced edited; do
    task="dead-$variant"
    dir=$(new_case "$variant" "$task")
    add_ship_task "$dir" "$task" claude
    data=$dir/home/data/$task
    meta=$dir/home/state/$task.meta
    journal=$dir/home/state/$task.control-relaunch
    printf 'zsh' > "$dir/fake/command"
    printf 'working: finish the report\n' > "$dir/home/state/$task.status"
    printf 'spawn_gen=current\n' >> "$meta"
    cp "$meta" "$journal.meta-prior"
    printf 'busy_gen=previous\n' >> "$journal.meta-prior"
    printf 'v1\ntask=%s\nphase=failed:launching\nendpoint=fmses:fm-%s\nworktree=%s\nrollback=prior-record-kept\n' \
      "$task" "$task" "$dir/wt" > "$journal"
    printf 'Progress note\n\nDo not repeat the delivery.\n\n' > "$journal.note"
    printf 'Do not repeat the delivery.\n' > "$data/relay-note-previous.md"
    printf 'requested\n' > "$data/relay-request-previous"
    case "$variant" in
      legacy) ;;
      replaced)
        printf 'relay_generation=previous\n' >> "$journal"
        printf 'spawn_gen=other\nbusy_gen=previous\n' > "$journal.meta-prior" ;;
      edited)
        printf 'relay_generation=previous\n' >> "$journal"
        printf 'Do not repeat\n' > "$data/relay-note-previous.md" ;;
    esac
    out=$(run_control "$dir" "$task" relaunch --if-dead --note 'Read the existing status.') ||
      fail "dead-worker recovery failed ($variant): $out"
    assert_grep 'Read the existing status.' "$data/launch-brief.md" 'new recovery instruction missing'
    if [ "$variant" = legacy ]; then
      assert_grep 'Do not repeat the delivery.' "$data/launch-brief.md" 'lost handoff across upgrade'
    elif grep -Fq 'Do not repeat' "$data/launch-brief.md"; then
      fail "recovery inherited an unrelated handoff ($variant)"
    fi
  done
  pass "dead-worker recovery keeps a pre-upgrade handoff and ignores a later launch or changed note"
}

test_herdr_live_handoff_identity() {
  local dir="$TMP_ROOT/relay-route"
  mkdir -p "$dir/state"
  FM_HOME="$dir" bash -s -- "$ROOT/bin" <<'ROUTE' || fail 'Herdr handoff identity checks'
set -euo pipefail
. "$1/fm-backend.sh"
fm_backend_source herdr
meta=$FM_HOME/state/worker.meta
journal=$FM_HOME/state/worker.herdr-presentation
cat > "$meta" <<'META'
window=one:w2:p1
herdr_session=one
herdr_workspace_id=w2
herdr_tab_id=w2:t1
herdr_pane_id=w2:p1
META
token=$(fm_backend_herdr_projection_journal_create "$FM_HOME/state" worker)
label=$(fm_backend_herdr_projection_workspace_label worker "$token")
mode=normal
fm_backend_herdr_server_ensure() { [ "$1" = one ]; }
fm_backend_herdr_cli() {
  [ "$1" = one ] || return 1
  case "$2 $3 ${4:-}" in
    'workspace get w1')
      [ "$mode" != unavailable ] || return 1
      jq -cn --arg id "$parent_reply" '{result:{workspace:{workspace_id:$id,label:"firstmate"}}}'
      [ "$mode" != failed-command ] ;;
    'workspace list ')
      jq -cn --arg name "$child_label" --arg mode "$mode" '
        {result:{workspaces:[{workspace_id:"w1",label:"firstmate"},
          {workspace_id:"w3",label:(if $mode == "two" then "firstmate" else "personal" end)},
          {workspace_id:"w2",label:$name}]}}' ;;
    'tab list --workspace')
      [ "$5" = w2 ] || return 1
      echo '{"result":{"tabs":[{"tab_id":"w2:t1","label":"fm-worker"}]}}' ;;
    'pane list --workspace')
      [ "$5" = w2 ] || return 1
      jq -cn --arg pane "$current_pane" '{result:{panes:[{pane_id:$pane,tab_id:"w2:t1"}]}}' ;;
    *) return 1 ;;
  esac
}
route() { fm_backend_herdr_handoff_route one "$journal" worker "$meta" one:w2:p1; }
refused() { if route >/dev/null; then echo "unexpected route for $1" >&2; exit 1; fi; }
parent_reply=w1 current_pane=w2:p1 child_label=$label
unbound=$(route)
mode=two
[ "$(route)" = "$unbound" ] || exit 1
mode=unavailable
[ "$(route)" = "$unbound" ] || exit 1
current_pane=w2:p2 refused unbound-moved-pane
mode=two
fm_backend_herdr_projection_journal_bind "$journal" worker "$(fm_backend_herdr_projection_home_identity "$FM_HOME")" \
  one w2 w2:t1 w2:p1 w1 firstmate "$label" fm-worker
bound=$(route)
[ -n "$bound" ] && [ "$bound" != "$unbound" ] || exit 1
mode=normal
[ "$(route)" = "$bound" ] || exit 1
mode=unavailable refused unreadable-parent
mode=failed-command refused failed-parent-read
parent_reply=w3 refused mismatched-id
current_pane=w2:p2 refused moved-pane
child_label=renamed refused renamed-task
FM_HOME="$FM_HOME/state" refused wrong-home
if fm_backend_herdr_projection_live_binding_matches one "$token" w2 w2:t1 w2:p1 w1 firstmate "$label" fm-worker; then
  echo "handoff weakened the ordering requirement for restart" >&2
  exit 1
fi
ROUTE
  pass "Herdr handoff verifies exact placement across sidebar moves without weakening restart checks"
}

test_lifecycle_waits_for_work_controls() {
  check_lifecycle_waits_for_work_controls relay
  check_lifecycle_waits_for_work_controls resume
}

# FM_TEST_ONLY runs one case, such as the host lifecycle regressions under
# real stock Bash 3.2. The rest of this file is not a 3.2 snapshot suite.
if [ -n "${FM_TEST_ONLY:-}" ]; then
  "$FM_TEST_ONLY"
  exit $?
fi

test_automatic_relaunch_refuses_a_live_agent
test_dead_recovery_matches_the_failed_handoff
test_herdr_live_handoff_identity
test_herdr_unbound_attempt_recovery
test_parked_task_recovers_without_tasktmp
test_automatic_relaunch_refuses_agent_recovered_after_gate
test_relaunch_keeps_profile_without_revalidating_category
test_relay_parks_on_plan_alignment
test_relay_parks_a_blocked_row
test_lifecycle_waits_for_work_controls

test_resume_restores_the_parked_profile
test_exit_and_relaunch_remove_the_dialog_file
test_exit_removes_the_dialog_file_before_releasing_the_lock
test_same_harness_relaunch_keeps_identity_and_reuses_the_endpoint
test_relaunch_bypasses_new_dispatch_hierarchy
test_spawn_respects_tmpdir
test_relaunch_refuses_before_exit_when_the_composer_holds_pending_text
test_relaunch_refuses_before_exit_when_the_composer_state_is_unproven
test_relaunch_from_linked_home_preserves_recorded_worktree
test_relaunch_preserves_durable_task_metadata
test_relaunch_serializes_concurrent_durable_metadata_publication
test_disabled_relaunch_clears_prior_trace_context
test_relaunch_appends_the_progress_note_to_the_instructions
test_relaunch_keeps_each_claude_delivery
test_relaunch_note_inbox_listing_is_safe_on_empty_inbox
test_relaunch_requires_a_note_for_a_ship_task
test_harness_switch_moves_the_record_and_clears_prior_wiring
test_harness_switch_does_not_carry_the_old_profile_axes
test_prefixed_recorded_harness_requires_explicit_replacement
test_same_harness_relaunch_keeps_the_profile_axes
test_signed_out_worker_account_pin_refuses_before_stop
test_worker_account_pin_follows_the_relaunch
test_secondmate_account_pin_follows_relaunch_and_refuses_before_stop
test_exclude_tools_refusals_happen_before_the_agent_stops
test_host_relaunch_preserves_scratch
test_host_park_and_resume_preserves_scratch
test_host_scope_survives_park_and_resume
test_interrupted_park_finishes_the_original_checkpoint
test_expired_parked_pause_retries_after_enqueue
test_explicit_model_wins_over_the_recorded_one
test_control_relaunch_explicitly_resets_profile
test_relaunch_onto_an_unverified_harness_is_refused
test_wiring_removal_failure_refuses_before_replacement_arm
test_turnend_auth_paths_are_owned_by_the_control_adapter
test_secondmate_relaunch_picks_up_the_configured_harness_pin
test_secondmate_claude_relaunch_keeps_local_settings
test_secondmate_relaunch_lands_on_the_per_mate_pin
test_secondmate_relaunch_uses_the_default_for_an_unpinned_mate
test_secondmate_relaunch_with_a_legacy_pin_file_uses_the_first_line
test_secondmate_relaunch_refuses_an_unreadable_configured_pin_before_stop
test_secondmate_relaunch_ignores_invalid_configured_effort_before_stop
test_secondmate_relaunch_onto_a_crewmate_only_adapter_refuses_before_stop
test_explicit_secondmate_harness_ignores_configured_profile_axes
test_ship_relaunch_ignores_the_crew_harness_config
test_spawn_relaunch_without_a_harness_reuses_the_recorded_one
test_spawn_relaunch_preserves_profile_axes
test_spawn_relaunch_of_promoted_scout_uses_the_recorded_branch
test_promoted_scout_relaunch_receives_the_current_delivery_contract
test_missing_worktree_refuses_before_stopping_anything
test_missing_instructions_refuse_before_stopping_anything
test_checkpoint_refusal_leaves_the_record_byte_identical
test_checkpoint_refuses_uninspectable_head_and_status
test_launch_failure_keeps_the_prior_record_and_reports_it
test_prepublication_failure_keeps_concurrent_durable_metadata
test_post_publication_launch_failure_keeps_the_new_record
test_stop_transport_failure_reconciles_a_dead_agent
test_complete_journal_failure_rolls_back_from_durable_phase
test_prepublication_abort_retires_replacement_wiring_and_busy_state
test_journal_records_the_checkpoint_it_proved
test_secondmate_relaunch_checkpoints_child_work_and_spares_the_charter
test_secondmate_relaunch_refuses_an_unmarked_home
test_secondmate_checkpoint_refuses_unreadable_child_state
test_secondmate_checkpoint_ignores_a_vanished_scratch_find_walk
test_concurrent_relaunch_is_refused
test_direct_spawn_relaunch_participates_in_the_lifecycle_lock
test_promotion_participates_in_the_lifecycle_lock_before_metadata_resolution
test_spawn_relaunch_refuses_a_live_agent
test_spawn_relaunch_refuses_a_symlinked_task_record_before_inspection
test_spawn_relaunch_keeps_its_early_meta_lock_continuous
test_spawn_relaunch_refuses_a_pending_authoritative_close
test_spawn_relaunch_refuses_contradicting_flags
test_spawn_relaunch_refuses_an_unrecorded_task
test_spawn_relaunch_refuses_a_pane_outside_the_worktree
test_tmux_refuses_a_window_missing_from_its_session
test_tmux_refuses_a_session_that_cannot_be_found
test_tmux_refuses_when_the_server_is_gone
test_reclaim_refuses_an_unreadable_endpoint
test_pause_confirms_already_absent_herdr_pane
test_herdr_reclaim_adopts_a_pane_that_outlived_its_server
test_herdr_exit_reports_already_stopped_when_the_pane_outlived_its_server
test_herdr_rebind_stays_in_the_recorded_session
test_herdr_reclaim_refuses_an_agent_that_came_back
test_herdr_reclaim_keeps_the_task_whole
test_herdr_reclaim_of_a_secondmate_names_its_own_owner
test_herdr_rebind_failure_from_a_plain_shell_names_the_real_cause
test_relaunch_reverifies_an_already_in_flight_item_instead_of_rewriting_it
test_relaunch_preserves_an_external_hold_on_an_in_flight_task
test_relaunch_moves_a_drifted_item_back_in_flight
test_away_branch_relaunch_accepts_existing_dispatchable_items
