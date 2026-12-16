#!/usr/bin/env bash
# Behavior tests for the primary turn-end supervision guard (docs/turnend-guard.md).
#
# Two layers:
#   PREDICATE  - bin/fm-supervision-lib.sh, the shared beacon/status computation
#                used by fm-guard.sh and by the hook's banner details.
#   HOOK       - bin/fm-turnend-guard.sh, the shared primary hook predicate that
#                scopes in-flight work to the PRIMARY checkout only and requires
#                a live, identity-matched watcher lock plus a fresh beacon.
# All hermetic over temp dirs; no real agent session is invoked.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# shellcheck source=/dev/null
. "$ROOT/bin/fm-supervision-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-turnend-guard)
fm_git_identity fmtest fmtest@example.invalid

REQUIRED_REASON='watcher supervision needs Stop-owned automatic recovery; inspect the hook registration and startup status before ending the turn'
AWAY_REQUIRED_REASON='Away mode owns watcher supervision'

# REQUIRED_REASON is the CLAUDE repair line, so the cases asserting it need
# detect_own to answer claude. CLAUDECODE=1 alone no longer pins that - a
# structural ancestor of a different harness outranks a marker - so those
# invocations also blind the ancestry walk. Only per-pid comm/args/ppid queries
# are answered here; watcher liveness still reaches the real ps.
BLIND_BIN=$(fm_fakebin "$TMP_ROOT/blind-ancestry")
fm_fake_blind_ancestry "$BLIND_BIN"

# --- PREDICATE: bin/fm-supervision-lib.sh -----------------------------------

test_predicate_healthy_no_inflight() {
  local state="$TMP_ROOT/pred-empty/state"
  mkdir -p "$state"
  if fm_supervision_unhealthy "$state" 300; then
    fail "predicate reported unhealthy with zero in-flight tasks"
  fi
  [ "$FM_SUP_IN_FLIGHT" -eq 0 ] || fail "expected zero in-flight, got $FM_SUP_IN_FLIGHT"
  pass "fm_supervision_unhealthy: false with no state/*.meta at all"
}

test_predicate_unhealthy_no_beacon() {
  local state="$TMP_ROOT/pred-nobeat/state"
  mkdir -p "$state"
  : > "$state/task1.meta"
  fm_supervision_unhealthy "$state" 300 || fail "predicate did not fire: in-flight task, beacon never seen"
  [ "$FM_SUP_IN_FLIGHT" -eq 1 ] || fail "expected 1 in-flight, got $FM_SUP_IN_FLIGHT"
  [ "$FM_SUP_WATCHER_FRESH" = false ] || fail "beacon absent must not read as fresh"
  [ "$FM_SUP_BEACON_DESC" = never ] || fail "beacon description should be 'never', got $FM_SUP_BEACON_DESC"
  pass "fm_supervision_unhealthy: true with in-flight task and no beacon ever"
}

test_predicate_uses_one_fleet_query() (
  local_dir="$TMP_ROOT/pred-batch"
  mkdir -p "$local_dir/state"
  cp "$ROOT/bin/fm-supervision-lib.sh" "$local_dir/"
  # shellcheck source=/dev/null
  . "$local_dir/fm-supervision-lib.sh"
  touch "$local_dir/state/"{held,missing,duplicate}.meta
  cat > "$local_dir/fm-tasks-axi.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' '{"schema":"fm-work-supervision.v1","tasks":[
  {"id":"held","needed":false},{"id":"duplicate","needed":false},{"id":"duplicate","needed":false}
]}'
SH
  chmod +x "$local_dir/fm-tasks-axi.sh"
  # shellcheck disable=SC2329 # The sourced predicate invokes this wrapper.
  jq() {
    printf '.\n' >> "$local_dir/jq.calls"
    command jq "$@"
  }
  fm_supervision_status "$local_dir/state"
  assert_equals 2 "$FM_SUP_IN_FLIGHT" "only a unique hold exempts a task"
  assert_equals . "$(cat "$local_dir/jq.calls")" "one jq reads the whole snapshot"
  pass "supervision: one JSON query exempts only tasks with unique proven holds"
)

test_predicate_unhealthy_stale_beacon() {
  local state="$TMP_ROOT/pred-stale/state"
  mkdir -p "$state"
  : > "$state/task1.meta"
  touch -t 202001010000 "$state/.last-watcher-beat"
  fm_supervision_unhealthy "$state" 300 || fail "predicate did not fire: in-flight task, beacon far outside grace"
  [ "$FM_SUP_WATCHER_FRESH" = false ] || fail "an ancient beacon must not read as fresh"
  pass "fm_supervision_unhealthy: true with in-flight task and a beacon far outside the grace window"
}

test_predicate_healthy_fresh_beacon() {
  local state="$TMP_ROOT/pred-fresh/state"
  mkdir -p "$state"
  : > "$state/task1.meta"
  touch "$state/.last-watcher-beat"
  if fm_supervision_unhealthy "$state" 300; then
    fail "predicate fired despite a fresh beacon"
  fi
  [ "$FM_SUP_WATCHER_FRESH" = true ] || fail "a beacon touched just now must read as fresh"
  pass "fm_supervision_unhealthy: false with in-flight task and a fresh beacon"
}

test_predicate_queue_pending_flag() {
  local state="$TMP_ROOT/pred-queue/state"
  mkdir -p "$state"
  fm_supervision_status "$state" 300
  [ "$FM_SUP_QUEUE_PENDING" = false ] || fail "empty/absent wake queue must not read as pending"
  printf 'record\n' > "$state/.wake-queue"
  fm_supervision_status "$state" 300
  [ "$FM_SUP_QUEUE_PENDING" = true ] || fail "a non-empty wake queue must read as pending"
  pass "fm_supervision_status: FM_SUP_QUEUE_PENDING tracks state/.wake-queue"
}

test_predicate_x_mode_needs_supervision() {
  local state="$TMP_ROOT/pred-x-mode/state"
  mkdir -p "$state"
  : > "$state/x-watch.check.sh"
  fm_supervision_needed "$state" 300 || fail "X-mode relay poll did not register as supervision need"
  [ "$FM_SUP_IN_FLIGHT" -eq 0 ] || fail "X-mode relay poll must not count as an in-flight task"
  [ "$FM_SUP_NEEDED" = true ] || fail "X-mode relay poll must set FM_SUP_NEEDED"
  fm_supervision_unhealthy "$state" 300 || fail "X-mode relay poll with no beacon must be unhealthy"
  pass "fm_supervision_needed: X-mode relay poll needs supervision"
}

test_predicate_source_needs_supervision() {
  local state="$TMP_ROOT/pred-source/state"
  mkdir -p "$state/procevent"
  : > "$state/procevent/source-only.source"
  fm_supervision_unhealthy "$state" 300 || fail "registered source with no beacon must be unhealthy"
  [ "$FM_SUP_IN_FLIGHT" -eq 0 ] || fail "a process-event source must not count as a task"
  [ "$FM_SUP_SOURCES" -eq 1 ] || fail "expected one registered process-event source"
  pass "fm_supervision_unhealthy: source-only home needs supervision"
}

# Register a custom check the way an operator does, through the real
# bin/fm-check-register.sh, so these cases bind to the shipped registration
# artifacts rather than to a hand-written imitation of them.
register_custom_check() {
  local state=$1 id=$2
  printf '#!/usr/bin/env bash\nexit 0\n' > "$state/$id.check.sh"
  chmod 700 "$state/$id.check.sh"
  FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-check-register.sh" "$id" >/dev/null \
    || fail "fm-check-register.sh could not register $id"
}

test_predicate_registered_check_needs_supervision() {
  local state="$TMP_ROOT/pred-check/state"
  mkdir -p "$state"
  register_custom_check "$state" issue-comments
  fm_supervision_needed "$state" 300 || fail "a registered custom check did not register as supervision need"
  [ "$FM_SUP_IN_FLIGHT" -eq 0 ] || fail "a registered custom check must not count as an in-flight task"
  [ "$FM_SUP_CHECKS" -eq 1 ] || fail "expected one registered custom check, got $FM_SUP_CHECKS"
  fm_supervision_unhealthy "$state" 300 || fail "a registered custom check with no beacon must be unhealthy"
  pass "fm_supervision_needed: a registered custom check needs supervision with no task in flight"
}

test_predicate_registered_check_survives_rebinding_drift() {
  local state="$TMP_ROOT/pred-check-drift/state"
  mkdir -p "$state"
  register_custom_check "$state" issue-comments
  printf '#!/usr/bin/env bash\necho drifted\n' > "$state/issue-comments.check.sh"
  fm_supervision_needed "$state" 300 \
    || fail "an edited registered check must keep supervision on so the sweep can report the rejection"
  [ "$FM_SUP_CHECKS" -eq 1 ] || fail "expected the edited check to stay counted, got $FM_SUP_CHECKS"
  pass "fm_supervision_needed: a registered check whose bytes drifted still needs supervision"
}

test_predicate_unregistered_check_needs_nothing() {
  local state="$TMP_ROOT/pred-check-unregistered/state"
  mkdir -p "$state"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$state/rogue.check.sh"
  chmod 700 "$state/rogue.check.sh"
  if fm_supervision_needed "$state" 300; then
    fail "a check with no trust binding must not arm supervision"
  fi
  [ "$FM_SUP_CHECKS" -eq 0 ] || fail "an unregistered check must not be counted, got $FM_SUP_CHECKS"
  pass "fm_supervision_needed: false for a check.sh with no registration binding"
}

test_predicate_task_pr_poll_is_not_a_custom_check() {
  local state="$TMP_ROOT/pred-pr-poll/state"
  mkdir -p "$state"
  : > "$state/task1.meta"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$state/task1.check.sh"
  chmod 700 "$state/task1.check.sh"
  : > "$state/task1.pr-poll"
  fm_supervision_needed "$state" 300 || fail "the in-flight task itself must need supervision"
  [ "$FM_SUP_IN_FLIGHT" -eq 1 ] || fail "expected the task to be the one in-flight need, got $FM_SUP_IN_FLIGHT"
  [ "$FM_SUP_CHECKS" -eq 0 ] || fail "a task PR poll must not count as a registered custom check"
  pass "fm_supervision_needed: a task PR poll without a trust binding is not a registered custom check"
}

test_predicate_relay_shim_is_not_a_custom_check() {
  local state="$TMP_ROOT/pred-relay-not-custom/state"
  mkdir -p "$state"
  : > "$state/x-watch.check.sh"
  fm_supervision_needed "$state" 300 || fail "the relay poll must still need supervision"
  [ "$FM_SUP_CHECKS" -eq 0 ] || fail "the relay shim keeps its own trust path and must not be counted as a custom check"
  pass "fm_supervision_status: the relay shim is not counted as a registered custom check"
}

# --- HOOK: bin/fm-turnend-guard.sh ------------------------------------------
#
# Each scenario gets its own directory carrying a copy of the two guard scripts
# under bin/, so the hook (invoked by absolute path) resolves its own FM_ROOT to
# that scenario dir regardless of the test's cwd.

install_guard_scripts() {
  local dir=$1
  mkdir -p "$dir/bin"
  cp "$ROOT/bin/fm-turnend-guard.sh" "$dir/bin/fm-turnend-guard.sh"
  cp "$ROOT/bin/fm-operational-input.sh" "$dir/bin/fm-operational-input.sh"
  cp "$ROOT/bin/fm-supervision-instructions.sh" "$dir/bin/fm-supervision-instructions.sh"
  cp "$ROOT/bin/fm-harness.sh" "$dir/bin/fm-harness.sh"
  cp "$ROOT/bin/fm-primary-scope-lib.sh" "$dir/bin/fm-primary-scope-lib.sh"
  cp "$ROOT/bin/fm-supervision-lib.sh" "$dir/bin/fm-supervision-lib.sh"
  cp "$ROOT/bin/fm-supervision-engine-lib.sh" "$dir/bin/fm-supervision-engine-lib.sh"
  cp "$ROOT/bin/fm-wake-lib.sh" "$dir/bin/fm-wake-lib.sh"
  cp "$ROOT/bin/fm-path-lib.sh" "$dir/bin/fm-path-lib.sh"
  cp "$ROOT/bin/fm-hook-host-lib.sh" "$dir/bin/fm-hook-host-lib.sh"
  cp "$ROOT/bin/fm-session-lock-lib.sh" "$dir/bin/fm-session-lock-lib.sh"
  cp "$ROOT/bin/fm-pr-lib.sh" "$dir/bin/fm-pr-lib.sh"
  cp "$ROOT/bin/fm-check-lib.sh" "$dir/bin/fm-check-lib.sh"
  cp "$ROOT/bin/fm-codex-native-lib.sh" "$dir/bin/fm-codex-native-lib.sh"
  cp "$ROOT/bin/fm-diag.sh" "$dir/bin/fm-diag.sh"
  # Launch probe sibling of; keep it next to the copy so a
  # fixture that ever verifies an executable does not source a missing file.
  cp "$ROOT/bin/fm-timeout-lib.sh" "$dir/bin/fm-timeout-lib.sh"
  mkdir -p "$dir/docs"
  cp -R "$ROOT/docs/supervision-protocols" "$dir/docs/supervision-protocols"
  chmod +x "$dir/bin/fm-turnend-guard.sh" "$dir/bin/fm-operational-input.sh" "$dir/bin/fm-supervision-instructions.sh" "$dir/bin/fm-harness.sh"
}

# The tracked Codex hook runs under `bash -lc`, whose login profile rebuilds
# PATH. The isolated test profile has none, so a jq the operator's own profile
# puts on PATH would be missing and the hook would stand down. This profile
# keeps the suite's PATH for the login shell.
codex_login_home() {
  local home="$TMP_ROOT/codex-login-profile"
  mkdir -p "$home"
  printf 'PATH=%q\nexport PATH\n' "$PATH" > "$home/.bash_profile"
  printf '%s\n' "$home"
}

mark_codex_hook_root() {
  local dir=$1
  mkdir -p "$dir/.codex"
  printf '{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"fm-turnend-guard.sh"}]}]}}\n' > "$dir/.codex/hooks.json"
}

# A primary-shaped checkout: plain (non-worktree) git repo, AGENTS.md, bin/,
# state/ - everything the hook's scoping check requires to treat it as primary.
make_primary_dir() {
  local dir=$1
  mkdir -p "$dir/state"
  git init -q "$dir"
  git -C "$dir" commit -q --allow-empty -m init
  : > "$dir/AGENTS.md"
  install_guard_scripts "$dir"
  printf '%s\n' "$dir"
}

# Same shape as primary, plus the .fm-secondmate-home marker bin/fm-home-seed.sh
# writes at seed time (regardless of treehouse-lease or git-clone acquisition).
make_secondmate_dir() {
  local dir=$1
  make_primary_dir "$dir" >/dev/null
  printf 'sm-test-1\n' > "$dir/.fm-secondmate-home"
  printf '%s\n' "$dir"
}

# A genuine linked `git worktree` of a base repo - the shape bin/fm-spawn.sh
# always hands crewmate/scout tasks working on firstmate itself. git-dir and
# git-common-dir differ here, unlike a plain checkout.
make_crewmate_worktree_dir() {
  local base=$1 dir=$2
  fm_git_worktree "$base" "$dir" fm/turnend-guard-test-branch
  mkdir -p "$dir/state"
  : > "$dir/AGENTS.md"
  install_guard_scripts "$dir"
  printf '%s\n' "$dir"
}

# A secondmate home's OWN child crew/scout worktree: a genuine linked git
# worktree of the secondmate home, so git-dir != git-common-dir exactly as for a
# main-home child worktree. A child worktree never carries the gitignored
# .fm-secondmate-home marker, so the marker force-include never fires for it and
# it stays exempt through the linked-worktree git-dir test.
make_secondmate_child_worktree_dir() {
  local home=$1 dir=$2
  git -C "$home" worktree add --quiet -b fm/turnend-secondmate-child "$dir"
  mkdir -p "$dir/state"
  : > "$dir/AGENTS.md"
  install_guard_scripts "$dir"
  printf '%s\n' "$dir"
}

# A treehouse-leased secondmate HOME: a genuine linked `git worktree` (git-dir !=
# git-common-dir, exactly like a default treehouse-leased home) that DOES carry a
# valid .fm-secondmate-home marker. This is the production topology the plain
# git-init secondmate fixture cannot represent; the guard must force-INCLUDE it
# as a guarded primary via the marker, not exempt it as a linked worktree.
make_secondmate_linked_home_dir() {
  local base=$1 dir=$2
  fm_git_worktree "$base" "$dir" fm/turnend-secondmate-linked-home
  mkdir -p "$dir/state"
  : > "$dir/AGENTS.md"
  install_guard_scripts "$dir"
  printf 'sm-linked-1\n' > "$dir/.fm-secondmate-home"
  printf '%s\n' "$dir"
}

run_hook() {
  local dir=$1 stop_active=$2 home
  home=$(cd "$dir" && pwd)
  printf '{"stop_hook_active":%s}' "$stop_active" | PATH="$BLIND_BIN:$PATH" CLAUDECODE=1 FM_HOME="$home" bash "$dir/bin/fm-turnend-guard.sh" 2>&1
}

nonexistent_pid() {
  local pid=999999
  while kill -0 "$pid" 2>/dev/null; do
    pid=$((pid + 1))
  done
  printf '%s\n' "$pid"
}

watcher_identity() {
  local dir=$1 pid=$2
  FM_STATE_OVERRIDE="$dir/state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$dir/bin/fm-wake-lib.sh" "$pid"
}

record_watcher_lock() {
  local dir=$1 pid=$2 identity=$3 root bin_dir
  root=$(cd "$dir" && pwd)
  bin_dir=$(cd "$dir/bin" && pwd)
  mkdir -p "$dir/state/.watch.lock"
  printf '%s\n' "$pid" > "$dir/state/.watch.lock/pid"
  printf '%s\n' "$root" > "$dir/state/.watch.lock/fm-home"
  printf '%s\n' "$bin_dir/fm-watch.sh" > "$dir/state/.watch.lock/watcher-path"
  printf '%s\n' "$identity" > "$dir/state/.watch.lock/pid-identity"
}

test_hook_silent_when_no_work_in_flight() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-idle")
  out=$(run_hook "$dir" false); status=$?
  expect_code 0 "$status" "hook must exit 0 with no in-flight work"
  [ -z "$out" ] || fail "hook produced output with no in-flight work: $out"
  pass "fm-turnend-guard: silent no-op with nothing in flight"
}

test_hook_blocks_when_fresh_beacon_has_no_live_lock() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-fresh-no-lock")
  : > "$dir/state/task1.meta"
  touch "$dir/state/.last-watcher-beat"
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "hook must block when a fresh beacon has no live watcher lock"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  pass "fm-turnend-guard: blocks when a fresh beacon has no live watcher lock"
}

test_hook_blocks_source_only_home() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-source-only")
  mkdir -p "$dir/state/procevent"
  : > "$dir/state/procevent/source-only.source"
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "non-Claude hook must block when a source-only home has no watcher"
  assert_contains "$out" "1 process-event source(s) registered" "block reason must identify the source-only supervision need"
  pass "fm-turnend-guard: non-Claude path blocks a source-only home"
}

test_hook_blocks_when_dead_lock_has_fresh_beacon() {
  local dir dead out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-dead-lock-fresh")
  dead=$(nonexistent_pid)
  : > "$dir/state/task1.meta"
  record_watcher_lock "$dir" "$dead" "dead watcher identity"
  touch "$dir/state/.last-watcher-beat"
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "hook must block when the watcher lock pid is dead despite a fresh beacon"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  pass "fm-turnend-guard: blocks on a dead watcher lock even when the beacon is fresh"
}

test_hook_silent_with_live_lock_and_fresh_beacon() {
  local dir pid identity out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-live-lock-fresh")
  : > "$dir/state/task1.meta"
  # A healthy Stop must never ask the fleet owner for its potentially slow read.
  cat > "$dir/bin/fm-tasks-axi.sh" <<'EOF'
#!/usr/bin/env bash
: > "$FM_HOME/snapshot-read"
printf '{"schema":"fm-work-supervision.v1","tasks":[]}\n'
EOF
  chmod +x "$dir/bin/fm-tasks-axi.sh"
  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify live watcher holder"
  }
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"
  out=$(run_hook "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "hook must exit 0 with a live identity-matched watcher lock and fresh beacon"
  [ -z "$out" ] || fail "hook produced output despite a live fresh watcher lock: $out"
  [ ! -e "$dir/snapshot-read" ] || fail "healthy Stop performed a fleet snapshot read"
  pass "fm-turnend-guard: silent no-op with a live watcher lock and fresh beacon"
}

test_hook_non_claude_health_ignores_claude_budget_contention() {
  local dir home pid identity holder harness payload out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-non-claude-budget-contention")
  home=$(cd "$dir" && pwd)
  : > "$dir/state/task1.meta"
  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify non-Claude contention watcher"
  }
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"
  printf 'session=claude-episode\ncount=3\nepoch=9\n' > "$dir/state/.turnend-claude-blocks"
  printf 'notice-state\n' > "$dir/state/.claude-autoarm-failure-notified"
  printf 'alarm-state\n' > "$dir/state/.claude-autoarm-failure-alarmed"
  sleep 60 &
  holder=$!
  mkdir -p "$dir/state/.turnend-claude-blocks.lock"
  printf '%s\n' "$holder" > "$dir/state/.turnend-claude-blocks.lock/pid"
  while IFS='|' read -r harness payload; do
    out=$(printf '%s' "$payload" | FM_HOME="$home" bash "$dir/bin/fm-turnend-guard.sh" 2>&1); status=$?
    expect_code 0 "$status" "$harness healthy path must ignore Claude budget-lock contention"
    [ -z "$out" ] || fail "$harness healthy path produced output: $out"
    [ "$(cat "$dir/state/.turnend-claude-blocks")" = $'session=claude-episode\ncount=3\nepoch=9' ] \
      || fail "$harness healthy path mutated the Claude block budget"
    [ "$(cat "$dir/state/.claude-autoarm-failure-notified")" = notice-state ] \
      || fail "$harness healthy path mutated the Claude failure notice"
    [ "$(cat "$dir/state/.claude-autoarm-failure-alarmed")" = alarm-state ] \
      || fail "$harness healthy path mutated the Claude attended alarm"
    [ "$(cat "$dir/state/.turnend-claude-blocks.lock/pid")" = "$holder" ] \
      || fail "$harness healthy path replaced the Claude budget-lock owner"
  done <<EOF
default|{"stop_hook_active":false}
Codex|{"cwd":"$dir","stop_hook_active":false}
OpenCode|{"stop_hook_active":false}
Pi|{"stop_hook_active":false}
omp|{"stop_hook_active":false}
Grok|{"sessionId":"grok-session","stopHookActive":false}
Kimi|{"stop_hook_active":false}
EOF
  kill "$holder" "$pid" 2>/dev/null || true
  wait "$holder" "$pid" 2>/dev/null || true
  pass "fm-turnend-guard: healthy non-Claude harness paths ignore Claude episode contention"
}

test_hook_blocks_with_live_lock_and_stale_beacon() {
  local dir pid identity out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-live-lock-stale")
  : > "$dir/state/task1.meta"
  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify live watcher holder"
  }
  record_watcher_lock "$dir" "$pid" "$identity"
  touch -t 202001010000 "$dir/state/.last-watcher-beat"
  out=$(run_hook "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "hook must block when a live watcher lock has an ancient beacon"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  pass "fm-turnend-guard: blocks on a live watcher lock with an ancient beacon"
}

test_hook_blocks_when_unhealthy_in_primary() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-block")
  : > "$dir/state/task1.meta"
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "hook must block (exit 2) when in-flight work has no live watcher"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  assert_contains "$out" "TURN WOULD END BLIND" "block banner must read as an alarm"
  pass "fm-turnend-guard: blocks with the exact required reason in the primary when unhealthy"
}

test_hook_blocks_from_fm_home_state() {
  local dir home out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-fm-home")
  home="$TMP_ROOT/hook-fm-home-op"
  mkdir -p "$home/state"
  : > "$home/state/task1.meta"
  out=$(printf '{"stop_hook_active":false}' | PATH="$BLIND_BIN:$PATH" CLAUDECODE=1 FM_HOME="$home" bash "$dir/bin/fm-turnend-guard.sh" 2>&1); status=$?
  expect_code 2 "$status" "hook must inspect the active FM_HOME state dir"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  pass "fm-turnend-guard: blocks from active FM_HOME state, not only repo-root state"
}

test_hook_x_mode_reason_sources_cadence() {
  local dir home out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-x-mode")
  home=$(cd "$dir" && pwd)
  mkdir -p "$dir/config"
  : > "$dir/config/x-mode.env"
  : > "$dir/state/task1.meta"
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "hook must block when in-flight X-mode work has no live watcher"
  assert_contains "$out" "source '$home/config/x-mode.env' first" "block reason must source the effective X-mode cadence"
  pass "fm-turnend-guard: X-mode repair reason sources the cadence config"
}

test_hook_x_mode_only_blocks_in_default_mode() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-x-mode-only")
  : > "$dir/state/x-watch.check.sh"
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "default hook mode must block an X-mode-only blind turn"
  assert_contains "$out" "X-mode relay polling needs supervision" "X-mode-only blind stop must identify its supervision need"
  pass "fm-turnend-guard: X-mode-only supervision remains guarded in default mode"
}

test_hook_registered_check_only_blocks_with_check_banner() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-check-only")
  register_custom_check "$dir/state" issue-comments
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "default hook mode must block a registered-check-only blind turn"
  assert_contains "$out" "1 registered custom check(s), but no live watcher" "check-only blind stop must identify its supervision need"
  assert_not_contains "$out" "X-mode relay polling needs supervision" "check-only blind stop must not be misreported as relay polling"
  pass "fm-turnend-guard: registered-check-only supervision is named in the block banner"
}

test_hook_ignores_repo_state_when_fm_home_set() {
  local dir home out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-fm-home-ignore-root")
  home="$TMP_ROOT/hook-fm-home-quiet"
  mkdir -p "$home/state"
  : > "$dir/state/task1.meta"
  out=$(printf '{"stop_hook_active":false}' | FM_HOME="$home" bash "$dir/bin/fm-turnend-guard.sh" 2>&1); status=$?
  expect_code 0 "$status" "hook must ignore repo-root state when FM_HOME selects another state dir"
  [ -z "$out" ] || fail "hook produced output from stale repo-root state despite FM_HOME: $out"
  pass "fm-turnend-guard: ignores stale repo-root state when FM_HOME is set"
}

test_hook_uses_state_override() {
  local dir home state out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-state-override")
  home="$TMP_ROOT/hook-state-override-home"
  state="$TMP_ROOT/hook-state-override-active"
  mkdir -p "$home/state" "$state"
  : > "$state/task1.meta"
  out=$(printf '{"stop_hook_active":false}' | PATH="$BLIND_BIN:$PATH" CLAUDECODE=1 FM_HOME="$home" FM_STATE_OVERRIDE="$state" bash "$dir/bin/fm-turnend-guard.sh" 2>&1); status=$?
  expect_code 2 "$status" "hook must let FM_STATE_OVERRIDE win over FM_HOME/state"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  pass "fm-turnend-guard: uses FM_STATE_OVERRIDE ahead of FM_HOME/state"
}

test_hook_loop_guard_allows_retry() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-loopguard")
  : > "$dir/state/task1.meta"
  out=$(run_hook "$dir" true); status=$?
  expect_code 0 "$status" "hook must allow the stop when stop_hook_active is already true"
  [ -z "$out" ] || fail "hook produced output on the loop-guarded retry: $out"
  pass "fm-turnend-guard: stop_hook_active=true always allows the stop (never blocks twice in one turn)"
}

# A secondmate's OWN home runs a primary firstmate session and must be guarded
# exactly like the main primary. This was the guard's proven blind spot: the
# .fm-secondmate-home marker used to early-exit here, so an overnight secondmate
# could end a turn with an unsupervised child and sit blind. Removing that marker
# check makes the guard fire, mirroring the cd-guard.
test_hook_blocks_in_secondmate_own_home() {
  local dir out status
  dir=$(make_secondmate_dir "$TMP_ROOT/hook-secondmate")
  : > "$dir/state/task1.meta"
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "hook must guard a secondmate's own home like the main primary when unhealthy"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  assert_contains "$out" "TURN WOULD END BLIND" "block banner must read as an alarm"
  pass "fm-turnend-guard: blocks a blind turn end in a secondmate's own home (.fm-secondmate-home no longer excludes it)"
}

# Idle-by-default: an empty-queue secondmate has no in-flight meta, so the guard
# exits at the in-flight gate - never forcing a busy continuation loop.
test_hook_silent_in_idle_secondmate_home() {
  local dir out status
  dir=$(make_secondmate_dir "$TMP_ROOT/hook-secondmate-idle")
  out=$(run_hook "$dir" false); status=$?
  expect_code 0 "$status" "hook must stay silent in an idle, empty-queue secondmate home"
  [ -z "$out" ] || fail "idle secondmate home produced guard output: $out"
  pass "fm-turnend-guard: idle-by-default - silent in a secondmate home with nothing in flight"
}

# The stop_hook_active loop guard bounds the secondmate to one forced
# continuation per turn, exactly as it does for the main primary - no wedged,
# un-endable session.
test_hook_secondmate_loop_guard_allows_retry() {
  local dir out status
  dir=$(make_secondmate_dir "$TMP_ROOT/hook-secondmate-loopguard")
  : > "$dir/state/task1.meta"
  out=$(run_hook "$dir" true); status=$?
  expect_code 0 "$status" "hook must allow the stop in a secondmate home when stop_hook_active is already true"
  [ -z "$out" ] || fail "secondmate loop-guarded retry produced output: $out"
  pass "fm-turnend-guard: stop_hook_active=true allows the stop in a secondmate home (never blocks twice in one turn)"
}

# The guard's half of the deferred-death recovery loop in a secondmate home,
# proven deterministically without a live model or any daemon: silent while the
# watcher is live (the secondmate ends its turn and relies on the background
# re-invoke), then blocks to force the re-arm once the watcher has exited and a
# second child event lands. The live half - that Claude Code autonomously
# re-invokes the model when the background watcher exits (Mechanism A) - is a
# harness property recorded empirically in docs/turnend-guard.md; it needs a live
# session and cannot be a hermetic CI assertion.
test_hook_secondmate_reinvoke_recovery_loop() {
  local dir pid identity out status
  dir=$(make_secondmate_dir "$TMP_ROOT/hook-secondmate-reinvoke")
  : > "$dir/state/child1.meta"
  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify live watcher holder"
  }
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"
  out=$(run_hook "$dir" false); status=$?
  expect_code 0 "$status" "secondmate turn must end silently while its watcher is live (Stop #1)"
  [ -z "$out" ] || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "guard nagged a healthy secondmate at Stop #1: $out"
  }
  # The watcher exits on the wake (its normal lifecycle) and a SECOND child event
  # lands. On the re-invoked recovery turn the secondmate must re-arm; if it did
  # not, the guard blocks that turn's end and forces the re-arm (Stop #2).
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  rm -rf "$dir/state/.watch.lock"
  : > "$dir/state/child2.meta"
  touch "$dir/state/.last-watcher-beat"
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "secondmate recovery turn must not end blind after the watcher exits (Stop #2)"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  pass "fm-turnend-guard: secondmate deferred-death recovery - silent while watched, forces re-arm once the watcher exits"
}

# The marker force-include must guard only the secondmate's OWN home, never its
# children: a secondmate's linked crew/scout worktree carries no marker, so it
# stays exempt by the same git-dir/git-common-dir test that exempts the main
# home's children.
test_hook_silent_in_secondmate_child_worktree() {
  local home dir out status
  home=$(make_secondmate_dir "$TMP_ROOT/hook-sm-child-home")
  dir="$TMP_ROOT/hook-sm-child-wt"
  make_secondmate_child_worktree_dir "$home" "$dir" >/dev/null
  : > "$dir/state/task1.meta"
  out=$(run_hook "$dir" false); status=$?
  expect_code 0 "$status" "hook must stay exempt in a secondmate's own child crew/scout worktree"
  [ -z "$out" ] || fail "hook produced output inside a secondmate's child worktree: $out"
  pass "fm-turnend-guard: inert in a secondmate's own child worktree (linked git worktree) even when unhealthy"
}

# THE regression the plain git-init fixtures masked: a treehouse-leased secondmate
# home is a genuine LINKED worktree (git-dir != git-common-dir), which the
# remove-only form wrongly exempted. With the marker force-include, its own
# primary session is GUARDED. The test asserts the fixture really is a linked
# worktree so it can never silently regress back into a plain-checkout shape.
test_hook_blocks_in_treehouse_leased_secondmate_home() {
  local base dir gd gcd out status
  base="$TMP_ROOT/hook-sm-leased-base"
  dir="$TMP_ROOT/hook-sm-leased-home"
  make_secondmate_linked_home_dir "$base" "$dir" >/dev/null
  gd=$(git -C "$dir" rev-parse --git-dir)
  gcd=$(git -C "$dir" rev-parse --git-common-dir)
  [ "$gd" != "$gcd" ] || fail "leased-home fixture must be a linked worktree (git-dir != git-common-dir), got equal: $gd"
  : > "$dir/state/task1.meta"
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "hook must GUARD a treehouse-leased (linked) secondmate home via its marker when unhealthy"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  assert_contains "$out" "TURN WOULD END BLIND" "block banner must read as an alarm"
  pass "fm-turnend-guard: blocks a blind turn end in a treehouse-leased LINKED secondmate home (marker force-include)"
}

# Anti-spoof: a linked worktree with an INVALID (empty) marker must NOT be
# force-included. Marker validation rejects it, so it falls through to the
# linked-worktree exemption and stays exempt - a stray/empty marker file can
# never spoof a child worktree into being guarded.
test_hook_exempts_linked_worktree_with_stray_marker() {
  local base dir out status
  base="$TMP_ROOT/hook-stray-marker-base"
  dir="$TMP_ROOT/hook-stray-marker-wt"
  make_crewmate_worktree_dir "$base" "$dir" >/dev/null
  : > "$dir/.fm-secondmate-home"
  : > "$dir/state/task1.meta"
  out=$(run_hook "$dir" false); status=$?
  expect_code 0 "$status" "an empty/invalid marker must not spoof force-inclusion in a linked worktree"
  [ -z "$out" ] || fail "stray empty marker wrongly force-included a linked worktree: $out"
  pass "fm-turnend-guard: an invalid (empty) marker cannot spoof inclusion; linked worktree stays exempt"
}

# Anti-spoof under any locale: a NON-ASCII marker id must be REJECTED by the
# ASCII-only (C-collation) allowlist, so it can never force-include a linked
# worktree even where the ambient locale's collation would treat it as a letter.
# Rejection -> git-dir exemption -> the linked worktree stays exempt.
test_hook_exempts_linked_worktree_with_non_ascii_marker() {
  local base dir out status
  base="$TMP_ROOT/hook-nonascii-marker-base"
  dir="$TMP_ROOT/hook-nonascii-marker-wt"
  make_crewmate_worktree_dir "$base" "$dir" >/dev/null
  printf 'caf\xc3\xa9\n' > "$dir/.fm-secondmate-home"
  : > "$dir/state/task1.meta"
  out=$(run_hook "$dir" false); status=$?
  expect_code 0 "$status" "a non-ASCII marker id must not spoof force-inclusion in a linked worktree"
  [ -z "$out" ] || fail "non-ASCII marker wrongly force-included a linked worktree: $out"
  pass "fm-turnend-guard: a non-ASCII marker cannot spoof inclusion; linked worktree stays exempt"
}

test_hook_silent_in_crewmate_worktree() {
  local base dir out status
  base="$TMP_ROOT/hook-crew-base"
  dir="$TMP_ROOT/hook-crew-wt"
  make_crewmate_worktree_dir "$base" "$dir" >/dev/null
  : > "$dir/state/task1.meta"
  out=$(run_hook "$dir" false); status=$?
  expect_code 0 "$status" "hook must never block inside a crewmate task worktree"
  [ -z "$out" ] || fail "hook produced output inside a crewmate task worktree: $out"
  pass "fm-turnend-guard: inert in a crewmate/scout task worktree (linked git worktree) even when unhealthy"
}

test_hook_silent_without_jq() {
  local dir out status fakebin tool tool_path
  dir=$(make_primary_dir "$TMP_ROOT/hook-nojq")
  : > "$dir/state/task1.meta"
  fakebin=$(fm_fakebin "$TMP_ROOT/hook-nojq-fake")
  for tool in bash sh git cat printf date uname stat mkdir dirname; do
    tool_path=$(command -v "$tool") || fail "test host must provide $tool"
    ln -s "$tool_path" "$fakebin/$tool"
  done
  out=$(printf '{"stop_hook_active":false}' | PATH="$fakebin" bash "$dir/bin/fm-turnend-guard.sh" 2>&1)
  status=$?
  expect_code 0 "$status" "hook must fail open (exit 0) when jq is unavailable"
  [ -z "$out" ] || fail "hook produced output without jq: $out"
  pass "fm-turnend-guard: fails open (never blocks) when jq is missing"
}

test_hook_silent_without_stdin() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-nostdin")
  : > "$dir/state/task1.meta"
  out=$(bash "$dir/bin/fm-turnend-guard.sh" < /dev/null 2>&1); status=$?
  expect_code 0 "$status" "hook must exit 0 on empty/absent stdin"
  [ -z "$out" ] || fail "hook produced output on empty stdin: $out"
  pass "fm-turnend-guard: silent no-op on empty stdin"
}

test_hook_runs_fast() {
  local dir elapsed_s blind_ps="$BLIND_BIN/ps" BLIND_BIN
  dir=$(make_primary_dir "$TMP_ROOT/hook-timing")
  : > "$dir/state/task1.meta"
  BLIND_BIN=$(fm_fakebin "$dir/ps-probe")
  cat > "$BLIND_BIN/ps" <<SH
#!/usr/bin/env bash
case "\$*" in
  '-A -ww -o pid=PID -o ppid=PPID '*) printf '%s\n' snapshot >> "$dir/ancestry" ;;
esac
exec "$blind_ps" "\$@"
SH
  chmod +x "$BLIND_BIN/ps"
  # Bash SECONDS crosses whole-second boundaries during the measurement, so
  # it can report three seconds for a run that took less than three.
  elapsed_s=$(
    export LC_ALL=C
    { time -p run_hook "$dir" false >/dev/null; } 2>&1 | awk '$1 == "real" { print $2 }'
  )
  [ ! -s "$dir/ancestry" ] || fail 'Stop scanned process ancestry for a home without a session lock'
  awk -v elapsed="$elapsed_s" 'BEGIN { exit !(elapsed ~ /^[0-9]+\.[0-9]+$/ && elapsed < 3) }' \
    || fail "hook took ${elapsed_s:-unknown}s, expected well under a second (generous 3s CI margin)"
  pass "fm-turnend-guard: runs well under the generous timing margin (${elapsed_s}s)"
}








# Grok loads Claude-compatible settings, so a TRACKED .claude/settings.json entry
# that also has a .grok/hooks/ counterpart must refuse to run under Grok, or the
# home gets a duplicate path. The regression this pins: the guard once tested
# GROK_AGENT alone, which a grok 1.0.0 HOOK process does not carry, so the
# Claude-only Stop auto-arm ran synchronously under Grok, foregrounded the
# watcher, and wedged the Grok turn for its declared 28800-second timeout.
#
# bin/fm-subagent-pretool-check.sh and bin/fm-primary-write-pretool-check.sh
# are the deliberate exceptions: Grok has no counterpart registration, so
# guarding them would REMOVE the guard from Grok rather than deduplicate it
# (docs/subagent-guard.md "Known residual gap", docs/primary-write-guard.md).
# They are asserted to stay unguarded so an exception cannot be closed silently.
test_codex_hook_uses_process_pwd_when_payload_cwd_is_outside_root() {
  local settings command dir expected_root outside payload out status
  settings="$ROOT/.codex/hooks.json"
  [ -f "$settings" ] || fail "tracked .codex/hooks.json is missing"
  command=$(jq -r '.hooks.Stop[0].hooks[0].command // empty' "$settings")
  [ -n "$command" ] || fail "Stop hook command is missing from .codex/hooks.json"
  dir=$(make_primary_dir "$TMP_ROOT/codex-hook-root")
  mark_codex_hook_root "$dir"
  expected_root=$(cd "$dir" && pwd -P)
  outside="$TMP_ROOT/codex-hook-outside"
  mkdir -p "$outside"
  cat > "$dir/bin/fm-turnend-guard.sh" <<'EOF'
#!/usr/bin/env bash
printf 'guard=%s\n' "$0"
cat
EOF
  chmod +x "$dir/bin/fm-turnend-guard.sh"
  payload=$(jq -cn --arg cwd "$outside" '{cwd:$cwd,stop_hook_active:false}')
  out=$(printf '%s' "$payload" | (cd "$dir" && HOME="$(codex_login_home)" bash -c "$command") 2>&1); status=$?
  expect_code 0 "$status" "codex hook must execute successfully when payload cwd is outside the firstmate root"
  assert_contains "$out" "guard=$expected_root/bin/fm-turnend-guard.sh" "codex hook must use the hook process root"
  assert_contains "$out" "$payload" "codex hook must pass the original payload to the guard"
  pass ".codex/hooks.json: Stop hook uses hook process root when payload cwd is outside"
}

test_codex_hook_ignores_nested_git_root_guard() {
  local settings command dir nested subdir expected_root payload out status
  settings="$ROOT/.codex/hooks.json"
  [ -f "$settings" ] || fail "tracked .codex/hooks.json is missing"
  command=$(jq -r '.hooks.Stop[0].hooks[0].command // empty' "$settings")
  [ -n "$command" ] || fail "Stop hook command is missing from .codex/hooks.json"
  dir=$(make_primary_dir "$TMP_ROOT/codex-hook-outer")
  mark_codex_hook_root "$dir"
  expected_root=$(cd "$dir" && pwd -P)
  nested="$dir/projects/other"
  mkdir -p "$nested"
  git init -q "$nested"
  git -C "$nested" commit -q --allow-empty -m init
  mkdir -p "$nested/bin" "$nested/.codex"
  : > "$nested/AGENTS.md"
  printf '{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"fm-turnend-guard.sh"}]}]}}\n' > "$nested/.codex/hooks.json"
  cat > "$nested/bin/fm-turnend-guard.sh" <<'EOF'
#!/usr/bin/env bash
printf 'nested guard executed\n'
exit 99
EOF
  chmod +x "$nested/bin/fm-turnend-guard.sh"
  cat > "$dir/bin/fm-turnend-guard.sh" <<'EOF'
#!/usr/bin/env bash
printf 'guard=%s\n' "$0"
cat
EOF
  chmod +x "$dir/bin/fm-turnend-guard.sh"
  subdir="$nested/deep/path"
  mkdir -p "$subdir"
  payload=$(jq -cn --arg cwd "$subdir" '{cwd:$cwd,stop_hook_active:false}')
  out=$(printf '%s' "$payload" | (cd "$dir" && HOME="$(codex_login_home)" bash -c "$command") 2>&1); status=$?
  expect_code 0 "$status" "codex hook must not execute a nested project guard"
  assert_contains "$out" "guard=$expected_root/bin/fm-turnend-guard.sh" "codex hook must keep using the outer firstmate guard"
  assert_not_contains "$out" "nested guard executed" "codex hook must not execute nested project code"
  pass ".codex/hooks.json: Stop hook ignores nested git root guard scripts"
}


# A Pi command started from inside the live session, such as the `pi --help`
# capability probe, auto-loads this extension too and passes the ancestor walk
# in lockOwnership. Its pid dies at once, so the marker must stay on the live
# session above it, while a dead or foreign marker pid is still replaced.

# --- --claude cooperative mode -----------------------------------------------
# In --claude mode the guard ignores stop_hook_active (Claude marks every stop
# after ANY stop-hook continuation true, including asyncRewake rewake turns) and
# cooperates with the Stop-owned auto-arm instead: allow on health, live owner
# claim, or a fresh rewake epoch; bounded re-block only when none materialize.

run_hook_claude() {
  local dir=$1 stop_active=$2 home
  home=$(cd "$dir" && pwd)
  printf '{"stop_hook_active":%s,"session_id":"sess-claude-mode"}' "$stop_active" | CLAUDECODE=1 FM_HOME="$home" bash "$dir/bin/fm-turnend-guard.sh" --claude 2>&1
}

seed_claude_failure() {
  local dir=$1 outcome=${2:-failed-suppressed}
  : > "$dir/state/.claude-autoarm-failure-notified"
  printf 'epoch=3 owner_pid=999 outcome=%s updated_at=1\n' "$outcome" > "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.claude-autoarm-epoch"
}

seed_claude_budget() {
  local dir=$1 count=$2 epoch=${3:-2}
  printf 'session=sess-claude-mode\ncount=%s\nepoch=%s\n' "$count" "$epoch" > "$dir/state/.turnend-claude-blocks"
}

record_autoarm_owner() {
  local dir=$1 pid=$2
  mkdir -p "$dir/state/.claude-autoarm.lock"
  printf '%s\n' "$pid" > "$dir/state/.claude-autoarm.lock/pid"
  printf 'autoarm\n' > "$dir/state/.claude-autoarm.lock/role"
}

install_integrated_autoarm() {
  local dir=$1
  cp "$ROOT/bin/fm-claude-stop-autoarm.sh" "$dir/bin/fm-claude-stop-autoarm.sh"
  cp "$ROOT/bin/fm-claude-wake-delivery-lib.sh" "$dir/bin/fm-claude-wake-delivery-lib.sh"
  cp "$ROOT/bin/fm-claude-wake-ack.py" "$dir/bin/fm-claude-wake-ack.py"
  cp "$ROOT/bin/fm-primary-scope-lib.sh" "$dir/bin/fm-primary-scope-lib.sh"
  cp "$ROOT/bin/fm-supervision-lib.sh" "$dir/bin/fm-supervision-lib.sh"
  cp "$ROOT/bin/fm-wake-lib.sh" "$dir/bin/fm-wake-lib.sh"
  cp "$ROOT/bin/fm-path-lib.sh" "$dir/bin/fm-path-lib.sh"
  cp "$ROOT/bin/fm-hook-host-lib.sh" "$dir/bin/fm-hook-host-lib.sh"
  cp "$ROOT/bin/fm-session-lock-lib.sh" "$dir/bin/fm-session-lock-lib.sh"
  # Launch probe sibling of; keep it next to the copy so a
  # fixture that ever verifies an executable does not source a missing file.
  cp "$ROOT/bin/fm-timeout-lib.sh" "$dir/bin/fm-timeout-lib.sh"
  cp "$ROOT/bin/fm-lock.sh" "$dir/bin/fm-lock.sh"
  cp "$ROOT/bin/fm-supervision-engine-lib.sh" "$dir/bin/fm-supervision-engine-lib.sh"
  chmod +x "$dir/bin/fm-claude-stop-autoarm.sh" "$dir/bin/fm-lock.sh"
  ln -s /bin/bash "$dir/fake-claude"
  # These cases drive the watcher arm, so the home opts out of the supervision
  # host a Claude home otherwise runs by default.
  mkdir -p "$dir/config"
  : > "$dir/config/supervision-host-off"
}

run_integrated_autoarm() {
  local dir=$1 home
  home=$(cd "$dir" && pwd)
  # shellcheck disable=SC2016 # the fake harness expands FM_HOME inside its child shell.
  printf '{"session_id":"sess-claude-mode","stop_hook_active":false}\n' \
    | FM_HOME="$home" "$dir/fake-claude" -c '
        printf "%s\n" "$$" > "$FM_HOME/state/.lock"
        "$FM_HOME/bin/fm-claude-stop-autoarm.sh"
      ' 2>&1
}

# The same real hook, fired from a harness-named process that does NOT write
# state/.lock: whoever already holds that lock decides whether this firing is
# the owning session's or a competing one.
run_integrated_autoarm_unowned() {
  local dir=$1 home
  home=$(cd "$dir" && pwd)
  # shellcheck disable=SC2016 # the fake harness expands FM_HOME inside its child shell.
  printf '{"session_id":"sess-claude-mode","stop_hook_active":false}\n' \
    | FM_HOME="$home" "$dir/fake-claude" -c '"$FM_HOME/bin/fm-claude-stop-autoarm.sh"' 2>&1
}

write_integrated_failed_arm() {
  local dir=$1
  cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf 'watcher: FAILED - persistent fixture failure\n'
exit 1
SH
  chmod +x "$dir/bin/fm-watch-arm.sh"
}

# The 2026-07-21 incident regression: after a spent forced continuation the old
# one-shot loop guard ALLOWED a blind stop (stop_hook_active=true) while the
# watcher was already dead. In --claude mode the guard must re-block instead.
test_hook_claude_mode_reblocks_stop_hook_active_when_unhealthy() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-reblock")
  : > "$dir/state/task1.meta"
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=200 run_hook_claude "$dir" true); status=$?
  expect_code 2 "$status" "--claude mode must re-block a stop_hook_active=true stop while unhealthy with no auto-arm claim"
  assert_contains "$out" "TURN WOULD END BLIND" "--claude re-block must carry the blind-turn banner"
  assert_contains "$out" "Stop-owned auto-arm did not claim" "--claude re-block must explain the missing auto-arm claim"
  pass "fm-turnend-guard --claude: re-blocks a loop-guarded stop while unhealthy and unclaimed (incident regression)"
}

test_hook_claude_mode_reblocks_x_mode_without_tasks() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-x-mode")
  : > "$dir/state/x-watch.check.sh"
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=200 run_hook_claude "$dir" true); status=$?
  expect_code 2 "$status" "--claude mode must re-block an X-mode-only stop when no auto-arm claims recovery"
  assert_contains "$out" "X-mode relay polling needs supervision" "--claude X-mode re-block must name the active supervision need"
  [ -f "$dir/state/.turnend-claude-blocks" ] || fail "--claude X-mode re-block must consume the shared block budget"
  pass "fm-turnend-guard --claude: X-mode-only homes re-block when auto-arm recovery is absent"
}

test_hook_claude_mode_allows_when_autoarm_owner_alive() {
  local dir pid out out2 status status2 count count2
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-owner")
  : > "$dir/state/task1.meta"
  seed_claude_failure "$dir"
  seed_claude_budget "$dir" 3
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  out=$(run_hook_claude "$dir" false); status=$?
  count=$(sed -n '2s/^count=//p' "$dir/state/.turnend-claude-blocks")
  out2=$(run_hook_claude "$dir" false); status2=$?
  count2=$(sed -n '2s/^count=//p' "$dir/state/.turnend-claude-blocks")
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "--claude mode must allow when the auto-arm owner process is alive"
  expect_code 0 "$status2" "--claude mode must keep allowing the same live auto-arm epoch"
  [ -z "$out" ] || fail "--claude owner-claimed allow produced output: $out"
  [ -z "$out2" ] || fail "repeated same-owner allow produced output: $out2"
  [ "$count" = 4 ] || fail "new live auto-arm epoch did not advance failure progression from 3 to 4: $count"
  [ "$count2" = 4 ] || fail "repeated observation advanced the same auto-arm epoch twice: $count2"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "live auto-arm owner cleared the failure episode"
  assert_absent "$dir/state/.claude-autoarm-failure-alarmed" "live automatic continuation emitted the attended fail-open alarm"
  pass "fm-turnend-guard --claude: a live arming epoch advances once and repeated observation is idempotent"
}

test_hook_claude_mode_repeated_failed_to_arming_interleavings_reach_fail_open() {
  local dir out status pid i count epoch
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-arming-interleavings")
  : > "$dir/state/task1.meta"
  : > "$dir/state/.claude-autoarm-failure-notified"
  printf 'epoch=3 owner_pid=999 outcome=failed updated_at=%s\n' "$(date +%s)" > "$dir/state/.claude-autoarm-epoch"
  out=$(run_hook_claude "$dir" true); status=$?
  expect_code 0 "$status" "the first verified failed epoch must own its automatic handoff"

  epoch=3
  for i in 1 2 3 4; do
    epoch=$((epoch + 1))
    sleep 60 &
    pid=$!
    record_autoarm_owner "$dir" "$pid"
    printf 'epoch=%s owner_pid=%s outcome=arming updated_at=%s\n' "$epoch" "$pid" "$(date +%s)" > "$dir/state/.claude-autoarm-epoch"
    out=$(run_hook_claude "$dir" true); status=$?
    expect_code 0 "$status" "active arming epoch $i must own its Stop while advancing the failure budget"
    count=$(sed -n '2s/^count=//p' "$dir/state/.turnend-claude-blocks")
    [ "$count" = "$i" ] || fail "arming epoch $i produced non-monotonic count $count"
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    rm -rf "$dir/state/.claude-autoarm.lock"
    epoch=$((epoch + 1))
    printf 'epoch=%s owner_pid=999 outcome=failed-suppressed updated_at=%s\n' "$epoch" "$(date +%s)" > "$dir/state/.claude-autoarm-epoch"
  done

  out=$(run_hook_claude "$dir" true); status=$?
  expect_code 0 "$status" "repeated failed-to-arming interleavings must reach terminal fail-open"
  assert_contains "$out" 'FIRSTMATE SUPERVISION IS GENUINELY DOWN' "arming interleavings stalled before the bounded fail-open"
  assert_present "$dir/state/.claude-autoarm-failure-alarmed" "arming interleavings did not consume the one-time alarm"
  pass "fm-turnend-guard --claude: repeated failed-to-arming races make bounded monotonic progress"
}

test_hook_claude_mode_terminal_boundary_excludes_starting_owner() {
  local dir fakebin ready release once guard_out guard_status auto_out auto_status guard_pid
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-terminal-boundary")
  : > "$dir/state/task1.meta"
  : > "$dir/state/.claude-autoarm-failure-notified"
  printf 'epoch=3 owner_pid=999 outcome=failed-suppressed updated_at=%s\n' "$(date +%s)" > "$dir/state/.claude-autoarm-epoch"
  seed_claude_budget "$dir" 4 3
  install_integrated_autoarm "$dir"
  write_integrated_failed_arm "$dir"
  fakebin="$dir/fakebin"
  ready="$dir/terminal-ready"
  release="$dir/terminal-release"
  once="$dir/terminal-once"
  guard_out="$dir/guard.out"
  guard_status="$dir/guard.status"
  mkdir -p "$fakebin"
  mkfifo "$ready" "$release"
  cat > "$fakebin/cat" <<'SH'
#!/usr/bin/env bash
if [ "$1" = "$FM_TERMINAL_ROLE_PATH" ] \
  && [ "$(/bin/cat "$1" 2>/dev/null || true)" = terminal-check ] \
  && (set -C; : > "$FM_TERMINAL_ONCE") 2>/dev/null; then
  printf 'ready\n' > "$FM_TERMINAL_READY"
  IFS= read -r _ < "$FM_TERMINAL_RELEASE"
fi
exec /bin/cat "$@"
SH
  chmod +x "$fakebin/cat"
  (
    printf '{"stop_hook_active":true,"session_id":"sess-claude-mode"}' \
      | PATH="$fakebin:$PATH" \
        FM_TERMINAL_ROLE_PATH="$dir/state/.claude-autoarm.lock/role" \
        FM_TERMINAL_READY="$ready" \
        FM_TERMINAL_RELEASE="$release" \
        FM_TERMINAL_ONCE="$once" \
        CLAUDECODE=1 FM_HOME="$dir" bash "$dir/bin/fm-turnend-guard.sh" --claude \
          > "$guard_out" 2>&1
    printf '%s\n' "$?" > "$guard_status"
  ) &
  guard_pid=$!
  IFS= read -r _ < "$ready"
  auto_out=$(run_integrated_autoarm "$dir"); auto_status=$?
  printf 'release\n' > "$release"
  wait "$guard_pid"
  expect_code 0 "$auto_status" "an owner starting inside the terminal window must lose the existing owner boundary"
  [ -z "$auto_out" ] || fail "excluded terminal-window owner produced output: $auto_out"
  assert_absent "$dir/state/arm-ran" "excluded terminal-window owner started an arm cycle"
  expect_code 0 "$(cat "$guard_status")" "terminal boundary guard must complete without deadlock"
  assert_contains "$(cat "$guard_out")" 'FIRSTMATE SUPERVISION IS GENUINELY DOWN' "terminal boundary did not produce the one-time alarm"
  assert_absent "$dir/state/.claude-autoarm.lock" "terminal boundary left its owner lock behind"
  pass "fm-turnend-guard --claude: terminal owner boundary excludes a concurrent start without deadlock"
}

test_hook_claude_mode_allows_on_fresh_rewake_epoch() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-epoch")
  : > "$dir/state/task1.meta"
  printf 'epoch=3 owner_pid=999 outcome=rewake updated_at=%s\n' "$(date +%s)" > "$dir/state/.claude-autoarm-epoch"
  out=$(run_hook_claude "$dir" true); status=$?
  expect_code 0 "$status" "--claude mode must allow the stop whose rewake the auto-arm already owns"
  [ -z "$out" ] || fail "--claude rewake-epoch allow produced output: $out"
  pass "fm-turnend-guard --claude: fresh rewake epoch prevents a duplicate continuation for the same event"
}

# The 2026-08-14 lapse: a cycle armed, delivered one rewake, exited, and left its
# owner lock behind holding a live pid. Both Stop participants read that lock as
# "recovery is already under way", so with work in flight and a beacon 40 minutes
# cold every turn ended blind and nothing re-armed. A stale ledger outcome for
# the lock's own pid is the proof that no decision is in flight any more.
test_hook_claude_mode_blocks_on_abandoned_autoarm_claim() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-abandoned-claim")
  : > "$dir/state/task1.meta"
  : > "$dir/state/task2.meta"
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  printf 'epoch=464 owner_pid=%s outcome=rewake updated_at=1\n' "$pid" > "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.claude-autoarm-epoch"
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=200 run_hook_claude "$dir" true); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "an owner lock left behind by a finished claim must not pass for recovery under way"
  assert_contains "$out" "TURN WOULD END BLIND" "abandoned-claim block must carry the blind-turn banner"
  assert_contains "$out" "2 task(s) in flight" "abandoned-claim block must name the unsupervised work"
  pass "fm-turnend-guard --claude: an abandoned auto-arm claim no longer allows a blind stop (incident regression)"
}

# The ledger-blind variant of the same lapse: a session teardown killed the claim's
# process group before it could record any outcome, so its entry still reads
# "arming" - in flight however old, by contract - while the recorded pid now belongs
# to an unrelated live process. The identity the claim wrote into its own lock is
# the only thing that separates that from a real arm still running.
test_hook_claude_mode_blocks_on_pid_reused_arming_claim() {
  local dir out status pid identity
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-reused-pid-claim")
  : > "$dir/state/task1.meta"
  : > "$dir/state/task2.meta"
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  # The claim recorded ITS OWN identity; this test shell now stands in for the
  # unrelated process that inherited the number.
  identity=$(fm_test_pid_identity "$$") || fail "could not compute a claim pid-identity"
  printf '%s\n' "$identity" > "$dir/state/.claude-autoarm.lock/pid-identity"
  printf 'epoch=464 owner_pid=%s outcome=arming updated_at=1\n' "$pid" > "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.claude-autoarm-epoch"
  : > "$dir/state/.last-watcher-beat"
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=200 run_hook_claude "$dir" true); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "a claim whose recorded identity no longer matches its live pid must not pass for recovery under way"
  assert_contains "$out" "TURN WOULD END BLIND" "reused-pid claim block must carry the blind-turn banner"
  assert_contains "$out" "2 task(s) in flight" "reused-pid claim block must name the unsupervised work"
  pass "fm-turnend-guard --claude: a claim whose pid was reused stops counting as recovery even while its entry reads arming"
}

# The legacy stuck-arming shape (the 2026-08-26 flap): a live identity-matched
# lock-holding owner frozen at arming past grace with a beacon just as stale
# must not count as recovery under way.
test_hook_claude_mode_blocks_on_stuck_arming_claim() {
  local dir out status pid identity
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-stuck-arming-claim")
  : > "$dir/state/task1.meta"
  : > "$dir/state/task2.meta"
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  identity=$(fm_test_pid_identity "$pid") || fail "could not compute a claim pid-identity"
  printf '%s\n' "$identity" > "$dir/state/.claude-autoarm.lock/pid-identity"
  printf 'epoch=464 owner_pid=%s outcome=arming updated_at=1\n' "$pid" > "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.last-watcher-beat"
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=200 run_hook_claude "$dir" true); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "a live owner stuck arming past grace with a stale beacon must not pass for recovery under way"
  assert_contains "$out" "TURN WOULD END BLIND" "stuck-arming claim block must carry the blind-turn banner"
  assert_contains "$out" "2 task(s) in flight" "stuck-arming claim block must name the unsupervised work"
  pass "fm-turnend-guard --claude: a hung owner frozen at arming with no watcher beat no longer allows a blind stop"
}

# The generation model's ownership proof: a live open ledger claim (two-line
# entry, identity-matched owner descending from the session-lock pid, watcher
# still beating) owns recovery with no owner lock held at all.
test_hook_claude_mode_allows_on_open_generation_claim() {
  local dir out status pid identity blocked blocked_status
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-open-generation")
  : > "$dir/state/task1.meta"
  cat > "$dir/bin/fm-tasks-axi.sh" <<'SH'
#!/usr/bin/env bash
printf '.\n' >> "$FM_HOME/state/work-reads"
printf '%s\n' '{"schema":"fm-work-supervision.v1","tasks":[{"id":"task1","needed":true}]}'
SH
  chmod +x "$dir/bin/fm-tasks-axi.sh"
  printf '%s\n' "$$" > "$dir/state/.lock"
  sleep 60 &
  pid=$!
  identity=$(fm_test_pid_identity "$pid") || fail "could not compute a claim pid-identity"
  printf 'epoch=464 owner_pid=%s outcome=arming updated_at=1\n%s\n' "$pid" "$identity" \
    > "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.claude-autoarm-epoch"
  : > "$dir/state/.last-watcher-beat"
  [ ! -e "$dir/state/.claude-autoarm.lock" ] || fail "this case must start with no owner lock at all"
  out=$(run_hook_claude "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "--claude mode must allow when a live open generation claim owns recovery"
  [ -z "$out" ] || fail "open-generation-claim allow produced output: $out"
  assert_absent "$dir/state/work-reads" "the guard read work already covered by open recovery"
  blocked=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=0 run_hook_claude "$dir" false); blocked_status=$?
  expect_code 2 "$blocked_status" "a dead claimant must not allow an unsupervised stop"
  assert_contains "$blocked" "1 task(s) in flight" "the block must name unsupervised work"
  assert_equals . "$(cat "$dir/state/work-reads")" "the guard must read work once without a recovery owner"
  pass "fm-turnend-guard --claude: open recovery avoids a work read; unsupervised work still blocks"
}

# The same claim gone stuck (entry and beacon both past grace) stops counting
# as recovery even though its owner is alive and identity-matched.
test_hook_claude_mode_blocks_on_stuck_generation_claim() {
  local dir out status pid identity
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-stuck-generation")
  : > "$dir/state/task1.meta"
  : > "$dir/state/task2.meta"
  sleep 60 &
  pid=$!
  identity=$(fm_test_pid_identity "$pid") || fail "could not compute a claim pid-identity"
  printf 'epoch=464 owner_pid=%s outcome=arming updated_at=1\n%s\n' "$pid" "$identity" \
    > "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.last-watcher-beat"
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=200 run_hook_claude "$dir" true); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "a stuck generation claim must not pass for recovery under way"
  assert_contains "$out" "TURN WOULD END BLIND" "stuck-generation-claim block must carry the blind-turn banner"
  assert_contains "$out" "2 task(s) in flight" "stuck-generation-claim block must name the unsupervised work"
  pass "fm-turnend-guard --claude: a stuck generation claim no longer allows a blind stop"
}

# The same abandoned claim on the terminal path: stepping aside for it allowed the
# stop silently AND spent no attended alarm, so a genuinely broken automatic
# mechanism stayed invisible. The guard must clear the claim and finish instead.
test_hook_claude_mode_terminal_fail_open_clears_abandoned_claim() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-abandoned-terminal")
  : > "$dir/state/task1.meta"
  : > "$dir/state/.claude-autoarm-failure-notified"
  seed_claude_budget "$dir" 4 3
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  printf 'epoch=3 owner_pid=%s outcome=failed-suppressed updated_at=1\n' "$pid" > "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.claude-autoarm-epoch"
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=200 run_hook_claude "$dir" true); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "the verified attended fail-open still ends the turn once it is spent"
  assert_contains "$out" 'FIRSTMATE SUPERVISION IS GENUINELY DOWN' "an abandoned claim suppressed the episode's attended alarm"
  assert_present "$dir/state/.claude-autoarm-failure-alarmed" "abandoned-claim terminal path did not consume the one-time alarm"
  assert_absent "$dir/state/.claude-autoarm.lock" "abandoned-claim terminal path left the stale claim in place"
  assert_absent "$dir/state/.claude-autoarm.lock.steal" "abandoned-claim reclaim left its serialization mutex behind"
  pass "fm-turnend-guard --claude: the terminal path clears an abandoned claim instead of stepping aside silently"
}

test_hook_claude_mode_preserves_fresh_failed_progression() {
  local dir out status count
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-failed-epoch")
  : > "$dir/state/task1.meta"
  : > "$dir/state/.claude-autoarm-failure-notified"
  printf 'epoch=3 owner_pid=999 outcome=failed updated_at=%s\n' "$(date +%s)" > "$dir/state/.claude-autoarm-epoch"
  out=$(run_hook_claude "$dir" true); status=$?
  expect_code 0 "$status" "the first fresh failed epoch must count as its automatic continuation"
  [ -z "$out" ] || fail "fresh failed-epoch allow produced output: $out"
  assert_present "$dir/state/.turnend-claude-blocks" "fresh failed epoch did not preserve bounded progression"
  count=$(sed -n '2s/^count=//p' "$dir/state/.turnend-claude-blocks")
  [ "$count" = 0 ] || fail "the owned first failed epoch must not consume a blocked-stop count, got $count"
  printf 'epoch=4 owner_pid=999 outcome=failed-suppressed updated_at=%s\n' "$(date +%s)" > "$dir/state/.claude-autoarm-epoch"
  out=$(run_hook_claude "$dir" true); status=$?
  expect_code 2 "$status" "a later fresh failed epoch must consume the bounded progression"
  assert_absent "$dir/state/.claude-autoarm-failure-alarmed" "fresh failure progression emitted the attended fail-open alarm too early"
  count=$(sed -n '2s/^count=//p' "$dir/state/.turnend-claude-blocks")
  [ "$count" = 1 ] || fail "the later failed epoch must advance the blocked-stop count, got $count"
  pass "fm-turnend-guard --claude: fresh failed epochs preserve and advance monotonic fail-open progression"
}

test_hook_claude_mode_integrated_monotonic_fail_open() {
  local dir out status guard_out guard_status i pid identity count
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-integrated-fail-open")
  : > "$dir/state/task1.meta"
  install_integrated_autoarm "$dir"
  write_integrated_failed_arm "$dir"

  out=$(run_integrated_autoarm "$dir"); status=$?
  expect_code 2 "$status" "the first exhausted auto-arm cycle must emit its one failure notice"
  assert_contains "$out" "automatic supervision mechanism is broken" "the first integrated failure notice is missing"
  guard_out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" true); guard_status=$?
  expect_code 0 "$guard_status" "the first failed epoch must own its Stop handoff"
  count=$(sed -n '2s/^count=//p' "$dir/state/.turnend-claude-blocks")
  [ "$count" = 0 ] || fail "the first owned failure epoch must preserve a zero blocked-stop count, got $count"

  for i in 1 2 3 4; do
    out=$(run_integrated_autoarm "$dir"); status=$?
    expect_code 2 "$status" "failed epoch $i must retain the automatic retry handoff"
    [ -z "$out" ] || fail "failed epoch $i repeated the operator notice: $out"
    guard_out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" true); guard_status=$?
    if [ "$i" -lt 4 ]; then
      expect_code 2 "$guard_status" "failed epoch $i must consume a bounded blind-stop block"
      assert_not_contains "$guard_out" 'FIRSTMATE SUPERVISION IS GENUINELY DOWN' "fail-open fired before the bounded progression ended"
    else
      expect_code 0 "$guard_status" "the bounded failure progression must reach the attended fail-open"
      assert_contains "$guard_out" 'FIRSTMATE SUPERVISION IS GENUINELY DOWN' "the integrated fail-open alarm is missing"
      assert_present "$dir/state/.claude-autoarm-failure-alarmed" "the integrated fail-open did not consume its episode alarm"
    fi
  done

  out=$(run_integrated_autoarm "$dir"); status=$?
  expect_code 0 "$status" "the auto-arm must not re-trigger continuation after the final fail-open"
  [ -z "$out" ] || fail "post-fail-open auto-arm produced continuation output: $out"
  guard_out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" true); guard_status=$?
  expect_code 2 "$guard_status" "a later unhealthy stop in the same episode must remain attended"
  assert_not_contains "$guard_out" 'FIRSTMATE SUPERVISION IS GENUINELY DOWN' "the attended alarm repeated in the same episode"

  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify the positive recovery watcher"
  }
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"
  out=$(run_integrated_autoarm "$dir"); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  rm -rf "$dir/state/.watch.lock"
  expect_code 0 "$status" "positive watcher recovery must make the auto-arm silent"
  assert_absent "$dir/state/.claude-autoarm-failure-notified" "positive recovery left the failure notice marker"
  assert_absent "$dir/state/.claude-autoarm-failure-alarmed" "positive recovery left the attended alarm marker"
  assert_absent "$dir/state/.turnend-claude-blocks" "positive recovery left the bounded block budget"
  guard_out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" false); guard_status=$?
  expect_code 2 "$guard_status" "a guard after one-shot recovery must start a fresh failure budget"
  count=$(sed -n '2s/^count=//p' "$dir/state/.turnend-claude-blocks")
  [ "$count" = 1 ] || fail "the independent post-recovery failure must start at count 1, got $count"

  out=$(run_integrated_autoarm "$dir"); status=$?
  expect_code 2 "$status" "a later failure after positive recovery must start a new episode"
  assert_contains "$out" "automatic supervision mechanism is broken" "the new failure episode notice was suppressed"
  pass "fm-turnend-guard --claude: integrated fresh failures reach one bounded fail-open, stop continuation, and reset on recovery"
}

# The auto-arm's ledger epoch advances only when the hook reaches its
# generation claim. An unowned hook with no session lock stays inert, so the
# ledger stays at the exhausted-failure epoch the hook wrote before it went
# quiet. The block budget used to advance only on an epoch change, so this
# shape re-blocked without limit and the attended fail-open never fired: the
# budget must count consecutive re-blocks against an unchanged epoch instead.
test_hook_claude_mode_frozen_epoch_reaches_bounded_fail_open() {
  local dir out status guard_out guard_status i pid identity count epoch_line
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-frozen-epoch")
  : > "$dir/state/task1.meta"
  install_integrated_autoarm "$dir"
  write_integrated_failed_arm "$dir"

  out=$(run_integrated_autoarm "$dir"); status=$?
  expect_code 2 "$status" "the exhausted auto-arm cycle must emit its one failure notice before going quiet"
  guard_out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" true); guard_status=$?
  expect_code 0 "$guard_status" "the first failed epoch must own its Stop handoff"
  epoch_line=$(sed -n '1p' "$dir/state/.claude-autoarm-epoch")

  # Remove the dead lock left by the fixture arm so this case isolates the
  # frozen-ledger accounting path rather than the live foreign-owner escape.
  rm -f "$dir/state/.lock"
  for i in 1 2 3 4; do
    out=$(run_integrated_autoarm_unowned "$dir"); status=$?
    expect_code 0 "$status" "an auto-arm outside the lock owner's ancestry must stay inert at stop $i"
    [ -z "$out" ] || fail "inert auto-arm produced output at stop $i: $out"
    [ "$(sed -n '1p' "$dir/state/.claude-autoarm-epoch")" = "$epoch_line" ] \
      || fail "the ledger epoch advanced at stop $i, so this case no longer drives a frozen epoch"
    guard_out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" true); guard_status=$?
    if [ "$i" -lt 4 ]; then
      expect_code 2 "$guard_status" "frozen-epoch stop $i must still re-block within the budget"
      assert_contains "$guard_out" "TURN WOULD END BLIND" "frozen-epoch re-block $i lost the blind-turn banner"
      assert_not_contains "$guard_out" 'FIRSTMATE SUPERVISION IS GENUINELY DOWN' "fail-open fired before the frozen-epoch budget was spent"
      assert_absent "$dir/state/.claude-autoarm-failure-alarmed" "frozen-epoch re-block $i consumed the attended alarm early"
    else
      expect_code 0 "$guard_status" "the frozen-epoch progression must reach the attended fail-open"
      assert_contains "$guard_out" 'FIRSTMATE SUPERVISION IS GENUINELY DOWN' "the frozen-epoch fail-open alarm is missing"
      assert_present "$dir/state/.claude-autoarm-failure-alarmed" "the frozen-epoch fail-open did not consume its episode alarm"
    fi
  done

  guard_out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" true); guard_status=$?
  expect_code 2 "$guard_status" "a later unhealthy stop after the frozen-epoch alarm must remain attended"
  assert_not_contains "$guard_out" 'FIRSTMATE SUPERVISION IS GENUINELY DOWN' "the attended alarm repeated against the frozen epoch"

  # The other direction: the bound must not outlive the failure. A verified
  # healthy watcher still lets the stop through and clears the whole episode.
  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify the frozen-epoch recovery watcher"
  }
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"
  guard_out=$(run_hook_claude "$dir" true); guard_status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  rm -rf "$dir/state/.watch.lock"
  expect_code 0 "$guard_status" "a healthy watcher must still allow the stop after a frozen-epoch alarm"
  [ -z "$guard_out" ] || fail "healthy allow after the frozen-epoch alarm produced output: $guard_out"
  assert_absent "$dir/state/.turnend-claude-blocks" "positive recovery left the frozen-epoch block budget"
  assert_absent "$dir/state/.claude-autoarm-failure-notified" "positive recovery left the failure notice"
  assert_absent "$dir/state/.claude-autoarm-failure-alarmed" "positive recovery left the attended alarm"
  guard_out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" true); guard_status=$?
  expect_code 2 "$guard_status" "a later unhealthy stop must re-block from a fresh budget"
  count=$(sed -n '2s/^count=//p' "$dir/state/.turnend-claude-blocks")
  [ "$count" = 1 ] || fail "the post-recovery episode must restart its budget at 1, got $count"
  pass "fm-turnend-guard --claude: an inert auto-arm's frozen epoch reaches one bounded fail-open and resets on recovery"
}

# The same frozen ledger without a verified failure episode: the budget must
# still provably run out, and the verified-failure gate - not a stuck counter -
# is what keeps the stop blocking after that.
test_hook_claude_mode_frozen_epoch_without_verified_failure_spends_budget_and_keeps_blocking() {
  local dir out status i count
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-frozen-unverified")
  : > "$dir/state/task1.meta"
  printf 'epoch=7 owner_pid=999 outcome=clean updated_at=1\n' > "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.claude-autoarm-epoch"
  for i in 1 2 3 4 5; do
    out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" false); status=$?
    expect_code 2 "$status" "frozen unverified stop $i must keep blocking"
    assert_not_contains "$out" 'systemMessage' "an unverified frozen epoch must never fail open"
    [ "$(sed -n '1p' "$dir/state/.claude-autoarm-epoch")" = 'epoch=7 owner_pid=999 outcome=clean updated_at=1' ] \
      || fail "the guard rewrote the frozen ledger at stop $i"
  done
  count=$(sed -n '2s/^count=//p' "$dir/state/.turnend-claude-blocks")
  [ "$count" -gt 3 ] 2>/dev/null || fail "the block budget must run out against a frozen epoch, but the recorded count is ${count:-absent}"
  assert_absent "$dir/state/.claude-autoarm-failure-alarmed" "an unverified frozen epoch recorded an attended alarm"
  pass "fm-turnend-guard --claude: a frozen unverified epoch spends the budget yet still blocks"
}

test_hook_claude_mode_recovery_contention_is_not_ordinary_allow() {
  local dir pid identity holder out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-recovery-contention")
  : > "$dir/state/task1.meta"
  seed_claude_budget "$dir" 3
  : > "$dir/state/.claude-autoarm-failure-notified"
  : > "$dir/state/.claude-autoarm-failure-alarmed"
  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || fail "could not identify recovery-contention watcher"
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"
  sleep 60 &
  holder=$!
  mkdir -p "$dir/state/.turnend-claude-blocks.lock"
  printf '%s\n' "$holder" > "$dir/state/.turnend-claude-blocks.lock/pid"
  out=$(run_hook_claude "$dir" false); status=$?
  expect_code 2 "$status" "a healthy guard must continue when the episode reset lock is busy"
  [ -z "$out" ] || fail "guard recovery contention produced output: $out"
  assert_present "$dir/state/.turnend-claude-blocks" "guard contention partially cleared the block budget"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "guard contention partially cleared the failure notice"
  assert_present "$dir/state/.claude-autoarm-failure-alarmed" "guard contention partially cleared the attended alarm"
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  out=$(run_hook_claude "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "the healthy guard must allow after completing the episode reset"
  assert_absent "$dir/state/.turnend-claude-blocks" "successful guard reset left the block budget"
  assert_absent "$dir/state/.claude-autoarm-failure-notified" "successful guard reset left the failure notice"
  assert_absent "$dir/state/.claude-autoarm-failure-alarmed" "successful guard reset left the attended alarm"
  pass "fm-turnend-guard --claude: reset contention preserves all episode state until retry"
}

test_hook_claude_mode_concurrent_recovery_resets_are_idempotent() {
  local dir pid identity auto_pid guard_pid auto_status guard_status
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-concurrent-recovery")
  : > "$dir/state/task1.meta"
  install_integrated_autoarm "$dir"
  write_integrated_failed_arm "$dir"
  seed_claude_budget "$dir" 3
  : > "$dir/state/.claude-autoarm-failure-notified"
  : > "$dir/state/.claude-autoarm-failure-alarmed"
  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || fail "could not identify concurrent recovery watcher"
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"
  (run_integrated_autoarm "$dir" > "$dir/auto.out"; printf '%s\n' "$?" > "$dir/auto.status") &
  auto_pid=$!
  (FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" false > "$dir/guard.out"; printf '%s\n' "$?" > "$dir/guard.status") &
  guard_pid=$!
  wait "$auto_pid"
  wait "$guard_pid"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  auto_status=$(cat "$dir/auto.status")
  guard_status=$(cat "$dir/guard.status")
  case "$auto_status:$guard_status" in
    0:0|0:2|2:0) : ;;
    *) fail "concurrent reset callers returned unsafe statuses auto=$auto_status guard=$guard_status" ;;
  esac
  assert_absent "$dir/state/.turnend-claude-blocks" "concurrent recovery left the block budget"
  assert_absent "$dir/state/.claude-autoarm-failure-notified" "concurrent recovery left the failure notice"
  assert_absent "$dir/state/.claude-autoarm-failure-alarmed" "concurrent recovery left the attended alarm"
  assert_absent "$dir/state/.claude-autoarm.lock" "concurrent recovery left the owner lock"
  assert_absent "$dir/state/.turnend-claude-blocks.lock" "concurrent recovery left the budget lock"
  pass "fm-turnend-guard --claude: concurrent auto-arm and guard resets are idempotent and deadlock-free"
}

test_hook_claude_mode_stale_rewake_epoch_blocks() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-stale-epoch")
  : > "$dir/state/task1.meta"
  printf 'epoch=3 owner_pid=999 outcome=rewake updated_at=1\n' > "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.claude-autoarm-epoch"
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=200 run_hook_claude "$dir" true); status=$?
  expect_code 2 "$status" "--claude mode must not treat an ancient rewake epoch as this event's recovery"
  pass "fm-turnend-guard --claude: stale rewake epoch does not allow a blind stop"
}

test_hook_claude_mode_budget_without_verified_failure_keeps_blocking() {
  local dir out status i
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-budget")
  : > "$dir/state/task1.meta"
  for i in 1 2 3 4; do
    out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" false); status=$?
    expect_code 2 "$status" "--claude block $i must exit 2 within the budget"
  done
  count=$(sed -n '2s/^count=//p' "$dir/state/.turnend-claude-blocks")
  [ "$count" -gt 3 ] 2>/dev/null || fail "four consecutive blocks must spend the budget, but the recorded count is ${count:-absent}"
  assert_not_contains "$out" 'systemMessage' "budget exhaustion without verified auto-arm failure must not fail open"
  assert_absent "$dir/state/.claude-autoarm-failure-alarmed" "unverified budget exhaustion recorded an attended alarm"
  pass "fm-turnend-guard --claude: budget exhaustion alone cannot permit a blind stop"
}

test_hook_claude_mode_verified_failure_alarm_is_loud_and_once() {
  local dir out out2 status status2
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-verified-alarm")
  : > "$dir/state/task1.meta"
  seed_claude_failure "$dir"
  seed_claude_budget "$dir" 3
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" true); status=$?
  expect_code 0 "$status" "verified failure with exhausted budget must take the bounded attended fail-open"
  assert_contains "$out" 'FIRSTMATE SUPERVISION IS GENUINELY DOWN' "bounded fail-open alarm was not unmistakable"
  assert_contains "$out" 'Keep this session attended' "bounded fail-open alarm omitted the attended-session action"
  assert_contains "$out" 'diagnose the automatic Stop-hook and watcher startup' "bounded fail-open alarm omitted automatic-mechanism diagnosis"
  assert_not_contains "$out" 'fm-watch-arm.sh' "bounded fail-open alarm assigned a manual watcher launch"
  assert_present "$dir/state/.claude-autoarm-failure-alarmed" "bounded fail-open did not consume the episode alarm"
  out2=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" true); status2=$?
  expect_code 2 "$status2" "a consumed attended alarm must make later unhealthy stops block again"
  assert_not_contains "$out2" 'FIRSTMATE SUPERVISION IS GENUINELY DOWN' "attended failure alarm repeated in one episode"
  pass "fm-turnend-guard --claude: verified fail-open is loud, bounded, attended, and non-repeating"
}

test_hook_claude_mode_fail_open_requires_notice_and_failure_epoch() {
  local no_notice notice_only out status
  no_notice=$(make_primary_dir "$TMP_ROOT/hook-claude-alarm-no-notice")
  : > "$no_notice/state/task1.meta"
  printf 'epoch=3 owner_pid=999 outcome=failed-suppressed updated_at=1\n' > "$no_notice/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$no_notice/state/.claude-autoarm-epoch"
  seed_claude_budget "$no_notice" 3
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$no_notice" true); status=$?
  expect_code 2 "$status" "an exhausted failure epoch without the consumed notice must remain blocking"

  notice_only=$(make_primary_dir "$TMP_ROOT/hook-claude-alarm-no-epoch")
  : > "$notice_only/state/task1.meta"
  : > "$notice_only/state/.claude-autoarm-failure-notified"
  seed_claude_budget "$notice_only" 3
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$notice_only" true); status=$?
  expect_code 2 "$status" "a consumed notice without an exhausted failure epoch must remain blocking"
  pass "fm-turnend-guard --claude: fail-open requires both exhausted retries and consumed notice"
}

test_hook_claude_mode_away_mode_never_uses_stop_autoarm_fail_open() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-alarm-afk")
  : > "$dir/state/task1.meta"
  : > "$dir/state/.afk"
  seed_claude_failure "$dir"
  seed_claude_budget "$dir" 3
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" true); status=$?
  expect_code 2 "$status" "away mode must not use a stale Stop-autoarm failure to fail open"
  assert_contains "$out" 'Away mode owns watcher supervision' "away-mode block lost its daemon ownership guidance"
  assert_absent "$dir/state/.claude-autoarm-failure-alarmed" "away mode consumed the Stop-autoarm attended alarm"
  pass "fm-turnend-guard --claude: away ownership excludes the Stop-autoarm fail-open"
}

test_hook_claude_mode_allow_resets_budget() {
  local dir pid identity out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-reset")
  : > "$dir/state/task1.meta"
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" false); status=$?
  expect_code 2 "$status" "first --claude block must exit 2"
  [ -f "$dir/state/.turnend-claude-blocks" ] || fail "--claude block must record the consecutive-block budget"
  : > "$dir/state/.claude-autoarm-failure-notified"
  : > "$dir/state/.claude-autoarm-failure-alarmed"
  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify live watcher holder"
  }
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"
  out=$(run_hook_claude "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  rm -rf "$dir/state/.watch.lock"
  expect_code 0 "$status" "--claude must allow once the watcher is healthy again"
  [ ! -f "$dir/state/.turnend-claude-blocks" ] || fail "--claude allow must reset the consecutive-block budget"
  [ ! -f "$dir/state/.claude-autoarm-failure-notified" ] || fail "positive watcher recovery must reset the failure notice"
  [ ! -f "$dir/state/.claude-autoarm-failure-alarmed" ] || fail "positive watcher recovery must reset the attended alarm"
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" false); status=$?
  expect_code 2 "$status" "a later unhealthy chain must re-block from a fresh budget"
  pass "fm-turnend-guard --claude: positive watcher recovery resets failure episode state"
}

test_hook_claude_mode_waits_for_late_claim() {
  local dir helper out status open_status
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-wait")
  : > "$dir/state/task1.meta"
  printf '%s\n' "$$" > "$dir/state/.lock"
  # Publish a genuine generation after the old 800ms window, with a reachable owner.
  FM_STATE_OVERRIDE="$dir/state" bash -c '
    sleep 5
    . "$1"
    fm_autoarm_claim_next "$FM_STATE_OVERRIDE" 300 || exit 1
    while :; do sleep 0.1; done
  ' _ "$dir/bin/fm-wake-lib.sh" &
  helper=$!
  out=$(run_hook_claude "$dir" false); status=$?
  FM_STATE_OVERRIDE="$dir/state" bash -c '. "$1"; fm_autoarm_claim_open "$FM_STATE_OVERRIDE" 300' \
    _ "$dir/bin/fm-wake-lib.sh"; open_status=$?
  kill "$helper" 2>/dev/null || true
  wait "$helper" 2>/dev/null || true
  expect_code 0 "$open_status" "the delayed generation must really be open when the guard returns"
  expect_code 0 "$status" "the default wait must accept a slow claim without forcing a continuation"
  [ -z "$out" ] || fail "--claude late-claim wait produced output: $out"
  assert_absent "$dir/state/.turnend-claude-blocks" "late recovery consumed the block budget"
  pass "fm-turnend-guard --claude: default wait accepts a slow open generation"
}

test_hook_claude_mode_default_wait_blocks_absent_autoarm() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-default-absent")
  : > "$dir/state/task1.meta"
  out=$(run_hook_claude "$dir" false); status=$?
  expect_code 2 "$status" "the default wait must still block without a watcher or auto-arm"
  assert_contains "$out" 'TURN WOULD END BLIND' "the absent-autoarm alarm disappeared"
  assert_contains "$out" 'Stop-owned auto-arm did not claim' "the absent-autoarm diagnosis disappeared"
  pass "fm-turnend-guard --claude: default wait keeps genuine missing supervision loud"
}

test_hook_claude_mode_secondmate_reblocks_like_primary() {
  local dir pid out status
  dir=$(make_secondmate_dir "$TMP_ROOT/hook-claude-sm-reblock")
  : > "$dir/state/task1.meta"
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=200 run_hook_claude "$dir" true); status=$?
  expect_code 2 "$status" "--claude mode must re-block in a marked secondmate home exactly like the main primary"
  assert_contains "$out" "TURN WOULD END BLIND" "--claude secondmate re-block must carry the blind-turn banner"
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  out=$(run_hook_claude "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "--claude mode must allow a claimed secondmate home"
  pass "fm-turnend-guard --claude: secondmate home re-blocks unclaimed and allows auto-arm-claimed stops"
}

# --- AWAY MODE: the daemon owns supervision ----------------------------------
#
# While state/.afk exists, bin/fm-supervise-daemon.sh owns supervision and runs
# bin/fm-watch.sh ONE-SHOT: the watcher exits on every wake and the daemon
# starts its replacement, so a turn boundary regularly lands in a hand-off with
# no watcher process holding the lock and nothing wrong. The guard must accept a
# live identity-matched daemon there, and must keep blocking on every genuine
# lapse - no daemon, a dead or pid-reused daemon, a stale beacon - and must not
# accept a daemon at all when away mode is off.

# Record a live away-mode daemon holding this home, the way the daemon does at
# startup: its singleton lock names the daemon pid plus the process identity it
# computed for itself (watcher_identity is that same fm_pid_identity read).
record_daemon_lock() {  # <dir> <pid> [identity]
  local dir=$1 pid=$2 identity=${3:-} lockdir
  if [ -z "$identity" ]; then
    identity=$(watcher_identity "$dir" "$pid") || return 1
  fi
  lockdir="$dir/state/.supervise-daemon.lock"
  mkdir -p "$lockdir"
  printf '%s\n' "$pid" > "$lockdir/pid"
  printf '%s\n' "$identity" > "$lockdir/pid-identity"
}

# An away-mode home mid-watcher-cycle: away flag, work in flight, a fresh beacon
# from the watcher that just exited, and NO watcher lock at all.
make_away_home_between_cycles() {  # <dir-path>
  local dir=$1
  dir=$(make_primary_dir "$dir")
  : > "$dir/state/task1.meta"
  : > "$dir/state/.afk"
  touch "$dir/state/.last-watcher-beat"
  printf '%s\n' "$dir"
}

test_hook_away_daemon_allows_between_watcher_cycles() {
  local dir pid out status
  dir=$(make_away_home_between_cycles "$TMP_ROOT/hook-afk-daemon-live")
  sleep 60 &
  pid=$!
  record_daemon_lock "$dir" "$pid" || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify live away-mode daemon holder"
  }
  out=$(run_hook "$dir" false); status=$?
  expect_code 0 "$status" "away mode with a live daemon must not block between watcher cycles"
  [ -z "$out" ] || fail "away-mode daemon ownership still produced a block banner: $out"
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "--claude away mode with a live daemon must not block between watcher cycles"
  [ -z "$out" ] || fail "--claude away-mode daemon ownership still produced a block banner: $out"
  pass "fm-turnend-guard: a live away-mode daemon satisfies supervision with no watcher holding the lock"
}

test_hook_away_daemon_allows_over_dead_watcher_lock() {
  local dir pid dead out status
  dir=$(make_away_home_between_cycles "$TMP_ROOT/hook-afk-daemon-dead-watcher")
  dead=$(nonexistent_pid)
  record_watcher_lock "$dir" "$dead" "dead watcher identity"
  sleep 60 &
  pid=$!
  record_daemon_lock "$dir" "$pid" || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify live away-mode daemon holder"
  }
  out=$(run_hook "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "a live away-mode daemon must outweigh a watcher lock its exited child left behind"
  [ -z "$out" ] || fail "away-mode daemon ownership still produced a block banner: $out"
  pass "fm-turnend-guard: away-mode daemon ownership survives a leftover dead watcher lock"
}

test_hook_away_mode_blocks_without_any_supervisor() {
  local dir out status
  dir=$(make_away_home_between_cycles "$TMP_ROOT/hook-afk-no-supervisor")
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "away mode with no daemon and no watcher must still block"
  assert_contains "$out" "$AWAY_REQUIRED_REASON" "away-mode block must point at the daemon, not normal supervision"
  pass "fm-turnend-guard: away mode with no daemon and no watcher still blocks"
}

test_hook_away_mode_blocks_on_dead_daemon() {
  local dir dead out status
  dir=$(make_away_home_between_cycles "$TMP_ROOT/hook-afk-dead-daemon")
  dead=$(nonexistent_pid)
  record_daemon_lock "$dir" "$dead" "dead daemon identity"
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "a daemon lock left by a dead daemon must not satisfy supervision"
  assert_contains "$out" "$AWAY_REQUIRED_REASON" "away-mode block must point at the daemon, not normal supervision"
  pass "fm-turnend-guard: away mode blocks on a dead away-mode daemon"
}

test_hook_away_mode_blocks_on_pid_reused_daemon() {
  local dir pid out status
  dir=$(make_away_home_between_cycles "$TMP_ROOT/hook-afk-reused-daemon")
  sleep 60 &
  pid=$!
  # Same pid, an identity from some earlier process: exactly what a recycled pid
  # looks like, and the reason a bare kill -0 is not ownership evidence.
  record_daemon_lock "$dir" "$pid" "some other process identity"
  out=$(run_hook "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "a live pid whose recorded identity does not match must not satisfy supervision"
  assert_contains "$out" "$AWAY_REQUIRED_REASON" "away-mode block must point at the daemon, not normal supervision"
  pass "fm-turnend-guard: away mode blocks on a pid-reused away-mode daemon lock"
}

test_hook_away_mode_blocks_on_stale_beacon() {
  local dir pid out status
  dir=$(make_away_home_between_cycles "$TMP_ROOT/hook-afk-stale-beacon")
  touch -t 202001010000 "$dir/state/.last-watcher-beat"
  sleep 60 &
  pid=$!
  record_daemon_lock "$dir" "$pid" || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify live away-mode daemon holder"
  }
  out=$(run_hook "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "a live daemon that stopped restarting its watcher must block once the beacon goes stale"
  assert_contains "$out" "$AWAY_REQUIRED_REASON" "away-mode block must point at the daemon, not normal supervision"
  pass "fm-turnend-guard: away-mode daemon ownership never substitutes for a fresh beacon"
}

test_hook_daemon_lock_is_ignored_without_away_mode() {
  local dir pid out status
  dir=$(make_away_home_between_cycles "$TMP_ROOT/hook-no-afk-daemon-lock")
  rm -f "$dir/state/.afk"
  sleep 60 &
  pid=$!
  record_daemon_lock "$dir" "$pid" || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify live daemon holder"
  }
  out=$(run_hook "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "with away mode off the strict watcher predicate must be unchanged"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  pass "fm-turnend-guard: a daemon lock proves nothing while away mode is off"
}

# --- AWAY MODE: beacon grace derives from the poll cadence -------------------
#
# The daemon starts a fresh one-shot watcher only after it finishes handling
# the previous wake, and that handling can legitimately outrun a flat 300s
# window under load (a slow registered check, a busy supervisor pane) with the
# daemon perfectly healthy throughout (fm-turnend-guard-afk-race). The guard
# must accept a live daemon there once FM_POLL justifies the wider window, but
# must still block a dead daemon or a beacon older than that wider grace.

test_hook_away_daemon_allows_beacon_within_poll_derived_grace() {
  local dir pid out status beat
  dir=$(make_away_home_between_cycles "$TMP_ROOT/hook-afk-poll-grace-healthy")
  sleep 60 &
  pid=$!
  record_daemon_lock "$dir" "$pid" || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify live away-mode daemon holder"
  }
  # 400s is stale under the flat 300s default, but not under the poll-derived
  # grace (max(300, FM_POLL + 60) = 660 at FM_POLL=600) - a live daemon that
  # simply has not finished restarting its watcher yet.
  beat=$(( $(date +%s) - 400 ))
  fm_touch_epoch "$beat" "$dir/state/.last-watcher-beat"
  out=$(FM_GUARD_GRACE='' FM_POLL=600 run_hook "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "a live daemon with a beacon within the poll-derived grace must not block"
  [ -z "$out" ] || fail "away-mode daemon within poll-derived grace still produced a block banner: $out"
  pass "fm-turnend-guard: away-mode beacon freshness uses the poll-derived grace, not the flat default"
}

test_hook_away_daemon_blocks_dead_daemon_despite_poll_derived_grace() {
  local dir dead out status
  dir=$(make_away_home_between_cycles "$TMP_ROOT/hook-afk-poll-grace-dead-daemon")
  dead=$(nonexistent_pid)
  record_daemon_lock "$dir" "$dead" "dead daemon identity"
  out=$(FM_GUARD_GRACE='' FM_POLL=600 run_hook "$dir" false); status=$?
  expect_code 2 "$status" "a wider poll-derived grace must not paper over a dead daemon"
  assert_contains "$out" "$AWAY_REQUIRED_REASON" "away-mode block must point at the daemon, not normal supervision"
  pass "fm-turnend-guard: a dead away-mode daemon still blocks under the poll-derived grace"
}

test_hook_away_daemon_blocks_beacon_older_than_poll_derived_grace() {
  local dir pid out status beat
  dir=$(make_away_home_between_cycles "$TMP_ROOT/hook-afk-poll-grace-stale")
  sleep 60 &
  pid=$!
  record_daemon_lock "$dir" "$pid" || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify live away-mode daemon holder"
  }
  # 700s exceeds even the wider poll-derived grace (660 at FM_POLL=600), so a
  # live daemon that has genuinely stopped restarting its watcher still blocks.
  beat=$(( $(date +%s) - 700 ))
  fm_touch_epoch "$beat" "$dir/state/.last-watcher-beat"
  out=$(FM_GUARD_GRACE='' FM_POLL=600 run_hook "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "a beacon older than the poll-derived grace must still block"
  assert_contains "$out" "$AWAY_REQUIRED_REASON" "away-mode block must point at the daemon, not normal supervision"
  pass "fm-turnend-guard: the poll-derived grace is bounded, not unlimited"
}

test_hook_no_afk_ignores_poll_derived_grace() {
  local dir pid out status beat
  dir=$(make_away_home_between_cycles "$TMP_ROOT/hook-no-afk-poll-grace")
  rm -f "$dir/state/.afk"
  sleep 60 &
  pid=$!
  record_daemon_lock "$dir" "$pid" || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify live daemon holder"
  }
  # 400s would be within the poll-derived grace the away-mode branch would
  # accept, but away mode is off here, so the strict watcher predicate and its
  # flat default govern instead - old behavior, unaffected by FM_POLL.
  beat=$(( $(date +%s) - 400 ))
  fm_touch_epoch "$beat" "$dir/state/.last-watcher-beat"
  out=$(FM_GUARD_GRACE='' FM_POLL=600 run_hook "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "without .afk, FM_POLL must not widen the strict watcher predicate's grace"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  pass "fm-turnend-guard: with away mode off, the poll-derived grace never applies"
}

test_post_install_stop_continues_once() (
  local scenario=$1 dir="$TMP_ROOT/post-install-$1" state project checkout watch_pid='' rc head next_head key seq stamp id pin
  make_primary_dir "$dir" >/dev/null
  cp -R "$ROOT/bin/." "$dir/bin/"
  state="$dir/state"; project="$dir/sample"; checkout="$dir/ship-copy"
  mkdir -p "$dir/data/delivery" "$dir/data/next" "$dir/config" "$dir/projects"
  ln -s "$BASH" "$dir/codex"
  git init -q -b main "$project" || fail 'fixture project'
  git -C "$project" commit -qm base --allow-empty || fail 'fixture base'
  git -C "$project" worktree add --quiet -b fm/delivery "$checkout" || fail 'fixture ship copy'
  git -C "$checkout" commit -qm delivery --allow-empty || fail 'fixture exact delivery'
  head=$(git -C "$checkout" rev-parse HEAD)
  git -C "$project" switch -qc local || fail 'fixture overlay'
  printf 'private overlay\n' > "$project/overlay.txt"
  git -C "$project" add overlay.txt || fail 'fixture stage private patch'
  git -C "$project" commit -qm overlay || fail 'fixture private patch'
  printf 'project=%s\nkind=ship\nmode=local-only\nbranch=fm/delivery\nworktree=%s\nspawn_gen=delivery-fixture\n' \
    "$project" "$checkout" > "$state/delivery.meta"
  printf 'done: exact delivery\n' > "$state/delivery.status"
  printf 'backend = "markdown"\n[markdown]\npath = "data/backlog.md"\n' > "$dir/.tasks.toml"
  printf '# Backlog\n\n## In flight\n\n## Queued\n\n## Done\n' > "$dir/data/backlog.md"
  tasks-axi add delivery 'Exact delivery' --kind ship --repo sample --file "$dir/data/backlog.md" >/dev/null || fail 'fixture delivered row'
  tasks-axi start delivery --file "$dir/data/backlog.md" >/dev/null || fail 'fixture delivered task in flight'
  tasks-axi add next 'First ordinary continuation' --kind ship --repo sample --file "$dir/data/backlog.md" >/dev/null || fail 'fixture queued task'
  printf -- '- sample [local-only +yolo] - Fixture project at %s (added 2026-01-01)\n' "$project" > "$dir/data/projects.md"
  cat > "$dir/data/next/brief.md" <<'BRIEF'
# Task
## Captain's intent
Continue the installed delivery.
## Firstmate spec
Exercise the ordinary dispatch and record first work.
Delivery contract: mode=local-only
Ship branch: fm/next
Dispatch harness: codex
Dispatch model: fixture
Dispatch effort: high
BRIEF
  printf '6\nmax-load1 8\npressure-file %s\n' "$dir/pressure.json" > "$dir/config/lane-capacity"
  printf '%s\n' '{"schema":"lookout.beat","schema_version":"1.0","host":"fixture","interval_s":600,"machine":{"pressure":{"level":"ok"},"load":{"l1":6.5},"mem":{"avail_gb":4,"total_gb":8},"disks":[{"label":"home","free_gb":20}]}}' > "$dir/pressure.json"
  printf '123\nFixture pause\nnext\n' > "$state/.pause-general"
  cp "$state/.pause-general" "$dir/pause.before"
  cp "$dir/config/lane-capacity" "$dir/capacity.before"
  for id in held-1a held-051; do
    pin=1111111111111111111111111111111111111111
    [ "$id" != held-051 ] || pin=2222222222222222222222222222222222222222
    { printf '%s\n' "$project"; printf '%s\0' "$id" "$project" --mode local-only --local-base-commit "$pin"; } > "$state/$id.spawn-deferred"
    cp "$state/$id.spawn-deferred" "$dir/$id.before"
  done
  stamp=$(date +%s)
  printf '%s\t18722\tcheck\tworker-idle:held-051\tcheck: retained continuation\n' "$stamp" > "$state/.wake-queue"
  printf '18722\n' > "$state/.wake-queue.seq"
  cp "$state/.wake-queue" "$dir/queue.before"
  cat > "$dir/bin/fm-guard.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  cat > "$dir/bin/fm-spawn.sh" <<'SH'
#!/usr/bin/env bash
set -eu
[ "$1" = next ] && [ "${FM_AUTODISPATCH:-0}" = 1 ] || exit 2
printf '%s\n' "$1" >> "$FM_HOME/orders"
printf 'kind=ship\nmode=local-only\nspawn_gen=next-fixture\n' > "$FM_STATE_OVERRIDE/next.meta"
tasks-axi start next --file "$FM_DATA_OVERRIDE/backlog.md" >/dev/null
FM_TASK_ID=next bash "${BASH_SOURCE[0]%/*}/fm-task-status.sh" next working 'First work through the ordinary fixture' >/dev/null
SH
  chmod +x "$dir/bin/fm-guard.sh" "$dir/bin/fm-spawn.sh"
  mv "$dir/bin/fm-primary-action.sh" "$dir/bin/fm-primary-action-native.sh"
  cat > "$dir/bin/fm-primary-action.sh" <<'SH'
#!/usr/bin/env bash
set -eu
native="${BASH_SOURCE[0]%/*}/fm-primary-action-native.sh"
if [ "${FM_TEST_LOSE_PUBLICATION_RESULT:-0}" = 1 ] && [ "$1" = open ]; then
  bash "$native" "$@"
  test -f "$FM_STATE_OVERRIDE/primary-actions/$2/.check-published-$3"
  exit 75
fi
exec bash "$native" "$@"
SH
  chmod +x "$dir/bin/fm-primary-action.sh"
  sleep 900 & watch_pid=$!
  trap 'if [ -n "$watch_pid" ]; then kill -TERM "$watch_pid" 2>/dev/null || true; wait "$watch_pid" 2>/dev/null || true; fi' EXIT
  record_watcher_lock "$dir" "$watch_pid" "$(watcher_identity "$dir" "$watch_pid")"
  touch "$state/.last-watcher-beat"
  fixture() {
    FM_HOME="$dir" FM_ROOT_OVERRIDE="$dir" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$dir/config" \
      FM_DATA_OVERRIDE="$dir/data" FM_DIAGNOSTICS=0 "$@"
  }
  refresh_continuations() {
    # shellcheck disable=SC2016 # The watcher reads its own fixture paths.
    fixture bash -c '
      . "$FM_HOME/bin/fm-watch.sh"
      plan=$(bash "$SCRIPT_DIR/fm-tasks-axi.sh" work continuations --poll) || exit
      fm_primary_backlog_tick "$plan"
    '
  }
  end_turn() {
    touch "$state/.last-watcher-beat"
    # shellcheck disable=SC2016 # The fixture writes the lock in its owning process.
    fixture "$dir/codex" -c '
      printf "%s\n" "$$" > "$FM_STATE_OVERRIDE/.lock"
      printf "%s\n" "$$" >> "$FM_HOME/stop-owners"
      printf "%s\n" "$1" |
        bash "$FM_HOME/bin/fm-turnend-guard.sh"
      rc=$?
      exit "$rc"
    ' _ "{\"hook_event_name\":\"Stop\",\"stop_hook_active\":${1:-false}}"
  }
  fixture bash "$dir/bin/fm-merge-local.sh" delivery > "$dir/merge.out" 2>&1 || fail "native install failed: $(cat "$dir/merge.out")"
  refresh_continuations || fail 'watcher did not publish continuations after installation'
  [ "$(git -C "$project" rev-parse main)" = "$head" ] || fail 'fixture did not install the exact main head'
  git -C "$project" merge-base --is-ancestor "$head" HEAD || fail 'fixture did not verify the overlay'
  # The first Stop hits an unavailable queue. The successor must finish the same publication.
  mv "$state/.wake-queue" "$dir/queue.saved"
  mkdir "$state/.wake-queue"
  rc=0; end_turn > "$dir/first.out" 2>&1 || rc=$?
  expect_code 2 "$rc" 'installed delivery left no continuation at Stop'
  rmdir "$state/.wake-queue"
  mv "$dir/queue.saved" "$state/.wake-queue"
  if [ "$scenario" = publication-cut ]; then
    rc=0; FM_TEST_LOSE_PUBLICATION_RESULT=1 end_turn > "$dir/published.out" 2>&1 || rc=$?
    expect_code 2 "$rc" 'publication result was interrupted'
  fi
  rc=0; end_turn > "$dir/successor.out" 2>&1 || rc=$?
  expect_code 2 "$rc" "successor did not receive the continuation: $(cat "$dir/successor.out")"
  key="after-install-delivery-$head"
  assert_present "$state/primary-actions/next/.check-published-$key" 'missing durable continuation'
  seq=$(awk -F '\t' -v key="primary-action:next:$key" '$3=="check" && $4==key {print $2}' "$state/.wake-queue")
  case "$seq" in ''|*[!0-9]*) fail 'expected exactly one native continuation row' ;; esac
  [ "$seq" -gt 18722 ] || fail 'continuation did not follow 18722'
  if [ "$scenario" = overlapping-installs ]; then
    git -C "$checkout" commit -qm overlap --allow-empty || fail 'fixture overlapping delivery'
    next_head=$(git -C "$checkout" rev-parse HEAD)
    fixture bash "$dir/bin/fm-merge-local.sh" delivery > "$dir/merge-overlap.out" 2>&1 || fail "overlapping install failed: $(cat "$dir/merge-overlap.out")"
    [ "$(git -C "$project" rev-parse main)" = "$next_head" ] || fail 'overlapping delivery did not reach main'
  fi
  rc=0; end_turn > "$dir/replay.out" 2>&1 || rc=$?
  expect_code 2 "$rc" 'the next session must be offered the existing continuation'
  assert_grep "$key" "$dir/replay.out" 'the next session received a different action'
  [ "$(tail -n 2 "$dir/stop-owners" | sort -u | wc -l)" -eq 2 ] || fail 'the replay did not use another session'
  [ ! -f "$dir/orders" ] || fail 'a published action was mistaken for dispatched work'
  rc=0; end_turn true > "$dir/follow-up.out" 2>&1 || rc=$?
  expect_code 0 "$rc" 'a follow-up Stop repeated the same continuation within the turn'
  fixture bash "$dir/bin/fm-autodispatch.sh" next || fail 'the continuation did not dispatch through its native route'
  assert_grep 'First work through the ordinary fixture' "$state/next.status" 'first work was not recorded'
  [ "$(cat "$dir/orders")" = next ] || fail 'expected one dispatch order'
  fixture bash "$dir/bin/fm-primary-action.sh" resolve next "$key" || fail 'fixture continuation resolution'

  # The overlap already left another installation to reconcile. The cut
  # scenario needs a new installation to exercise a verified empty queue.
  if [ "$scenario" = publication-cut ]; then
    git -C "$checkout" commit -qm second --allow-empty || fail 'fixture second delivery'
    next_head=$(git -C "$checkout" rev-parse HEAD)
    fixture bash "$dir/bin/fm-merge-local.sh" delivery > "$dir/merge-two.out" 2>&1 || fail "second install failed: $(cat "$dir/merge-two.out")"
  fi
  refresh_continuations || fail 'watcher did not verify the updated queue'
  rc=0; end_turn > "$dir/wait.out" 2>&1 || rc=$?
  if [ "$rc" -ne 0 ]; then
    fixture bash "$dir/bin/fm-tasks-axi.sh" work continuations > "$dir/wait.plan" 2>&1 || true
    fail "legitimate wait did not end quietly (exit $rc): $(cat "$dir/wait.out" "$dir/wait.plan")"
  fi
  assert_grep "$next_head no eligible queued brief" "$state/.post-install-wait" 'missing verified wait'
  if compgen -G "$state/.post-install-continuations/*.pending" >/dev/null; then
    fail 'installation receipt still pending after action resolution and verified wait'
  fi
  head -n 1 "$state/.wake-queue" | cmp -s "$dir/queue.before" - || fail '18722 changed'
  [ "$(awk -F '\t' '$4 ~ /^primary-action:next:after-install-/ {n++} END {print n+0}' "$state/.wake-queue")" = 1 ] || fail 'continuation was duplicated'
  cmp -s "$dir/pause.before" "$state/.pause-general" || fail 'pause changed'
  cmp -s "$dir/capacity.before" "$dir/config/lane-capacity" || fail 'capacity changed'
  for id in held-1a held-051; do cmp -s "$dir/$id.before" "$state/$id.spawn-deferred" || fail "$id pin changed"; done
  pass "$scenario: verified installation continues once across Stop recovery and records first work or a legitimate wait"
)

# shellcheck disable=SC2030 # These fixture exports belong only to this test subshell.
test_shared_automatic_continuations() (
  local dir="$TMP_ROOT/shared-continuations" out rc=0 node count now
  make_primary_dir "$dir" >/dev/null
  cp -R "$ROOT/bin/." "$dir/bin/"
  mkdir -p "$dir/config" "$dir/data" "$dir/tools"
  printf 'backend = "markdown"\n[markdown]\npath = "data/backlog.md"\n' > "$dir/.tasks.toml"
  printf '# Backlog\n\n## In flight\n\n## Queued\n\n## Done\n' > "$dir/data/backlog.md"
  cp "$dir/data/backlog.md" "$dir/empty"
  tasks-axi add review 'Review the installed result' --kind primary --file "$dir/data/backlog.md" >/dev/null || fail 'primary task setup'
  cp "$dir/data/backlog.md" "$dir/ready"
  export FM_HOME="$dir" FM_ROOT_OVERRIDE="$dir" FM_STATE_OVERRIDE="$dir/state" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config" FM_DIAGNOSTICS=0
  node=$(command -v node) || fail "Node required by the canonical reader"
  # The counts below measure the board projection; parsed text kept on disk
  # between processes would hide its invalidation.
  export FM_FIXTURE_NODE="$node" FM_FIXTURE_READER_CALLS="$dir/parser.calls" FM_CANONICAL_CACHE=0
  cat > "$dir/tools/node" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --input-type=module ]; then printf 'parse\n' >> "$FM_FIXTURE_READER_CALLS"; fi
exec "$FM_FIXTURE_NODE" "$@"
SH
  chmod +x "$dir/tools/node"
  export PATH="$dir/tools:$PATH"
  ln -sf "$BASH" "$dir/codex"

  native_stop() {
    # shellcheck disable=SC2016 # The isolated harness owns these expansions.
    "$dir/codex" -c '
      printf "%s\n" "$$" > "$FM_STATE_OVERRIDE/.lock"
      cd "$FM_HOME" || exit 1
      printf "%s\n" "{\"hook_event_name\":\"Stop\",\"stop_hook_active\":$1}" |
        bash bin/fm-codex-stop-autoarm.sh --guard
    ' _ "$1"
  }
  refresh_continuations() (
    # shellcheck source=/dev/null # The watcher is linted separately.
    . "$dir/bin/fm-watch.sh"
    ready_work_tick rearm
  )
  refresh_continuations > "$dir/watcher.out" 2>&1 || fail "watcher read failed: $(cat "$dir/watcher.out")"
  [ -s "$dir/state/.primary-backlog-next" ] || fail 'watcher did not publish its duty'
  count=$(wc -l < "$FM_FIXTURE_READER_CALLS")
  native_stop false > "$dir/stop.out" 2>&1 || rc=$?
  [ "$rc" = 2 ] || fail "Stop lost its eligible duty: $(cat "$dir/stop.out")"
  assert_grep 'Primary-owned work remains eligible: review' "$dir/stop.out" 'Stop requires the eligible duty'
  [ "$(wc -l < "$FM_FIXTURE_READER_CALLS")" -eq "$count" ] || fail 'Stop queried the canonical board again'
  out=$(native_stop true 2>&1) || fail "follow-up Stop repeated the block: $out"
  [ "$(grep -Fc 'primary-work:continue:review' "$dir/state/.wake-queue")" = 1 ] ||
    fail 'the continuation did not preserve exactly one wake'

  printf 'backend=herdr\nkind=ship\nwindow=fixture:w1:p2\nspawn_gen=worker\n' > "$dir/state/worker.meta"
  bash "$dir/bin/fm-tasks-axi.sh" work continuations --poll >/dev/null || fail 'cannot refresh the board projection'
  count=$(wc -l < "$FM_FIXTURE_READER_CALLS")
  out=$(python3 -B "$dir/bin/fm-overseer-observations.py" worker-review "$dir/state" 900) || fail 'cannot read the worker census'
  assert_contains "$out" 'missing observation' 'a cached backlog hid a missing observation'
  now=$(date +%s)
  mkdir -p "$dir/state/worker-inventory"
  printf '%s\tworker\tfixture:w1:p2\tpresent\tworking\tterm-one\n' "$now" > "$dir/state/worker-inventory/worker"
  out=$(python3 -B "$dir/bin/fm-overseer-observations.py" worker-review "$dir/state" 900) || fail 'cannot refresh the worker census'
  [ -z "$out" ] || fail "the census reused its old gap: $out"
  [ "$(wc -l < "$FM_FIXTURE_READER_CALLS")" -eq "$count" ] || fail 'the worker census rebuilt a matching canonical board'
  rm -f -- "$dir/state/worker.meta"

  printf '1\nPause this task\n' > "$dir/state/.pause-general"
  out=$(native_stop false 2>&1) || fail "a newly paused duty held Stop: $out"
  rm -f -- "$dir/state/.pause-general"
  count=$(wc -l < "$FM_FIXTURE_READER_CALLS")
  cp "$dir/empty" "$dir/data/backlog.md"
  rc=0; out=$(native_stop false 2>&1) || rc=$?
  [ "$rc" = 2 ] || fail "Stop accepted a stale projection without supervision: $out"
  assert_not_contains "$out" 'Primary-owned work remains eligible' 'Stop must not repeat a removed task'
  [ "$(wc -l < "$FM_FIXTURE_READER_CALLS")" -eq "$count" ] || fail 'Stop refreshed the board itself'
  refresh_continuations || fail 'watcher did not publish the empty queue'
  out=$(native_stop false 2>&1) || fail "Stop held after a verified empty queue: $out"
  cp "$dir/ready" "$dir/data/backlog.md"
  refresh_continuations || fail 'watcher did not publish the recovered duty'
  rc=0; out=$(native_stop false 2>&1) || rc=$?
  [ "$rc" = 2 ] || fail "Stop reused an empty verdict after work became eligible: $out"
  local fresh warm
  fresh=$(bash "$dir/bin/fm-tasks-axi.sh" work continuations) || fail 'canonical continuation failed'
  count=$(wc -l < "$FM_FIXTURE_READER_CALLS")
  warm=$(bash "$dir/bin/fm-tasks-axi.sh" work continuations --poll) || fail 'cached continuation failed'
  [ "$warm" = "$fresh" ] || fail 'reused continuation lost the dispatch revision or changed the work order'
  [ "$(wc -l < "$FM_FIXTURE_READER_CALLS")" -eq "$count" ] || fail 'warm continuation rebuilt the canonical view'

  cat > "$dir/data/backlog.md" <<'MD'
# Backlog

## In flight

## Queued

- [ ] old - Verify the current plan (kind: ship) (created: 2020-01-01)

## Done
MD
  fresh=$(bash "$dir/bin/fm-tasks-axi.sh" work continuations --poll) || fail 'continuation with plan review failed'
  jq -e '.alignment_review.old.review_due and (.tasks | length == 0)' <<< "$fresh" >/dev/null ||
    fail 'old task did not wait for plan review'
  count=$(wc -l < "$FM_FIXTURE_READER_CALLS")
  warm=$(bash "$dir/bin/fm-tasks-axi.sh" work continuations --poll) || fail 'cached plan review failed'
  [ "$warm" = "$fresh" ] || fail 'reused continuation lost the plan review'
  [ "$(wc -l < "$FM_FIXTURE_READER_CALLS")" -eq "$count" ] || fail 'warm plan review rebuilt the canonical view'

  mv "$dir/data/backlog.md" "$dir/missing"
  rc=0; out=$(native_stop false 2>&1) || rc=$?
  [ "$rc" = 2 ] || fail "Stop accepted an unreadable backlog: $out"
  assert_contains "$out" 'The watcher has no current continuation view' 'failed source does not reuse the cached answer'
  pass 'watcher and Stop share one successful projection and recheck changed or missing inputs'
)

# These cases share the primary lock, pane list and ordinary Stop adapters
# of test_worker_review_waits. A second task owns the prerequisite.
worker_wait_linked_owner() (
  local dir=$1 state=$2
  local receipt=$state/worker-dispositions/right.json prior="$dir/old-review" phase out rc count=0
  local backlog=$dir/data/backlog.md reviewed="$dir/linked-review" event
  cp "$receipt" "$prior"
  cp "$backlog" "$dir/original-backlog"
  mkdir -p "$state/right.inbox" "$dir/data/repair" "$dir/repair-copy"
  printf 'Existing instruction\n' > "$state/right.inbox/001.msg"
  repair_state() {
    awk -v section="## $1" '/repair - Repair/ {next}
      {print} $0 == section {print (section=="## Done" ? "- [x]" : "- [ ]") " repair - Repair (kind: ship)" \
          (section=="## In flight" ? " (since 2026-01-01)" : "")}' \
      "$dir/original-backlog" > "$backlog"
  }
  repair_state Queued
  record_wait right repair 3600 || fail 'cannot record linked wait'
  cp "$receipt" "$reviewed"
  # A pre-upgrade wait stored only the exact fingerprint.
  jq 'del(.evidence, .evidence_digest)' "$reviewed" > "$receipt"
  out=$(review --blocking) || fail 'could not verify the older wait'
  [ -z "$out" ] || fail "a verifiable old wait reopened: $out"
  touch -t 202001010000 "$state/right.inbox/001.msg"
  rc=0; out=$(primary claude stop 2>&1) || rc=$?
  expect_code 2 "$rc" 'a changed legacy wait suppressed Stop without evidence'
  assert_contains "$out" 'legacy fingerprint' 'a changed legacy wait claimed an unknown cause'
  cp "$reviewed" "$receipt"
  for phase in retouch launch progress; do
    case "$phase" in
      retouch)
        touch -t 202001020000 "$state/right.inbox/001.msg"
        printf 'Original scope\n' > "$dir/data/repair/brief.md"
        out=$(review --blocking) || fail 'read-only review failed before launch'
        [ -z "$out" ] || fail "a first brief changed the pending assignment: $out"
        out=$(review --blocking --at-stop) || fail 'could not inspect unowned Stop'
        assert_contains "$out" 'could not be verified' 'foreign session recorded a launch'
        [ ! -e "$state/worker-dispositions/.linked-right.json" ] || fail 'read-only or foreign review recorded a launch' ;;
      launch)
        repair_state 'In flight'
        printf 'kind=ship\nbackend=herdr\nspawn_gen=first\nendpoint_task_id=repair\nwindow=lab:p-owner\nherdr_session=lab\nherdr_pane_id=p-owner\nworktree=%s\n' \
          "$dir/repair-copy" > "$state/repair.meta"
        printf '%s\tfirst\tlab:p-owner\tpresent\tworking\tterm-owner\n' "$(date +%s)" > "$state/worker-inventory/repair"
        printf 'working: preparing the check\n' > "$state/repair.status" ;;
      progress)
        printf 'working: validation running\npaused: [wait-job=validation] waiting for tests\n' >> "$state/repair.status" ;;
    esac
    rc=0
    out=$(primary claude stop 2>&1) || rc=$?
    if [ "$rc" -eq 2 ] && [[ "$out" == *'right'*'no matching park receipt'* ]]; then
      count=$((count + 1))
    elif [ "$rc" != 0 ]; then
      fail "unexpected $phase interruption: $out"
    fi
  done
  printf 'Routine owner changes blocked %s of 3 Stops\n' "$count"
  [ "$count" = 0 ] || fail 'routine owner progress interrupted the reviewed wait'
  out=$(primary codex stop 2>&1) || fail "Codex repeated the wait: $out"
  assert_contains "$(review)" 'owner=repair' 'the open prerequisite disappeared'
  cmp -s "$receipt" "$reviewed" || fail 'a read-only check extended or replaced the receipt'
  cp "$state/worker-dispositions/.linked-right.json" "$dir/saved-launch" || fail 'missing first launch observation'
  printf '{}\n' > "$state/worker-dispositions/.linked-right.json"
  assert_contains "$(review --blocking)" 'linked launch observation could not be verified' 'broken launch evidence was trusted'
  mv "$dir/saved-launch" "$state/worker-dispositions/.linked-right.json"
  printf 'New scope\n' > "$dir/data/repair/brief.md"
  assert_contains "$(review --blocking)" 'linked task repair brief' 'the original wait hid a later assignment change'
  printf 'Original scope\n' > "$dir/data/repair/brief.md"
  sed -i.bak 's/repair-copy/replaced-copy/' "$state/repair.meta"
  assert_contains "$(review --blocking)" 'linked task repair registration' 'the first launch hid a later checkout change'
  mv "$state/repair.meta.bak" "$state/repair.meta"
  cp "$state/repair.status" "$dir/routine"
  for event in failed blocked needs-decision 'done'; do
    printf '%s: sensitive content\nworking: cleanup\n' "$event" > "$state/repair.status"
    out=$(review --blocking) || fail "cannot read $event"
    assert_contains "$out" "linked task repair status ($event)" 'a later update buried a new event'
    assert_not_contains "$out" 'sensitive content' 'a reminder copied linked task contents'
    assert_not_contains "$out" "$dir" 'a reminder copied a private path'
  done
  printf 'working [review-action=review-head]: ready for review\n' > "$state/repair.status"
  assert_contains "$(review --blocking)" 'linked task repair status (review)' 'a request for review was hidden'
  mv "$dir/routine" "$state/repair.status"
  printf 'New instruction\n' > "$state/right.inbox/002.msg"
  assert_contains "$(review --blocking)" 'steering inbox' 'an added message was ignored'
  rm "$state/right.inbox/002.msg"
  printf 'Replaced instruction\n' > "$state/right.inbox/001.msg"
  assert_contains "$(review --blocking)" 'steering inbox' 'changed message contents were ignored'
  printf 'Existing instruction\n' > "$state/right.inbox/001.msg"
  printf 'Ready\n' > "$dir/data/repair/report.md"
  assert_contains "$(review --blocking)" 'linked task repair report' 'a report was ignored'
  rm "$dir/data/repair/report.md"
  sed -i.bak 's/endpoint_task_id=repair/endpoint_task_id=another/' "$state/repair.meta"
  assert_contains "$(review --blocking)" 'registration could not be verified' 'an unrelated launch was trusted'
  mv "$state/repair.meta.bak" "$state/repair.meta"
  cp "$backlog" "$dir/in-flight"
  cp "$dir/original-backlog" "$backlog"
  assert_contains "$(review --blocking)" 'linked task repair removed' 'lost ownership did not reopen the wait'
  mv "$dir/in-flight" "$backlog"
  record_wait right repair 3600 || fail 'cannot review the active owner'
  mv "$state/repair.meta" "$dir/owner"
  assert_contains "$(review --blocking)" 'linked task repair registration' 'a lost registration was ignored'
  mv "$dir/owner" "$state/repair.meta"
  sed -i.bak 's/spawn_gen=first/spawn_gen=second/' "$state/repair.meta"
  sed -i.bak 's/first/second/' "$state/worker-inventory/repair"
  out=$(review --blocking) || fail 'unable to inspect relaunched owner'
  [ -z "$out" ] || fail "valid relaunch interrupted the reviewed prerequisite: $out"
  printf 'working: updating a shared prerequisite\n' > "$state/next.status"
  export REVIEW_BASH
  REVIEW_BASH=$(command -v bash)
  cat > "$dir/tools/bash" <<'TRACE'
#!/bin/sh
if [ "${1:-}" = -c ] && [ "${3:-}" = worker-review-status ]; then
  printf 'probe\n' >> "$FM_HOME/status-probes"
  [ ! -e "$FM_HOME/unavailable" ] || exit 1
fi
exec "$REVIEW_BASH" "$@"
TRACE
  chmod +x "$dir/tools/bash"
  out=$(review --blocking) || fail 'shared linked state could not be read'
  [ -z "$out" ] && [ "$(wc -l < "$dir/status-probes")" -eq 2 ] ||
    fail "expected one probe for each distinct linked worker: $out"
  : > "$dir/status-probes"
  touch "$dir/unavailable"
  out=$(review --blocking) || fail 'failure could not be surfaced'
  assert_contains "$out" 'status could not be verified' 'a failed probe reused the previous result'
  [ "$(wc -l < "$dir/status-probes")" -le 2 ] || fail 'each wait retried the same failed probe'
  rm "$dir/unavailable" "$state/next.status" "$dir/tools/bash"
  repair_state Done
  rc=0; out=$(primary codex stop 2>&1) || rc=$?
  expect_code 2 "$rc" 'completed prerequisite did not block Stop'
  assert_contains "$out" 'repair' 'changed prerequisite was not identified'
  assert_contains "$out" 'done' 'the new prerequisite state was omitted'
  mv "$prior" "$receipt"
  mv "$dir/original-backlog" "$backlog"
  rm "$state/repair.meta" "$state/repair.status" "$state/worker-inventory/repair" "$state/right.inbox/001.msg"
  pass 'routine owner progress keeps the wait visible and completion interrupts Stop'
)

test_worker_review_waits() (
  local dir="$TMP_ROOT/worker-waits" state task kind tree now out pid rc harness key
  make_primary_dir "$dir" >/dev/null
  cp -R "$ROOT/bin/." "$dir/bin/"
  state=$dir/state
  mkdir -p "$state/worker-inventory" "$dir/boards" "$dir/config" "$dir/tools"
  fixture() {
    # shellcheck disable=SC2031 # Each fixture has its own PATH in a separate subshell.
    env FM_HOME="$dir" FM_ROOT_OVERRIDE="$dir" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config" \
      FM_BACKEND_HERDR_BIN="$dir/tools/herdr" FM_BACKEND_HERDR_CLIENT_SESSION=lab LAVISH_AXI_STATE_DIR="$dir/boards" PATH="$dir/tools:$PATH" "$@"
  }
  cat > "$dir/tools/herdr" <<'SH'
#!/usr/bin/env bash
case "$1 $2" in
  "pane list")
    if [ -f "$FM_HOME/rotate" ]; then
      # Publish a new sample for a later worker across a second boundary.
      sleep 1
      now=$(date +%s)
      for t in early late; do
        path=$FM_HOME/state/worker-inventory/$t
        printf '%s\t%s\n' "$now" "$(cut -f2- "$path")" > "$path.new"
        mv "$path.new" "$path"
      done
      touch "$FM_HOME/state/.watch-worker-inventory.cursor"
    fi
    cat "$FM_HOME/panes" ;;
  "pane get") [ "$3" = p-live ] || exit 3; cat "$FM_HOME/foreground" ;;
  *) exit 2 ;;
esac
SH
  cat > "$dir/tools/curl" <<'SH'
#!/usr/bin/env bash
cat "$FM_HOME/health"
SH
  chmod +x "$dir/tools/herdr" "$dir/tools/curl"
  printf '%s\n' '{"result":{"panes":[{"pane_id":"p-live"}]}}' > "$dir/panes"
  printf '%s\n' '{"result":{"pane":{"pane_id":"p-live","terminal_id":"term-live","foreground_cwd":"/elsewhere"}}}' > "$dir/foreground"
  now=$(date +%s)
  for task in early late; do
    printf 'backend=herdr\nkind=ship\nendpoint_task_id=%s\nspawn_gen=g\nwindow=lab:p-%s\nherdr_session=lab\nherdr_pane_id=p-%s\n' \
      "$task" "$task" "$task" > "$state/$task.meta"
  done
  printf '%s\tg\t\tunknown\tpaused\t-\n' "$now" > "$state/worker-inventory/early"
  printf '%s\tg\tlab:p-late\tpresent\tworking\tt-late\n' "$now" > "$state/worker-inventory/late"
  review() { fixture python3 -B "$dir/bin/fm-overseer-observations.py" worker-review "$state" 900 --defer-to-pass "$@"; }
  touch "$dir/rotate"
  out=$(review) || fail 'could not read a rotating inventory'
  assert_contains "$out" 'early' 'the early lookup was not exercised'
  assert_not_contains "$out" 'late' 'a sample newer than scan start was considered expired'
  rm "$dir/rotate"
  printf '%s\tg\tlab:p-late\tpresent\tworking\tt-late\n' "$((now + 600))" > "$state/worker-inventory/late"
  assert_contains "$(review --blocking)" 'age=-' 'a future sample lost its signed age'
  printf '%s\tg\tlab:p-late\tpresent\tworking\tt-late\n' "$((now - 3300))" > "$state/worker-inventory/late"
  assert_contains "$(review --blocking)" 'cursor_age=' 'an expired sample lost cursor evidence'
  rm "$state/early.meta" "$state/late.meta" "$state/.watch-worker-inventory.cursor"
  pass 'a rotating inventory admits new samples and reports signed ages for genuine expiry'

  for task in left right parked board live; do
    tree=$dir/$task-copy
    mkdir -p "$tree" "$dir/data/$task"
    kind=ship
    case "$task" in left|right) kind=scout ;; esac
    {
      printf 'backend=herdr\nkind=%s\nendpoint_task_id=%s\nspawn_gen=g\nwindow=lab:p-%s\nherdr_session=lab\nherdr_pane_id=p-%s\n' "$kind" "$task" "$task" "$task"
      printf 'worktree=%s\nproject=project\nherdr_tab_id=tab\nherdr_workspace_id=workspace\n' "$tree"
    } > "$state/$task.meta"
    printf '%s\tg\tlab:p-%s\tdead\tpaused\tt-%s\n' "$now" "$task" "$task" > "$state/worker-inventory/$task"
  done
  printf '%s\tg\tlab:p-live\tcwd-mismatch\tworking\tterm-live\n' "$now" > "$state/worker-inventory/live"
  printf 'uncommitted work\n' > "$dir/live-copy/edit"
  for task in left right; do
    printf "# Task\n## Captain's intent\nVerify the capture.\n\n## Captain's requirements\n1. Verify the capture.\n" > "$dir/data/$task/brief.md"
    printf 'followups_reviewed=1\nfollowup_keys=next\n' >> "$state/$task.meta"
  done
  cat > "$dir/data/backlog.md" <<'MD'
# Backlog

## In flight

- [ ] left - Capture (kind: scout) (hold: Waiting)
- [ ] right - Capture (kind: scout) (hold: Waiting)
- [ ] parked - Keep (kind: ship) (hold: Review) (hold-kind: parked)

## Queued

- [ ] next - Capture (kind: ship) (hold: Scheduled) (hold-until: 2099-04-01)

## Done
MD
  cp "$state/parked.meta" "$state/parked.parked"
  echo park_phase=stopping >> "$state/parked.parked"
  printf 'Resume here.\n' > "$dir/data/parked/park-note.md"
  printf '1\n1\ng:1:error: task metadata is busy\n5\n' > "$state/.obligation-park-parked"
  printf '{"sessions":{"review":{"file":"%s/data/board/draft","url":"http://localhost:8123/session/abcdef","status":"open"},"hold":{"file":"%s/data/parked/draft","status":"open"},"editing":{"file":"%s/data/live/draft","status":"open"}}}\n' \
    "$dir" "$dir" "$dir" > "$dir/boards/state.json"
  printf '{"app":"lavish-axi","state_dir":"%s/boards","listeners":[]}\n' "$dir" > "$dir/health"
  ln -s "$BASH" "$dir/claude"
  ln -s "$BASH" "$dir/codex"
  sleep 150 &
  pid=$!
  trap 'kill "$pid" 2>/dev/null || :; wait "$pid" 2>/dev/null || :' EXIT
  record_watcher_lock "$dir" "$pid" "$(watcher_identity "$dir" "$pid")"
  touch "$state/.last-watcher-beat"
  primary() {
    # shellcheck disable=SC2016 # The disposable harness owns the lock.
    fixture "$dir/$1" -c '
      cd "$FM_HOME" || exit 1
      echo "$$" > state/.lock
      if [ "$2" = stop ]; then
        case "$1" in
          claude) set -- bin/fm-turnend-guard.sh --claude ;;
          codex) set -- bin/fm-codex-stop-autoarm.sh --guard ;;
        esac
        echo "{\"hook_event_name\":\"Stop\",\"stop_hook_active\":false}" | bash "$@"
        exit $?
      fi
      shift
      python3 -B bin/fm-overseer-observations.py "$@"
      exit $?
    ' _ "$@"
  }
  record_wait() {
    primary claude worker-wait state "$1" g --requirement "Check $1 evidence" --owner "$2" --condition "New evidence for $1" --review-in "$3"
  }
  snapshot() {
    cksum "$state"/*.meta "$state/parked.parked" "$dir/data/parked/park-note.md" "$dir/data/backlog.md" "$dir/live-copy/edit" "$dir/boards/state.json"
  }
  snapshot > "$dir/before"
  rc=0; out=$(primary claude stop 2>&1) || rc=$?
  expect_code 2 "$rc" 'new waits must reach the primary'
  assert_contains "$out" 'task metadata is busy' 'the actual park refusal was omitted'
  assert_contains "$out" 'worker-wait' 'the guard did not explain how to record a wait'
  primary claude worker-preserve state left g --reason 'Pending' >/dev/null 2>&1 && fail 'unfinished evidence passed preservation'
  record_wait left none 0 >/dev/null 2>&1 && fail 'a wait without a future review was accepted'
  record_wait left none 3600 || fail 'could not record an unowned requirement'
  for task in right board parked live; do
    record_wait "$task" next 3600 || fail "could not record a verified wait for $task"
  done
  out=$(review) || fail 'could not inspect waits'
  [ "$(grep -c 'waiting' <<< "$out")" = 5 ] || fail "lost waiting cases: $out"
  assert_contains "$out" 'owner=none' 'lost explicit absence of an owner'
  assert_contains "$out" 'Check parked evidence' 'lost requirement'
  assert_contains "$out" 'New evidence for live' 'lost condition'
  assert_contains "$out" 'review_at=' 'lost review time'
  for harness in codex claude; do
    out=$(primary "$harness" stop 2>&1) || fail "$harness repeated an unchanged review: $out"
  done
  snapshot | cmp -s - "$dir/before" || fail 'a wait changed task state or local work'
  worker_wait_linked_owner "$dir" "$state" || exit $?
  primary claude worker-preserve state left g --reason 'Pending' >/dev/null 2>&1 && fail 'a wait authorized completion'
  key=$(python3 -c 'import hashlib,sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest()[:16])' "$dir/data/board/draft")
  printf '{"app":"lavish-axi","state_dir":"%s/boards","listeners":[{"key":"%s"}]}\n' "$dir" "$key" > "$dir/health"
  assert_contains "$(review --blocking)" 'board' 'listener use did not reopen the board'
  sed -i.bak 's/elsewhere/another/' "$dir/foreground"
  assert_contains "$(review --blocking)" 'live' 'a different foreground directory did not reopen review'
  sed -i.bak 's/term-live/other-terminal/' "$dir/foreground"
  record_wait live next 3600 >/dev/null 2>&1 && fail 'a different terminal reused the launch'
  printf 'park_phase=parked\n' >> "$state/parked.parked"
  assert_not_contains "$(review)" 'Check parked evidence' 'a completed checkpoint retained its wait'
  printf 'park_phase=stopping\n' >> "$state/parked.parked"
  assert_contains "$(review --blocking)" 'parking is incomplete' 'a changed park did not surface'
  mv "$dir/data/parked/park-note.md" "$dir/note"
  record_wait parked next 3600 >/dev/null 2>&1 && fail 'a missing checkpoint could be deferred'
  printf '{}\n' > "$dir/data/left/acceptance.json"
  assert_contains "$(review --blocking)" 'left' 'changed acceptance did not reopen review'
  sed -i.bak 's/2099-04-01/2099-03-20/' "$dir/data/backlog.md"
  assert_contains "$(review --blocking)" 'right' 'a changed follow-up hold was ignored'
  record_wait right next 1 || fail 'an updated wait was refused'
  sleep 1
  assert_contains "$(review --blocking)" 'review due' 'the elapsed review deadline did not resurface'
  pass 'reviewed waits spare ordinary Stop while preserving acceptance, holds, checkpoints, live panes and boards'
)

test_preserved_worker_review() (
  local dir="$TMP_ROOT/review" state task tree now out rc pid harness
  make_primary_dir "$dir" >/dev/null
  cp -R "$ROOT/bin/." "$dir/bin/"
  state=$dir/state
  tree=$dir/slot/copy
  mkdir -p "$state/worker-inventory" "$dir/data/shared" "$tree" "$dir/boards" "$dir/config"
  fixture() {
    env FM_HOME="$dir" FM_ROOT_OVERRIDE="$dir" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config" \
      FM_BACKEND_HERDR_BIN="$dir/herdr" FM_BACKEND_HERDR_CLIENT_SESSION=lab LAVISH_AXI_STATE_DIR="$dir/boards" "$@"
  }
  cat > "$dir/herdr" <<'SH'
#!/usr/bin/env bash
[ "$1 $2" = "pane list" ] || exit 1
echo call >> "$FM_HOME/calls"
cat "$FM_HOME/panes"
SH
  chmod +x "$dir/herdr"
  printf '%s\n' '{"result":{"panes":[]}}' > "$dir/panes"
  now=$(date +%s)
  for task in shared unknown; do
    printf 'kind=ship\nbackend=herdr\nendpoint_task_id=%s\nwindow=lab:p-%s\nherdr_session=lab\nherdr_pane_id=p-%s\nspawn_gen=g1\n' \
      "$task" "$task" "$task" > "$state/$task.meta"
  done
  printf 'worktree=%s\n' "$tree" >> "$state/shared.meta"
  printf 'worktree=%s\n' "$tree" > "$state/peer.meta"
  printf 'task=shared\nhome=%s\n' "$dir" > "$dir/slot/.fm-slot-owner"
  printf 'keep edits\n' > "$tree/edit"
  printf 'still waiting\n' > "$dir/data/shared/handoff.md"
  printf 'paused: waiting\n' > "$state/shared.status"
  printf '%s\tg1\tlab:p-shared\tdead\tpaused\tterm-one\n' "$now" > "$state/worker-inventory/shared"
  printf '%s\tg1\t\tunknown\tpaused\t-\n' "$now" > "$state/worker-inventory/unknown"
  printf '# Backlog\n\n## In flight\n\n- [ ] shared - Keep (kind: ship) (hold: Review) (hold-kind: parked)\n\n## Queued\n\n## Done\n' > "$dir/data/backlog.md"
  ln -s "$BASH" "$dir/claude"
  ln -s "$BASH" "$dir/codex"
  sleep 90 &
  pid=$!
  trap 'kill "$pid" 2>/dev/null || :; wait "$pid" 2>/dev/null || :' EXIT
  record_watcher_lock "$dir" "$pid" "$(watcher_identity "$dir" "$pid")"
  touch "$state/.last-watcher-beat"
  review() { fixture python3 -B "$dir/bin/fm-overseer-observations.py" worker-review "$state" 900 "$@"; }
  primary() {
    # shellcheck disable=SC2016 # The fixture harness owns this lock.
    fixture "$dir/$1" -c '
      cd "$FM_HOME" || exit 1
      echo "$$" > state/.lock
      if [ "$2" = preserve ]; then
        python3 -B bin/fm-overseer-observations.py worker-preserve state "$3" "$4" --reason "Keep the checkout for review."
        exit $?
      fi
      case "$1" in
        claude) set -- bin/fm-turnend-guard.sh --claude ;;
        codex) set -- bin/fm-codex-stop-autoarm.sh --guard ;;
      esac
      echo "{\"hook_event_name\":\"Stop\",\"stop_hook_active\":false}" | bash "$@"
    ' _ "$@"
  }
  snapshot() {
    cksum "$state"/*.meta "$state/shared.status" "$dir/data/backlog.md" "$dir/data/shared/handoff.md" \
      "$tree/edit" "$dir/slot/.fm-slot-owner"
  }
  snapshot > "$dir/before"
  for harness in claude codex; do
    rc=0; out=$(primary "$harness" stop 2>&1) || rc=$?
    expect_code 2 "$rc" 'a fresh absence must reach the primary'
    assert_contains "$out" 'no matching park receipt' 'shared registration was not surfaced'
    assert_contains "$out" 'worktree identity is missing' 'unbound registration was not surfaced'
  done
  fixture python3 -B "$dir/bin/fm-overseer-observations.py" worker-preserve "$state" shared g1 --reason 'Keep' >/dev/null 2>&1 &&
    fail 'an unrelated session preserved a worker'
  [ ! -e "$state/worker-dispositions" ] || fail 'a refused request wrote a receipt'
  primary claude preserve shared g1 || fail 'could not preserve a verified absence on a shared checkout'
  primary codex preserve unknown g1 || fail 'could not preserve an absent pane missing checkout identity'
  : > "$dir/calls"
  out=$(review) || fail 'could not read the reviewed inventory'
  [ "$(grep -c 'preserved' <<< "$out")" = 2 ] || fail "lost preserved cases: $out"
  [ "$(wc -l < "$dir/calls")" -eq 1 ] || fail 'rechecked one session more than once'
  printf '%s\tg1\tlab:p-shared\tdead\tpaused\tterm-one\n' "$((now - 1))" > "$state/worker-inventory/shared"
  for harness in codex claude; do
    out=$(primary "$harness" stop 2>&1) || fail "$harness blocked a reviewed absence: $out"
  done
  snapshot | cmp -s - "$dir/before" || fail 'preservation touched a checkout, record, handoff or hold'
  [ ! -e "$state/shared.parked" ] && [ ! -e "$state/unknown.parked" ] || fail 'preservation manufactured a park'
  printf '%s\n' '{"result":{"panes":[{"pane_id":"p-shared"}]}}' > "$dir/panes"
  assert_contains "$(review --blocking)" 'shared' 'a live pane reused an absence'
  primary codex preserve shared g1 >/dev/null 2>&1 && fail 'preserved a live pane'
  printf '%s\n' '{"error":"offline"}' > "$dir/panes"
  assert_contains "$(review --blocking)" 'shared' 'an unavailable server proved absence'
  printf '%s\n' '{"result":{"panes":[]}}' > "$dir/panes"
  primary claude preserve shared g0 >/dev/null 2>&1 && fail 'stale generation authorized preservation'
  printf 'park_phase=stopping\n' > "$state/shared.parked"
  assert_contains "$(review --blocking)" 'parking is incomplete' 'preservation certified a partial park'
  primary claude preserve shared g1 >/dev/null 2>&1 && fail 'preserved an incomplete park'
  rm "$state/shared.parked"
  printf '%s\tg1\tlab:p-shared\tcwd-mismatch\tworking\t-\n' "$now" > "$state/worker-inventory/shared"
  assert_contains "$(review --blocking)" 'foreground directory differs' 'a live mismatch was hidden'
  printf '%s\tg1\tlab:p-shared\tdead\tpaused\tterm-one\n' "$now" > "$state/worker-inventory/shared"
  printf '{"sessions":{"review":{"file":"%s/data/shared/draft","status":"open"}}}\n' "$dir" > "$dir/boards/state.json"
  assert_contains "$(review --blocking)" 'shared' 'a new board did not reopen review'
  primary claude preserve shared g1 >/dev/null 2>&1 && fail 'preserved an open review board'
  rm "$dir/boards/state.json"
  printf "# Task\n## Captain's intent\nVerify the draft.\n\n## Captain's requirements\n1. Verify the draft.\n" > "$dir/data/shared/brief.md"
  assert_contains "$(review --blocking)" 'shared' 'a new requirement did not reopen review'
  primary claude preserve shared g1 >/dev/null 2>&1 && fail 'preserved missing acceptance'
  printf '%s\n' '{"requirements":[{"text":"Verify the draft.","status":"open","evidence":"Partial"}]}' > "$dir/data/shared/acceptance.json"
  primary codex preserve shared g1 >/dev/null 2>&1 && fail 'preserved unfinished acceptance'
  printf '%s\n' '{"requirements":[{"text":"Verify the draft.","status":"fulfilled","evidence":"Checked"}]}' > "$dir/data/shared/acceptance.json"
  primary claude preserve shared g1 || fail 'a completed requirement could not be verified'
  [ -z "$(review --blocking)" ] || fail 'the reviewed registration did not clear after acceptance'
  printf 'new status\n' >> "$state/shared.status"
  rc=0; out=$(primary claude stop 2>&1) || rc=$?
  expect_code 2 "$rc" 'changed status must reopen Stop'
  assert_contains "$out" 'shared' 'the changed worker was not rechecked'
  assert_not_contains "$out" 'unknown' 'an unrelated preserved worker was blocked again'
  cp "$state/worker-dispositions/unknown.json" "$dir/kept"
  printf 'bad\n' > "$state/worker-dispositions/unknown.json"
  assert_contains "$(review --blocking)" 'unknown' 'a malformed disposition hid a worker'
  mv "$dir/kept" "$state/worker-dispositions/unknown.json"
  sed -i.bak 's/g1/g2/' "$state/unknown.meta" "$state/worker-inventory/unknown"
  assert_contains "$(review --blocking)" 'unknown' 'a new launch reused a prior disposition'
  pass 'verified absent registrations remain visible without repeating Stop or granting endpoint control'
)

# One primary session sees each settled worker finding once per evidence,
# while explicit inspection keeps every finding and unsettled evidence keeps
# holding Stop. A terminal replaced behind a directory change is named.
test_stop_worker_review_once_per_evidence() (
  local dir="$TMP_ROOT/stop-notices" state task now pid label
  make_primary_dir "$dir" >/dev/null
  cp -R "$ROOT/bin/." "$dir/bin/"
  state=$dir/state
  mkdir -p "$state/worker-inventory" "$dir/config" "$dir/tools" "$dir/data" "$dir/boards"
  fixture() {
    # shellcheck disable=SC2031 # Each fixture has its own PATH in a separate subshell.
    env FM_HOME="$dir" FM_ROOT_OVERRIDE="$dir" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config" \
      FM_BACKEND_HERDR_BIN="$dir/tools/herdr" FM_BACKEND_HERDR_CLIENT_SESSION=lab LAVISH_AXI_STATE_DIR="$dir/boards" \
      PATH="$dir/tools:$PATH" "$@"
  }
  cat > "$dir/tools/herdr" <<'SH'
#!/usr/bin/env bash
printf '%s %s\n' "$1" "$2" >> "$FM_HOME/herdr-calls"
case "$1 $2" in
  "pane list") cat "$FM_HOME/panes" ;;
  "pane get")
    if [ -f "$FM_HOME/pane-$3" ]; then cat "$FM_HOME/pane-$3"
    else printf '%s\n' '{"error":{"code":"pane_not_found"}}'; exit 1; fi ;;
  *) exit 2 ;;
esac
SH
  chmod +x "$dir/tools/herdr"
  now=$(date +%s)
  for task in moved swapped gone; do
    mkdir -p "$dir/$task-copy"
    {
      printf 'backend=herdr\nkind=ship\nendpoint_task_id=%s\nspawn_gen=g\nwindow=lab:p-%s\nherdr_session=lab\nherdr_pane_id=p-%s\n' "$task" "$task" "$task"
      printf 'worktree=%s\nproject=project\nherdr_tab_id=tab\nherdr_workspace_id=workspace\n' "$dir/$task-copy"
    } > "$state/$task.meta"
  done
  printf 'uncommitted work\n' > "$dir/moved-copy/edit"
  sed 's/^spawn_gen=g$/spawn_gen=g2/' "$state/swapped.meta" > "$dir/swapped.relaunched-meta"
  pane() {  # <task> <terminal> <directory> <file>
    printf '{"result":{"pane":{"pane_id":"p-%s","terminal_id":"%s","foreground_cwd":"%s"}}}\n' "$1" "$2" "$3" > "$dir/$4"
  }
  # A tool shell moved the bound terminal elsewhere; the other terminal was replaced.
  pane moved term-a /elsewhere pane-p-moved
  pane moved term-a /elsewhere moved.away
  pane moved term-a "$dir/moved-copy" moved.home
  pane swapped term-c /elsewhere pane-p-swapped
  pane swapped term-d /elsewhere swapped.again
  pane swapped term-d "$dir/swapped-copy" swapped.home
  printf '%s\n' '{"result":{"panes":[{"pane_id":"p-moved"},{"pane_id":"p-swapped"}]}}' > "$dir/panes"
  printf '%s\tg\tlab:p-moved\tcwd-mismatch\tworking\tterm-a\n' "$now" > "$state/worker-inventory/moved"
  printf '%s\tg\tlab:p-swapped\tcwd-mismatch\tworking\tterm-b\tterm-c\n' "$now" > "$state/worker-inventory/swapped"
  printf '%s\tg\tlab:p-swapped\tcwd-mismatch\tworking\tterm-b\tterm-d\n' "$now" > "$dir/swapped.sample"
  printf '%s\tg2\tlab:p-swapped\tpresent\tworking\tterm-d\n' "$now" > "$dir/swapped.relaunched"
  printf '%s\tg\tlab:p-gone\tdead\tpaused\tterm-g\n' "$now" > "$state/worker-inventory/gone"
  cp "$state/worker-inventory/gone" "$dir/gone.fresh"
  printf '%s\tg\tlab:p-gone\tdead\tpaused\tterm-g\n' "$((now - 4000))" > "$dir/gone.expired"
  printf '# Backlog\n\n## In flight\n\n- [ ] moved - Build (kind: ship) (hold: Waiting)\n- [ ] swapped - Build (kind: ship) (hold: Waiting)\n- [ ] gone - Keep (kind: ship) (hold: Review) (hold-kind: parked)\n\n## Queued\n\n## Done\n' \
    > "$dir/data/backlog.md"
  ln -s "$BASH" "$dir/claude"
  sleep 300 &
  pid=$!
  trap 'kill "$pid" 2>/dev/null || :; wait "$pid" 2>/dev/null || :' EXIT
  record_watcher_lock "$dir" "$pid" "$(watcher_identity "$dir" "$pid")"
  touch "$state/.last-watcher-beat"
  cksum "$state/moved.meta" "$state/gone.meta" "$dir/moved-copy/edit" > "$dir/before"
  # Every step runs inside one primary process, so all Stops share its lock.
  session() {
    # shellcheck disable=SC2016 # The disposable harness owns the lock.
    fixture "$dir/claude" -c '
      cd "$FM_HOME" || exit 1
      echo "$$" > state/.lock
      for step in "$@"; do
        case "$step" in
          stop:*)
            rc=0
            echo "{\"hook_event_name\":\"Stop\",\"stop_hook_active\":false}" |
              bash bin/fm-turnend-guard.sh --claude > "stop-${step#stop:}" 2>&1 || rc=$?
            echo "$rc" > "rc-${step#stop:}" ;;
          *) eval "$step" || { echo "step failed: $step" >&2; exit 1; } ;;
        esac
      done
    ' _ "$@"
  }
  listed() { grep -q "^$1"$'\t' "$dir/$2"; }
  delivered() {  # <label> <rc> <tasks listed...>
    local label=$1 code=$2 task
    shift 2
    [ "$(cat "$dir/rc-$label")" = "$code" ] || fail "Stop $label exited $(cat "$dir/rc-$label"), not $code: $(cat "$dir/stop-$label")"
    for task in moved swapped gone; do
      case " $* " in
        *" $task "*) listed "$task" "stop-$label" || fail "Stop $label omitted $task: $(cat "$dir/stop-$label")" ;;
        *) ! listed "$task" "stop-$label" || fail "Stop $label repeated $task: $(cat "$dir/stop-$label")" ;;
      esac
    done
  }
  session stop:first stop:repeat \
    'python3 -B bin/fm-overseer-observations.py worker-review state 900 > inspect-all' \
    'python3 -B bin/fm-overseer-observations.py worker-review state 900 --blocking > inspect-blocking' \
    '! python3 -B bin/fm-overseer-observations.py worker-wait state swapped g --requirement r --owner none --condition c --review-in 60 2>/dev/null' \
    'cp swapped.again pane-p-swapped && cp swapped.sample state/worker-inventory/swapped' stop:replaced \
    'cp moved.home pane-p-moved' stop:returned \
    'python3 -B bin/fm-overseer-observations.py worker-review state 900 > inspect-returned' \
    'cp moved.away pane-p-moved' stop:left \
    'sed "s/ (hold-kind: parked)//" data/backlog.md > backlog.new && mv backlog.new data/backlog.md' stop:resumed stop:resumed-again \
    'cp gone.expired state/worker-inventory/gone' stop:expired stop:expired-again \
    'cp gone.fresh state/worker-inventory/gone' \
    'cp swapped.relaunched-meta state/swapped.meta && cp swapped.relaunched state/worker-inventory/swapped && cp swapped.home pane-p-swapped' \
    stop:relaunched \
    'mv state/.worker-review-stop-notices recorded && ln -s /dev/null state/.worker-review-stop-notices' stop:unrecorded stop:unrecorded-again \
    'rm state/.worker-review-stop-notices' || fail 'the primary session could not run its steps'
  delivered first 2 moved swapped
  grep "^swapped"$'\t' "$dir/stop-first" | grep -q 'terminal changed.*directory is outside' ||
    fail "a directory change hid the replaced terminal: $(cat "$dir/stop-first")"
  grep "^moved"$'\t' "$dir/stop-first" | grep -q 'foreground directory differs' ||
    fail "a tool-shell directory change lost its directory finding: $(cat "$dir/stop-first")"
  delivered repeat 0
  for label in inspect-all inspect-blocking; do
    for task in moved swapped gone; do
      listed "$task" "$label" || fail "explicit inspection $label omitted $task"
    done
  done
  delivered replaced 2 swapped
  delivered returned 0
  if listed moved inspect-returned || ! listed swapped inspect-returned || ! listed gone inspect-returned; then
    fail "a verified return was not reconciled from live evidence: $(cat "$dir/inspect-returned")"
  fi
  delivered left 2 moved
  # The missing receipt is visible on request and surfaces once on release.
  delivered resumed 2 gone
  delivered resumed-again 0
  delivered expired 2 gone
  delivered expired-again 2 gone
  assert_contains "$(cat "$dir/stop-expired-again")" 'observation expired' 'unsettled evidence stopped holding Stop'
  delivered relaunched 2 gone
  delivered unrecorded 2 moved gone
  delivered unrecorded-again 2 moved gone
  session stop:fresh || fail 'a new primary session could not stop'
  delivered fresh 2 moved gone
  if grep '^pane ' "$dir/herdr-calls" | grep -Ev '^pane (list|get)$' >/dev/null; then
    fail "a Stop review controlled a pane: $(cat "$dir/herdr-calls")"
  fi
  cksum "$state/moved.meta" "$state/gone.meta" "$dir/moved-copy/edit" | cmp -s - "$dir/before" ||
    fail 'a Stop review changed a registration or local work'
  [ ! -e "$state/gone.parked" ] && [ ! -e "$state/worker-dispositions" ] || fail 'a Stop review manufactured a park or review'
  pass 'Stop delivers each worker finding once per evidence, keeps unsettled evidence and explicit inspection, and never controls a pane'
)

test_primary_owned_work_continues_on_both_harnesses() (
  local dir="$TMP_ROOT/primary-backlog" harness output rc gaps now scoped
  make_primary_dir "$dir" >/dev/null
  cp -R "$ROOT/bin/." "$dir/bin/"
  mkdir -p "$dir/config" "$dir/data"
  printf 'backend = "markdown"\n[markdown]\npath = "data/backlog.md"\n' > "$dir/.tasks.toml"
  printf '# Backlog\n\n## In flight\n\n## Queued\n\n## Done\n' > "$dir/data/backlog.md"
  tasks-axi add review 'Review the installed result' --kind primary --file "$dir/data/backlog.md" >/dev/null || fail 'primary task setup'
  native_stop() {
    local harness=$1
    # shellcheck disable=SC2016 # Run below the fixture lock owner at the installed adapter entrypoint.
    FM_HOME="$dir" FM_ROOT_OVERRIDE="$dir" FM_STATE_OVERRIDE="$dir/state" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config" FM_DIAGNOSTICS=0 \
      "$dir/$harness" -c '
        printf "%s\n" "$$" > "$FM_STATE_OVERRIDE/.lock"
        cd "$FM_ROOT_OVERRIDE" || exit 1
        . bin/fm-watch.sh
        if [ "${2:-}" = observe ]; then
          plan=$(bash bin/fm-tasks-axi.sh work continuations) || exit 1
          fm_primary_backlog_tick "$plan" || exit 1
        fi
        case "$1" in
          claude) adapter=(bin/fm-turnend-guard.sh --claude) ;;
          codex) adapter=(bin/fm-codex-stop-autoarm.sh --guard) ;;
        esac
        printf "%s\n" "{\"hook_event_name\":\"Stop\",\"stop_hook_active\":${3:-false}}" | bash "${adapter[@]}"
      ' _ "$harness" "${2:-}" "${3:-false}"
  }
  inventory() {
    FM_HOME="$dir" FM_DATA_OVERRIDE="$dir/data" python3 -B "$dir/bin/fm-overseer-observations.py" worker-review "$dir/state" 900
  }
  for harness in codex claude; do
    ln -sf "$BASH" "$dir/$harness"
    rc=0
    output=$(native_stop "$harness" 2>&1) || rc=$?
    [ "$rc" = 2 ] || fail "$harness accepted a cold Stop without supervision: $output"
    assert_contains "$output" 'The watcher has no current continuation view' 'the producer must recover'
  done
  rc=0
  output=$(native_stop codex observe 2>&1) || rc=$?
  [ "$rc" = 2 ] && [ -s "$dir/state/.primary-backlog-next" ] || fail 'watcher failed to preserve the primary duty'
  mv "$dir/bin/fm-tasks-axi.sh" "$dir/bin/fm-tasks-axi.original"
  for harness in codex claude; do
    rc=0
    output=$(native_stop "$harness" 2>&1) || rc=$?
    [ "$rc" = 2 ] || fail "$harness lost the current primary duty: $output"
    assert_contains "$output" 'Primary-owned work remains eligible: review' "$harness used the published duty"
    output=$(native_stop "$harness" '' true 2>&1) || :
    assert_not_contains "$output" 'Primary-owned work remains eligible' "$harness repeated the first Stop"
  done
  [ "$(grep -Fc 'primary-work:continue:review' "$dir/state/.wake-queue")" = 1 ] ||
    fail 'the two adapters queued separate copies of the same duty'
  mv "$dir/bin/fm-tasks-axi.original" "$dir/bin/fm-tasks-axi.sh"
  printf '1\nPause this task\n' > "$dir/state/.pause-general"
  FM_HOME="$dir" FM_ROOT_OVERRIDE="$dir" FM_STATE_OVERRIDE="$dir/state" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config" \
    bash -c '. "$FM_ROOT_OVERRIDE/bin/fm-watch.sh"; fm_primary_backlog_tick "$(bash "$SCRIPT_DIR/fm-tasks-axi.sh" work continuations)"' || fail 'could not recheck the paused task'
  [ ! -e "$dir/state/.primary-backlog-next" ] || fail 'paused work kept the primary running'
  printf 'backend=herdr\nkind=ship\nwindow=lab:w1:p2\nspawn_gen=example\n' > "$dir/state/example.meta"
  gaps=$(inventory) || fail 'worker inventory read'
  assert_contains "$gaps" 'missing observation' 'unreviewed worker omitted'
  # A running worker pass samples a fresh launch itself; the turn is not held for it.
  touch "$dir/state/.watch-worker-inventory.cursor"
  gaps=$(FM_HOME="$dir" FM_DATA_OVERRIDE="$dir/data" python3 -B "$dir/bin/fm-overseer-observations.py" worker-review "$dir/state" 900 --defer-to-pass) ||
    fail 'deferred worker inventory read'
  assert_not_contains "$gaps" 'example' 'a fresh launch the running pass will sample held the turn'
  assert_contains "$(inventory)" 'missing observation' 'deferral changed the plain inventory'
  touch -t 202001010000 "$dir/state/example.meta"
  gaps=$(FM_HOME="$dir" FM_DATA_OVERRIDE="$dir/data" python3 -B "$dir/bin/fm-overseer-observations.py" worker-review "$dir/state" 900 --defer-to-pass) ||
    fail 'deferred worker inventory read'
  assert_contains "$gaps" 'missing observation' 'a launch the pass keeps skipping was deferred'
  touch "$dir/state/example.meta"
  touch -t 202001010000 "$dir/state/.watch-worker-inventory.cursor"
  gaps=$(FM_HOME="$dir" FM_DATA_OVERRIDE="$dir/data" python3 -B "$dir/bin/fm-overseer-observations.py" worker-review "$dir/state" 900 --defer-to-pass) ||
    fail 'deferred worker inventory read'
  assert_contains "$gaps" 'missing observation' 'a stalled pass was trusted to sample the launch'
  rm -f "$dir/state/.watch-worker-inventory.cursor"
  for harness in codex claude; do
    rc=0
    output=$(native_stop "$harness" 2>&1) || rc=$?
    [ "$rc" = 2 ] || fail "$harness stopped with an unreviewed worker: $output"
    assert_contains "$output" 'example' "$harness requires the missing worker observation"
  done
  mkdir -p "$dir/state/worker-inventory"
  now=$(date +%s)
  printf '%s\texample\tlab:w1:p2\tpresent\tworking\tterm-one\n' "$now" > "$dir/state/worker-inventory/example"
  [ -z "$(inventory)" ] || fail 'fresh pane observation was refused'
  printf '%s\texample\tlab:w1:p2\tpresent\tworking\tterm-one\n' "$((now - 1000))" > "$dir/state/worker-inventory/example"
  assert_contains "$(inventory)" 'observation expired' 'an old sample without a running worker pass'
  : > "$dir/state/.watch-worker-inventory.cursor"
  [ -z "$(inventory)" ] || fail 'a sample the advancing worker pass had not reached yet blocked the turn'
  printf '%s\texample\tlab:w1:p2\tpresent\tworking\tterm-one\n' "$((now - 2800))" > "$dir/state/worker-inventory/example"
  assert_contains "$(inventory)" 'observation expired' 'a sample the worker pass keeps skipping'
  rm -f -- "$dir/state/.watch-worker-inventory.cursor"
  printf '%s\texample\tlab:w1:p2\tpresent\tworking\tterm-one\n' "$now" > "$dir/state/worker-inventory/example"
  printf '# Backlog\n\n## In flight\n\n- [ ] example - Preserved worker (kind: ship) (hold: Waiting on input) (hold-kind: parked)\n\n## Queued\n\n## Done\n' \
    > "$dir/data/backlog.md"
  mkdir -p "$dir/fake-herdr"
  cat > "$dir/fake-herdr/herdr" <<'SH'
#!/usr/bin/env bash
printf '%s\n' call >> "$FM_PANE_CALLS"
cat "$FM_PANE_LIST"
SH
  chmod +x "$dir/fake-herdr/herdr"
  export FM_BACKEND_HERDR_BIN="$dir/fake-herdr/herdr" FM_BACKEND_HERDR_CLIENT_SESSION=lab
  export FM_PANE_CALLS="$dir/pane-calls" FM_PANE_LIST="$dir/pane-list"
  printf '%s\n' '{"result":{"panes":[{"pane_id":"w1:p2"}]}}' > "$FM_PANE_LIST"
  gaps=$(inventory)
  assert_contains "$gaps" 'still has a pane' 'parked disposition without a receipt hid a live endpoint'
  printf 'window=lab:w1:p2\nspawn_gen=example\npark_phase=parked\n' > "$dir/state/example.parked"
  gaps=$(inventory)
  assert_contains "$gaps" 'still has a pane' 'parking metadata hid a live endpoint'
  printf 'backend=herdr\nkind=ship\nwindow=lab:w1:p3\nspawn_gen=other\n' > "$dir/state/other.meta"
  printf 'window=lab:w1:p3\nspawn_gen=other\npark_phase=parked\n' > "$dir/state/other.parked"
  printf '%s\tother\tlab:w1:p3\tpresent\tworking\tterm-two\n' "$now" > "$dir/state/worker-inventory/other"
  : > "$FM_PANE_CALLS"
  gaps=$(inventory)
  [ "$(wc -l < "$FM_PANE_CALLS")" -eq 1 ] || fail 'parked workers in one session did not share a pane list'
  rm -f -- "$dir/state/other.meta" "$dir/state/other.parked" "$dir/state/worker-inventory/other"
  printf '%s\texample\tlab:w1:p2\tdead\tresolved\tterm-one\n' "$now" > "$dir/state/worker-inventory/example"
  gaps=$(inventory)
  assert_contains "$gaps" 'lacks preservation evidence' 'absence with no preserved work passed the census'
  mkdir -p "$dir/data/example"
  printf 'Resume from the preserved copy.\n' > "$dir/data/example/park-note.md"
  [ -z "$(inventory)" ] || fail 'confirmed parked worker not recognized'
  # The writer saves the stopping checkpoint and appends the completed
  # phase. A legacy receipt with one phase was checked above.
  printf 'window=lab:w1:p2\nspawn_gen=example\npark_phase=stopping\npark_wait=paused\n' > "$dir/state/example.parked"
  assert_contains "$(inventory)" 'park' 'an unfinished checkpoint passed the inventory'
  printf 'park_phase=parked\n' >> "$dir/state/example.parked"
  [ -z "$(inventory)" ] || fail "the writer's completed park journal was refused: $(inventory)"
  cp "$dir/state/example.parked" "$dir/complete-park"
  printf 'spawn_gen=other\n' >> "$dir/state/example.parked"
  assert_contains "$(inventory)" 'ambiguous park receipt' 'duplicate launch identity passed the inventory'
  cp "$dir/complete-park" "$dir/state/example.parked"
  printf 'park_phase=stopping\n' >> "$dir/state/example.parked"
  assert_contains "$(inventory)" 'park' 'a restarted checkpoint was treated as complete'
  mv "$dir/complete-park" "$dir/state/example.parked"
  printf '%s\texample\tlab:w1:p2\tpresent\tworking\tterm-one\n' "$now" > "$dir/state/worker-inventory/example"
  printf '%s\n' '{"result":{"panes":[]}}' > "$FM_PANE_LIST"
  [ -z "$(inventory)" ] || fail 'stale present observation blocked an absent parked pane'
  printf '%s\n' '{"error":"unavailable"}' > "$FM_PANE_LIST"
  assert_contains "$(inventory)" 'current pane state unavailable' 'unreadable live inventory was accepted'
  printf '%s\n' '{"result":{"panes":[{"pane_id":"w1:p2"}]}}' > "$FM_PANE_LIST"
  printf '%s\texample\tlab:w1:p2\tdead\tresolved\tterm-one\n' "$now" > "$dir/state/worker-inventory/example"
  printf '%s\texample\tlab:w1:p2\tdead\tresolved\t-\n' "$now" > "$dir/state/worker-inventory/example"
  gaps=$(inventory)
  assert_contains "$gaps" 'no verified terminal' 'absence with no terminal identity passed the census'
  # A park with no terminal identity is proven by its own process scope instead:
  # accepted once no process carries it, refused while one still does.
  printf 'process_scope=%s/example:example\n' "$(cd "$dir/state" && pwd -P)" >> "$dir/state/example.meta"
  [ -z "$(inventory)" ] || fail 'a parked worker with no process left was refused for its missing terminal'
  # A returned checkout can leave an empty sample endpoint. Bind a parked
  # launch to its own registration and an independent, current pane list.
  cp "$dir/state/example.meta" "$dir/saved-meta"
  cp "$dir/state/worker-inventory/example" "$dir/saved-sample"
  printf 'endpoint_task_id=example\nherdr_session=lab\nherdr_pane_id=w1:p2\nworktree=\n' >> "$dir/state/example.meta"
  printf '%s\texample\t\tunknown\tresolved\t-\n' "$now" > "$dir/state/worker-inventory/example"
  assert_contains "$(inventory)" 'still has a pane' 'an unbound observation hid a live pane'
  printf '%s\n' '{"result":{"panes":[]}}' > "$FM_PANE_LIST"
  [ -z "$(inventory)" ] && [ -z "$(inventory)" ] || fail 'a verified park with a returned checkout blocked repeated Stops'
  printf '%s\n' '{"error":{"code":"unavailable"}}' > "$FM_PANE_LIST"
  assert_contains "$(inventory)" 'current pane state unavailable' 'a failed pane lookup proved an empty endpoint'
  printf '%s\n' '{"result":{"panes":[]}}' > "$FM_PANE_LIST"
  mv "$dir/data/example/park-note.md" "$dir/note"
  assert_contains "$(inventory)" 'lacks preservation evidence' 'a missing park note was accepted'
  mv "$dir/note" "$dir/data/example/park-note.md"
  mv "$dir/state/example.parked" "$dir/park"
  assert_contains "$(inventory)" 'worktree identity is missing' 'empty worktree went unreported'
  printf 'window=lab:w1:p2\nspawn_gen=other\npark_phase=parked\n' > "$dir/state/example.parked"
  assert_contains "$(inventory)" 'park receipt' 'a prior launch proved the current park'
  mv "$dir/park" "$dir/state/example.parked"
  printf 'process_scope=foreign\n' >> "$dir/state/example.meta"
  assert_contains "$(inventory)" 'ambiguous' 'a repeated scope claimed a verified absence'
  mv "$dir/saved-meta" "$dir/state/example.meta"
  mv "$dir/saved-sample" "$dir/state/worker-inventory/example"
  FM_WORKER_PROCESS_SCOPE="$(cd "$dir/state" && pwd -P)/example:example" sleep 30 &
  scoped=$!
  gaps=$(inventory)
  kill "$scoped" 2>/dev/null; wait "$scoped" 2>/dev/null || :
  assert_contains "$gaps" 'no verified terminal' 'a parked worker with a live scoped process passed without a terminal'
  sed -i.bak '/^process_scope=/d' "$dir/state/example.meta" && rm -f "$dir/state/example.meta.bak"
  printf 'process_scope=%s/other:example\n' "$(cd "$dir/state" && pwd -P)" >> "$dir/state/example.meta"
  gaps=$(inventory)
  assert_contains "$gaps" 'no verified terminal' 'a scope naming another task proved the park'
  sed -i.bak '/^process_scope=/d' "$dir/state/example.meta" && rm -f "$dir/state/example.meta.bak"
  # The watcher samples a recorded pane's absence even after the worker's
  # worktree was returned: only a present pane needs one to compare. The real
  # watcher and adapter run; only Herdr's answer is stubbed.
  printf 'worktree=%s\n' "$dir/returned-worktree" >> "$dir/state/example.meta"
  # shellcheck disable=SC2030,SC2031,SC2034,SC2329 # Its own subshell; the watcher calls the stubs.
  output=$(
    export FM_HOME="$dir" FM_ROOT_OVERRIDE="$dir" FM_STATE_OVERRIDE="$dir/state" FM_DATA_OVERRIDE="$dir/data" \
      FM_CONFIG_OVERRIDE="$dir/config" FM_DIAGNOSTICS=0
    # shellcheck source=/dev/null
    . "$dir/bin/fm-watch.sh"
    fm_backend_source herdr || exit 1
    fm_backend_source() { return 0; }
    fm_backend_validate_task_endpoint() { FM_BACKEND_VALIDATED_TARGET=lab:w1:p2; }
    fm_backend_herdr_server_running_state() { echo running; }
    fm_backend_herdr_cli() { printf '%s\n' '{"error":{"code":"pane_not_found"}}'; return 1; }
    worker_completion_owner_current() { return 0; }
    worker_review_herdr_pane example "$dir/state/example.meta" example resolved || exit 1
    cut -f4 "$dir/state/worker-inventory/example"
    # A present pane cannot be vouched for without the worktree, even one that
    # reports no directory of its own. A parked pane this generation already
    # saw gone is carried forward without asking Herdr, so drop that sample.
    rm -f -- "$dir/state/worker-inventory/example"
    fm_backend_herdr_cli() { printf '%s\n' '{"result":{"pane":{"pane_id":"w1:p2","foreground_cwd":"","terminal_id":"term-x"}}}'; }
    worker_review_herdr_pane example "$dir/state/example.meta" example resolved || exit 1
    cut -f4 "$dir/state/worker-inventory/example"
  )
  [ "$output" = "dead"$'\n'"unknown" ] || fail "a returned worktree hid the pane's absence or vouched for a present pane: $output"
  mkdir -p "$dir/returned-worktree"
  # shellcheck disable=SC2030,SC2031,SC2034,SC2329 # Sourced watcher calls these adapters.
  (
    export FM_HOME="$dir" FM_ROOT_OVERRIDE="$dir" FM_STATE_OVERRIDE="$dir/state" FM_DATA_OVERRIDE="$dir/data" \
      FM_CONFIG_OVERRIDE="$dir/config" FM_DIAGNOSTICS=0
    # shellcheck source=/dev/null
    . "$dir/bin/fm-watch.sh"
    fm_backend_source herdr || exit 1
    fm_backend_source() { return 0; }
    fm_backend_validate_task_endpoint() { FM_BACKEND_VALIDATED_TARGET=lab:w1:p2; }
    fm_backend_herdr_server_running_state() { echo running; }
    fm_backend_herdr_cli() { printf '%s\n' '{"result":{"pane":{"pane_id":"w1:p2","foreground_cwd":"/different","terminal_id":"term-x"}}}'; }
    worker_completion_owner_current() { return 0; }
    worker_review_herdr_pane example "$dir/state/example.meta" example resolved
  ) || fail 'directory mismatch could not be sampled'
  assert_contains "$(inventory)" 'foreground directory differs' 'a wrong foreground directory became a generic backend error'
  [ "$(cut -f6 "$dir/state/worker-inventory/example")" = - ] || fail 'directory mismatch vouched for a terminal'
  [ "$(cut -f7 "$dir/state/worker-inventory/example")" = term-x ] || fail 'directory mismatch lost the independently observed terminal'
  sed -i.bak '/^worktree=/d' "$dir/state/example.meta" && rm -f "$dir/state/example.meta.bak"
  printf '%s\texample\tlab:w1:p2\tdead\tresolved\tterm-one\n' "$now" > "$dir/state/worker-inventory/example"
  printf '# Backlog\n\n## In flight\n\n- [ ] parent-review - Primary action (kind: primary) (hold: Waiting) (hold-kind: parked)\n\n## Queued\n\n## Done\n' \
    > "$dir/data/backlog.md"
  [ -z "$(inventory)" ] || fail 'a primary-only row was mistaken for a worker'
  printf '%s\told\tlab:w1:p2\tdead\tresolved\n' "$now" > "$dir/state/worker-inventory/example"
  gaps=$(inventory)
  assert_contains "$gaps" 'launch changed' 'stale generation accepted'
  printf '%s\texample\tlab:w1:p2\treused\tworking\tterm-one\n' "$now" > "$dir/state/worker-inventory/example"
  gaps=$(inventory)
  assert_contains "$gaps" 'pane terminal changed' 'a reused panel passed the census'
  printf 'endpoint_task_id=someone-else\n' >> "$dir/state/example.meta"
  gaps=$(inventory)
  assert_contains "$gaps" 'different task' 'a foreign binding passed the census'
  printf 'backend=herdr\nkind=ship\nwindow=lab:w1:p2\n' > "$dir/state/example.meta"
  printf '%s\t\tlab:w1:p2\tpresent\tworking\n' "$now" > "$dir/state/worker-inventory/example"
  gaps=$(inventory)
  assert_contains "$gaps" 'missing launch generation' 'empty generations verified a worker'
  pass 'normal Stop revalidates primary duties on Codex and Claude and clears a held duty'
)

# Free lanes with unbriefed queued work hold the primary's Stop once the
# watcher's duty has stood its grace, and hand off at the continuation limit.
test_free_lanes_without_briefs_hold_the_primary_stop() (
  local dir out rc now
  dir=$(mktemp -d "${TMPDIR:-/tmp}/fm-ready-stop.XXXXXX")
  mkdir -p "$dir/state" "$dir/config"
  stop() {  # <continued>
    # shellcheck disable=SC2016 # Expanded by the inner shell.
    FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" FM_CONFIG_OVERRIDE="$dir/config" FM_DIAGNOSTICS=0 bash -c '
      . "$1/bin/fm-watch.sh"
      fm_primary_backlog_stop "$2"
    ' _ "$ROOT" "$1" 2>&1
  }
  rc=0; out=$(stop 0) || rc=$?
  [ "$rc" = 0 ] && [ -z "$out" ] || fail "Stop held with no ready-dispatch duty: rc=$rc $out"
  now=$(date +%s)
  printf '%s\n%s\nfree-lanes\n' "$((now - 120))" "$((now - 120))" > "$dir/state/.obligation-ready-dispatch"
  rc=0; out=$(stop 0) || rc=$?
  [ "$rc" = 0 ] || fail "a fresh ready-dispatch duty held Stop before its grace: $out"
  printf '%s\n%s\nfree-lanes\n' "$((now - 900))" "$((now - 900))" > "$dir/state/.obligation-ready-dispatch"
  rc=0; out=$(stop 0) || rc=$?
  [ "$rc" = 2 ] || fail "lanes left free for 15 min did not hold Stop: rc=$rc $out"
  assert_contains "$out" 'Lanes are free and queued work has waited 15 min for a brief' 'Stop reason names the wait'
  rc=0; out=$(stop 1) || rc=$?
  [ "$rc" = 0 ] || fail "the continuation limit held Stop again: $out"
  grep -Fq 'primary-work:continue:ready-dispatch' "$dir/state/.wake-queue" \
    || fail 'the ready-dispatch duty was lost at the continuation limit'
  # The overdue brief outranks the primary's own eligible work, which still
  # holds Stop by itself once the lanes are briefed.
  own_stop() {
    # shellcheck disable=SC2016 # Expanded by the inner shell.
    FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" FM_CONFIG_OVERRIDE="$dir/config" FM_DIAGNOSTICS=0 bash -c '
      . "$1/bin/fm-watch.sh"
      fm_primary_continuations_read() { FM_PRIMARY_CONTINUATION=own-task; }
      fm_primary_backlog_stop 0
    ' _ "$ROOT" 2>&1
  }
  printf '%s\n' own-task > "$dir/state/.primary-backlog-next"
  rc=0; out=$(own_stop) || rc=$?
  [ "$rc" = 2 ] || fail "an overdue brief beside the primary's own work did not hold Stop: rc=$rc $out"
  assert_contains "$out" 'Lanes are free and queued work has waited 15 min for a brief' 'the overdue brief comes first'
  rm -f -- "$dir/state/.obligation-ready-dispatch"
  rc=0; out=$(own_stop) || rc=$?
  [ "$rc" = 2 ] || fail "the primary's own work stopped holding Stop: rc=$rc $out"
  assert_contains "$out" 'Primary-owned work remains eligible: own-task' 'own work holds Stop once lanes are briefed'
  rm -rf "$dir"
  pass 'free lanes with unbriefed queued work hold the primary Stop past its grace, ahead of its own work'
)

# Many old tasks due for plan review go to one batch scout, not to the
# primary one at a time; a few stay with the primary.
test_many_plan_reviews_are_delegated_to_one_scout() (
  local dir="$TMP_ROOT/plan-review-batch" many few
  make_primary_dir "$dir" >/dev/null
  cp -R "$ROOT/bin/." "$dir/bin/"
  mkdir -p "$dir/config" "$dir/data"
  many='{"alignment_review":{"a":{"review_due":true},"b":{"review_due":true},"c":{"review_due":true},"d":{"review_due":true},"e":{"review_due":false}}}'
  few='{"alignment_review":{"a":{"review_due":true},"b":{"review_due":true}}}'
  tick() {
    FM_HOME="$dir" FM_ROOT_OVERRIDE="$dir" FM_STATE_OVERRIDE="$dir/state" FM_DATA_OVERRIDE="$dir/data" \
      FM_CONFIG_OVERRIDE="$dir/config" FM_DIAGNOSTICS=0 \
      bash -c '. "$FM_ROOT_OVERRIDE/bin/fm-watch.sh"; fm_primary_plan_review_tick "$1"' _ "$1"
  }
  # An obligation surfaces its reason at its deadline: seed one already due.
  due() { local old=$(( $(date +%s) - 1000 )); printf '%s\n%s\n%s\n%s\n' "$old" "$old" "$1" "$((old + 1))" > "$dir/state/.obligation-plan-alignment"; }
  rm -f "$dir/state/.obligation-plan-alignment"
  tick "$many" 2> "$dir/tick.err" || fail 'review tick that opens the obligation'
  [ ! -s "$dir/tick.err" ] || fail "opening the obligation wrote to stderr: $(cat "$dir/tick.err")"
  due due-reviews
  tick "$many" 2> "$dir/tick.err" || fail 'review tick with four due tasks'
  [ ! -s "$dir/tick.err" ] || fail "the review tick wrote to stderr: $(cat "$dir/tick.err")"
  [ "$(sed -n 3p "$dir/state/.obligation-plan-alignment")" = due-reviews ] ||
    fail "the obligation changed its identity: $(cat "$dir/state/.obligation-plan-alignment")"
  # The per-task obligation sweep keeps it: no task record matches its key.
  # shellcheck disable=SC2016 # the child shell expands FM_ROOT_OVERRIDE.
  FM_HOME="$dir" FM_ROOT_OVERRIDE="$dir" FM_STATE_OVERRIDE="$dir/state" FM_DATA_OVERRIDE="$dir/data" \
    FM_CONFIG_OVERRIDE="$dir/config" FM_DIAGNOSTICS=0 \
    bash -c '. "$FM_ROOT_OVERRIDE/bin/fm-watch.sh"; obligation_status_tick' >/dev/null 2>&1 || :
  [ -f "$dir/state/.obligation-plan-alignment" ] || fail 'the per-task obligation sweep deleted the plan alignment obligation'
  # With no live primary the watcher absorbs the wake into its triage log.
  notices() { cat "$dir/state/.wake-queue" "$dir/state/.watch-triage.log" 2>/dev/null; }
  notices | grep -F '4 tasks older than seven days' | grep -F 'dispatch one scout' | grep -F 'need no captain or parent authorization' >/dev/null ||
    fail "four due reviews were not delegated to one scout: $(notices)"
  # Reviewing a task shrinks the list but keeps the opened deadline.
  rm -f "$dir/state/.wake-queue" "$dir/state/.watch-triage.log"
  due due-reviews
  opened=$(sed -n 1p "$dir/state/.obligation-plan-alignment")
  tick '{"alignment_review":{"a":{"review_due":true},"b":{"review_due":true},"c":{"review_due":true}}}' || fail 'review tick after one review'
  [ "$(sed -n 1p "$dir/state/.obligation-plan-alignment")" = "$opened" ] || fail 'one review restarted the obligation deadline'
  notices | grep -F '3 tasks older than seven days' >/dev/null || fail "the shrunken list did not remind the primary: $(notices)"
  # A newly due task keeps the deadline too.
  tick '{"alignment_review":{"a":{"review_due":true},"z":{"review_due":true}}}' || fail 'review tick with a new task'
  [ "$(sed -n 1p "$dir/state/.obligation-plan-alignment")" = "$opened" ] || fail 'a newly due task restarted the deadline'
  rm -f "$dir/state/.obligation-plan-alignment" "$dir/state/.wake-queue" "$dir/state/.watch-triage.log"
  due due-reviews
  tick "$few" || fail 'review tick with two due tasks'
  notices | grep -F '2 tasks older than seven days' >/dev/null || fail 'two due reviews were not announced'
  ! notices | grep -F 'dispatch one scout' >/dev/null || fail 'two due reviews were sent to a scout'
  rm -rf "$dir"
  pass 'more than three plan reviews go to one batch scout; a few stay with the primary'
)

# An undated external hold lasts one review window from when the watcher first
# saw it, even if its reason is rewritten: the watcher then dates it today and
# the task is ready again. A dated, linked, captain-held or blocked row, and a
# started task whose worker is still live, are left alone; a reason that names
# the captain goes to the primary instead.
test_unchecked_external_holds_reach_the_primary() (
  local dir="$TMP_ROOT/hold-review" seen now identity ready
  make_primary_dir "$dir" >/dev/null
  cp -R "$ROOT/bin/." "$dir/bin/"
  mkdir -p "$dir/config" "$dir/data"
  printf 'backend = "markdown"\n[markdown]\npath = "data/backlog.md"\n' > "$dir/.tasks.toml"
  printf '# Backlog\n\n## In flight\n\n## Queued\n\n## Done\n' > "$dir/data/backlog.md"
  b=$dir/data/backlog.md
  for id in open dated linked captain behind first deferred; do
    tasks-axi add "$id" "Check $id, after the release" --kind ship --file "$b" >/dev/null || fail "add $id"
  done
  for id in parked gone live; do
    tasks-axi add "$id" "Check $id, after the review" --kind ship --start --file "$b" >/dev/null || fail "add $id"
    tasks-axi hold "$id" --kind external --reason 'Wait for the review' --file "$b" >/dev/null || fail "hold $id"
  done
  printf 'window=w:1\n' > "$dir/state/parked.meta"
  printf 'window=w:1\npark_phase=stopping\npark_phase=parked\n' > "$dir/state/parked.parked"
  printf 'window=w:2\n' > "$dir/state/live.meta"
  tasks-axi block behind --by first --file "$b" >/dev/null || fail 'block'
  tasks-axi hold open --kind external --reason 'Wait for the release, then measure an hour' --file "$b" >/dev/null || fail 'hold open'
  tasks-axi hold dated --kind external --reason 'Wait for the release' --until 2999-01-01 --file "$b" >/dev/null || fail 'hold dated'
  tasks-axi hold linked --kind external --reason 'Wait for the linked check' --file "$b" >/dev/null || fail 'hold linked'
  tasks-axi hold captain --kind captain --reason 'Captain decides' --file "$b" >/dev/null || fail 'hold captain'
  tasks-axi hold behind --kind external --reason 'Wait for first' --file "$b" >/dev/null || fail 'hold behind'
  tasks-axi hold deferred --kind external --reason 'Later, until the captain orders it' --file "$b" >/dev/null || fail 'hold deferred'
  printf '%s\n' '{"primary_waits": {"linked": {"hold": {"kind": "external", "reason": "Wait for the linked check"}, "action": "primary-wait-x"}}}' \
    > "$dir/data/work-structure.json"
  tick() {
    # shellcheck disable=SC2016 # the child shell expands FM_ROOT_OVERRIDE.
    FM_HOME="$dir" FM_ROOT_OVERRIDE="$dir" FM_STATE_OVERRIDE="$dir/state" FM_DATA_OVERRIDE="$dir/data" \
      FM_CONFIG_OVERRIDE="$dir/config" FM_DIAGNOSTICS=0 "$@" \
      bash -c '. "$FM_ROOT_OVERRIDE/bin/fm-watch.sh"; fm_primary_hold_review_tick'
  }
  # Released rows carry today's date, a gate already lifted.
  released() {
    local id today
    today=$(date +%Y-%m-%d)
    for id in behind deferred gone live open parked; do
      tasks-axi show "$id" --file "$b" | grep -Eq "hold_until: \"?$today" && printf '%s ' "$id"
    done
    return 0
  }
  seen=$dir/state/.hold-review
  tick env || fail 'first review'
  [ "$(cut -f1,4 "$seen" | tail -n +2 | sort | tr '\t\n' ': ')" = 'behind:1 deferred:0 gone:0 open:0 parked:0 ' ] ||
    fail "the review kept the wrong holds: $(cat "$seen")"
  [ -z "$(released)" ] || fail "a hold first seen now was already released: $(released)"
  # Rewriting a reason does not restart its clock.
  tasks-axi hold open --kind external --reason 'Release seen at 10:00; measure until 11:00' --file "$b" >/dev/null || fail 'rewrite'
  tick env FM_HOLD_REVIEW_POLL_SECS=0 || fail 'review after the rewrite'
  # An hour later, without a relisting, the unchanged and rewritten holds are due.
  now=$(date +%s)
  awk -F '\t' -v OFS='\t' -v old=$((now - 3700)) 'NR > 1 { $3 = old } { print }' "$seen" > "$seen.new" && mv "$seen.new" "$seen"
  tick env FM_HOLD_RELEASE_BATCH=2 || fail 'first due review'
  [ "$(released | wc -w | tr -d ' ')" = 2 ] || fail "the first pass did not release exactly two holds: $(released)"
  tick env || fail 'second due review'
  [ "$(released)" = 'gone open parked ' ] || fail "the due holds were not all released: $(released)"
  tasks-axi ready --file "$b" | grep -q '^  open,' || fail 'the released queued task is not ready'
  tasks-axi show open --file "$b" | grep -F 'Release seen at 10:00; measure until 11:00' >/dev/null ||
    fail 'the released hold lost the reason its worker should check'
  identity=$(sed -n 3p "$dir/state/.obligation-hold-review" 2>/dev/null)
  [ "$identity" = ' deferred' ] || fail "the primary got '$identity', not the hold naming the captain"
  tick env FM_HOLD_REVIEW_POLL_SECS=0 || fail 'review after the release'
  [ "$(tail -n +2 "$seen" | cut -f1 | LC_ALL=C sort | tr '\n' ' ')" = 'behind deferred ' ] ||
    fail "released holds stayed under review: $(cat "$seen")"
  rm -rf "$dir"
  pass 'undated external holds are released an hour after they are first seen'
)

if [ "${FM_TEST_ONLY:-}" = test_worker_review_waits ]; then
  test_worker_review_waits
  exit $?
fi
if [ "${FM_TEST_ONLY:-}" = test_preserved_worker_review ]; then
  test_preserved_worker_review
  exit $?
fi
if [ "${FM_TEST_ONLY:-}" = test_stop_worker_review_once_per_evidence ]; then
  test_stop_worker_review_once_per_evidence
  exit $?
fi
if [ "${FM_TEST_ONLY:-}" = test_unchecked_external_holds_reach_the_primary ]; then
  test_unchecked_external_holds_reach_the_primary
  exit $?
fi
if [ "${FM_TEST_ONLY:-}" = test_many_plan_reviews_are_delegated_to_one_scout ]; then
  test_many_plan_reviews_are_delegated_to_one_scout
  exit $?
fi
if [ "${FM_TEST_ONLY:-}" = test_shared_automatic_continuations ] || [ "${FM_TEST_CONTINUATION_POLL_ONLY:-0}" = 1 ]; then
  test_shared_automatic_continuations
  exit $?
fi
if [ "${FM_TEST_ONLY:-}" = test_hook_runs_fast ]; then
  test_hook_runs_fast
  exit $?
fi
if [ "${FM_TEST_PRIMARY_BACKLOG_ONLY:-0}" = 1 ] || [ "${FM_TEST_ONLY:-}" = test_primary_owned_work_continues_on_both_harnesses ]; then
  test_primary_owned_work_continues_on_both_harnesses
  exit $?
fi
case "${FM_TEST_POST_INSTALL_STOP_ONLY:-0}" in
  publication-cut|overlapping-installs) test_post_install_stop_continues_once "$FM_TEST_POST_INSTALL_STOP_ONLY"; exit $? ;;
  1)
    test_post_install_stop_continues_once publication-cut || exit $?
    test_post_install_stop_continues_once overlapping-installs
    exit $? ;;
esac
test_post_install_stop_continues_once publication-cut || exit $?
test_post_install_stop_continues_once overlapping-installs || exit $?
test_worker_review_waits || exit $?
test_preserved_worker_review || exit $?
test_stop_worker_review_once_per_evidence || exit $?
test_primary_owned_work_continues_on_both_harnesses || exit $?
test_unchecked_external_holds_reach_the_primary || exit $?
test_many_plan_reviews_are_delegated_to_one_scout || exit $?
test_free_lanes_without_briefs_hold_the_primary_stop || exit $?
test_predicate_healthy_no_inflight
test_predicate_unhealthy_no_beacon
test_predicate_uses_one_fleet_query || exit $?
test_predicate_unhealthy_stale_beacon
test_predicate_healthy_fresh_beacon
test_predicate_queue_pending_flag
test_predicate_x_mode_needs_supervision
test_predicate_source_needs_supervision
test_predicate_registered_check_needs_supervision
test_predicate_registered_check_survives_rebinding_drift
test_predicate_unregistered_check_needs_nothing
test_predicate_task_pr_poll_is_not_a_custom_check
test_predicate_relay_shim_is_not_a_custom_check
test_hook_silent_when_no_work_in_flight
test_hook_blocks_when_fresh_beacon_has_no_live_lock
test_hook_blocks_source_only_home
test_hook_blocks_when_dead_lock_has_fresh_beacon
test_hook_silent_with_live_lock_and_fresh_beacon
test_hook_non_claude_health_ignores_claude_budget_contention
test_hook_blocks_with_live_lock_and_stale_beacon
test_hook_blocks_when_unhealthy_in_primary
test_hook_blocks_from_fm_home_state
test_hook_x_mode_reason_sources_cadence
test_hook_x_mode_only_blocks_in_default_mode
test_hook_registered_check_only_blocks_with_check_banner
test_hook_ignores_repo_state_when_fm_home_set
test_hook_uses_state_override
test_hook_loop_guard_allows_retry
test_hook_blocks_in_secondmate_own_home
test_hook_silent_in_idle_secondmate_home
test_hook_secondmate_loop_guard_allows_retry
test_hook_secondmate_reinvoke_recovery_loop
test_hook_silent_in_secondmate_child_worktree
test_hook_blocks_in_treehouse_leased_secondmate_home
test_hook_exempts_linked_worktree_with_stray_marker
test_hook_exempts_linked_worktree_with_non_ascii_marker
test_hook_silent_in_crewmate_worktree
test_hook_silent_without_jq
test_hook_silent_without_stdin
test_hook_runs_fast
test_codex_hook_uses_process_pwd_when_payload_cwd_is_outside_root
test_codex_hook_ignores_nested_git_root_guard
test_hook_claude_mode_reblocks_stop_hook_active_when_unhealthy
test_hook_claude_mode_reblocks_x_mode_without_tasks
test_hook_claude_mode_allows_when_autoarm_owner_alive
test_hook_claude_mode_repeated_failed_to_arming_interleavings_reach_fail_open
test_hook_claude_mode_terminal_boundary_excludes_starting_owner
test_hook_claude_mode_allows_on_fresh_rewake_epoch
test_hook_claude_mode_blocks_on_abandoned_autoarm_claim
test_hook_claude_mode_blocks_on_pid_reused_arming_claim
test_hook_claude_mode_blocks_on_stuck_arming_claim
test_hook_claude_mode_allows_on_open_generation_claim
test_hook_claude_mode_blocks_on_stuck_generation_claim
test_hook_claude_mode_terminal_fail_open_clears_abandoned_claim
test_hook_claude_mode_preserves_fresh_failed_progression
test_hook_claude_mode_integrated_monotonic_fail_open
test_hook_claude_mode_frozen_epoch_reaches_bounded_fail_open
test_hook_claude_mode_frozen_epoch_without_verified_failure_spends_budget_and_keeps_blocking
test_hook_claude_mode_recovery_contention_is_not_ordinary_allow
test_hook_claude_mode_concurrent_recovery_resets_are_idempotent
test_hook_claude_mode_stale_rewake_epoch_blocks
test_hook_claude_mode_budget_without_verified_failure_keeps_blocking
test_hook_claude_mode_verified_failure_alarm_is_loud_and_once
test_hook_claude_mode_fail_open_requires_notice_and_failure_epoch
test_hook_claude_mode_away_mode_never_uses_stop_autoarm_fail_open
test_hook_claude_mode_allow_resets_budget
test_hook_claude_mode_waits_for_late_claim
test_hook_claude_mode_default_wait_blocks_absent_autoarm
test_hook_claude_mode_secondmate_reblocks_like_primary
test_hook_away_daemon_allows_between_watcher_cycles
test_hook_away_daemon_allows_over_dead_watcher_lock
test_hook_away_mode_blocks_without_any_supervisor
test_hook_away_mode_blocks_on_dead_daemon
test_hook_away_mode_blocks_on_pid_reused_daemon
test_hook_away_mode_blocks_on_stale_beacon
test_hook_daemon_lock_is_ignored_without_away_mode
test_hook_away_daemon_allows_beacon_within_poll_derived_grace
test_hook_away_daemon_blocks_dead_daemon_despite_poll_derived_grace
test_hook_away_daemon_blocks_beacon_older_than_poll_derived_grace
test_hook_no_afk_ignores_poll_derived_grace
