#!/usr/bin/env bash
# A handling successor keeps supervising instead of going blind.
set -u

# shellcheck source=tests/watch-triage-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/watch-triage-helpers.sh"

WATCH="$ROOT/bin/fm-watch.sh"
TMP_ROOT=$(fm_test_tmproot fm-watch-recovery-loop)
export NODE_NO_WARNINGS=1

review_tick() {
  # Wait for this tick's own background landing, if it was admitted.
  # shellcheck disable=SC2016
  bash -c '. "$1"; wake() { printf "%s\n" "$1"; }; ready_work_tick; wait' _ "$WATCH"
}
review_command() { bash "$ROOT/bin/fm-local-review.sh" "$@"; }
review_tasks() { bash "$ROOT/bin/fm-tasks-axi.sh" "$@"; }
review_merge() { bash "$ROOT/bin/fm-merge-local.sh" --expect-head "$head" result; }

test_auto_land_honors_review_through_fast_forward() {
  local dir home state repo copy base head out
  local scenario=${1:-ordinary}
  dir=$(make_case "auto-land-review-$scenario")
  home="$dir/home"; state="$home/state"; repo="$dir/repo"; copy="$dir/copy"
  mkdir -p "$home/data/result" "$home/config" "$state" "$repo"
  fm_test_tasks_toml "$home/.tasks.toml"
  cat > "$home/data/backlog.md" <<'BACKLOG'
## In flight

- [ ] result - Ready result (kind: ship)

## Queued

- [ ] reviewer - Independent review (kind: scout)

## Done
BACKLOG
  printf '# Legacy brief\n' > "$home/data/result/brief.md"
  git -C "$repo" init -q -b main
  git -C "$repo" config user.name Fixture
  git -C "$repo" config user.email fixture@example.invalid
  git -C "$repo" commit -q --allow-empty -m initial
  base=$(git -C "$repo" rev-parse main)
  git -C "$repo" checkout -qb fm/result
  git -C "$repo" commit -q --allow-empty -m delivery
  head=$(git -C "$repo" rev-parse HEAD)
  git clone -q --branch fm/result "$repo" "$copy"
  git -C "$repo" checkout -q main
  printf 'kind=ship\nmode=local-only\nyolo=on\nproject=%s\nworktree=%s\nbranch=fm/result\nbase_branch=main\nspawn_gen=ship-1\n' \
    "$repo" "$copy" > "$state/result.meta"
  printf 'done: ready in branch fm/result\n' > "$state/result.status"
  printf 'on\n' > "$home/config/auto-land"
  local -x FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config"
  local -x FM_DIAGNOSTICS=0 FM_TASK_ID='' FM_ROOT_OVERRIDE="$ROOT"

  if [ "$scenario" = race ]; then
    verify_review_opened_during_rebase
  else
    verify_legacy_and_current_review
  fi
}

verify_legacy_and_current_review() {
  out=$(FM_AUTO_LAND=0 review_tick) || fail 'watcher could not queue readiness before review'
  assert_contains "$out" 'result (review it before new dispatch' 'no original ready notice to retire'
  # A legacy, unlinked native hold is the reservation before a reviewer binds.
  review_tasks hold result --kind external --reason 'Independent review' >/dev/null || fail 'cannot hold the delivery'
  if review_merge > "$dir/result" 2>&1; then fail 'the merge command landed while the review reservation was open'; fi
  [ "$(git -C "$repo" rev-parse main)" = "$base" ] || fail 'the reservation let main move'
  review_command link result "$head" reviewer first || fail 'cannot bind the queued independent reviewer'
  printf 'kind=scout\nspawn_gen=review-1\n' > "$state/reviewer.meta"
  review_tasks unhold result >/dev/null || fail 'cannot simulate an early native hold release'
  out=$(review_tick) || fail 'watcher failed during pending review'
  [ ! -e "$state/.auto-land-result" ] && [[ "$out" != *'result (review it before new dispatch'* ]] ||
    fail "pending review was offered: $out"
  if review_merge > "$dir/result" 2>&1; then fail 'the merge command bypassed a pending review'; fi
  FM_TASK_ID=reviewer review_command verdict result "$head" first changes 'Fixture review verdict' ||
    fail 'cannot record the review verdict'
  # A pre-upgrade v2 row already contains this verdict but has no rejection index.
  jq 'del(.rejected_heads)' "$state/local-reviews/result.json" > "$dir/legacy.json"
  mv "$dir/legacy.json" "$state/local-reviews/result.json"
  out=$(review_tick) || fail 'watcher failed during returned review'
  [ ! -e "$state/.auto-land-result" ] && [[ "$out" != *'result (review it before new dispatch'* ]] ||
    fail "returned revision was offered: $out"
  if review_merge > "$dir/result" 2>&1; then fail 'the merge command bypassed a returned review'; fi
  # shellcheck disable=SC2016 # The child shell receives the published wake key.
  bash -c '. "$1"; fm_wake_result_retired "$2"' _ "$WATCH" "ready-work:primary:result:result:$head" ||
    fail 'the queued ready notice survived the changes verdict'

  review_tasks hold result --kind external --reason 'Second review' >/dev/null || fail 'cannot reserve the second review'
  review_command link result "$head" reviewer second || fail 'cannot link the second review'
  FM_TASK_ID=reviewer review_command verdict result "$head" second approve 'Fixture second verdict' ||
    fail 'cannot record the second verdict'
  review_command --reconcile result || fail 'cannot reconcile the second verdict'
  out=$(review_tick) || fail 'watcher failed after replacement review'
  [ ! -e "$state/.auto-land-result" ] && [[ "$out" != *'result (review it before new dispatch'* ]] ||
    fail "replacement review reoffered the returned SHA: $out"
  [ "$(git -C "$repo" rev-parse main)" = "$base" ] || fail 'the returned SHA moved main'

  git -C "$copy" -c user.name=Fixture -c user.email=fixture@example.invalid commit -qm revised --allow-empty --amend
  git -C "$repo" fetch -q "$copy" +refs/heads/fm/result:refs/heads/fm/result || fail 'cannot publish the new local revision'
  head=$(git -C "$copy" rev-parse HEAD)
  review_tick > "$dir/result" || fail 'watcher failed on the new unreviewed revision'
  [ "$(git -C "$repo" rev-parse main)" = "$head" ] || fail "new unreviewed revision did not land: $(cat "$state/.auto-land-result.log")"
  pass 'the watcher and real local merge enforce legacy and new exact-head review state'
}

verify_review_opened_during_rebase() {
  # Simulate the primary linking the next review after the watcher starts
  # landing, but while Git is still preparing the rebased commit.
  git -C "$repo" commit -qm concurrent --allow-empty
  base=$(git -C "$repo" rev-parse main)
  local -x REVIEW_TEST_DIR="$dir" REVIEW_TEST_BIN="$ROOT/bin/fm-local-review.sh" REVIEW_TEST_HEAD="$head"
  mkdir "$dir/hooks"
  git -C "$repo" config core.hooksPath "$dir/hooks"
  cat > "$dir/hooks/pre-rebase" <<'HOOK'
#!/usr/bin/env bash
set -e
[ ! -e "$REVIEW_TEST_DIR/linked" ] || exit 0
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_PREFIX
bash "$REVIEW_TEST_BIN" link result "$REVIEW_TEST_HEAD" reviewer-next third
touch "$REVIEW_TEST_DIR/linked"
HOOK
  chmod +x "$dir/hooks/pre-rebase"
  review_tick > "$dir/result" || fail 'watcher failed in the race with review registration'
  assert_equals "$head 75" "$(cat "$state/.auto-land-result")" \
    "the in-flight merge did not defer to the review: $(cat "$state/.auto-land-result.log")"
  assert_contains "$(cat "$state/.auto-land-result.log")" 'independent review is pending' 'the review did not cause the deferral'
  assert_equals "$base" "$(git -C "$repo" rev-parse main)" 'the in-flight merge moved main during review'
  assert_equals "$head" "$(git -C "$repo" rev-parse fm/result)" 'the in-flight merge moved the delivery ref'
  printf 'kind=scout\nspawn_gen=review-2\n' > "$state/reviewer-next.meta"
  FM_TASK_ID=reviewer-next review_command verdict result "$head" third approve 'Approved while the merge was deferred' ||
    fail 'cannot approve the deferred delivery'
  review_command --reconcile result || fail 'cannot release the deferred delivery'
  review_tick > "$dir/result" || fail 'watcher failed after approving the deferred delivery'
  assert_equals "$head 0" "$(cat "$state/.auto-land-result")" \
    "the watcher did not retry the approved head: $(cat "$state/.auto-land-result.log")"
  [ "$(git -C "$repo" rev-parse main)" = "$(git -C "$repo" rev-parse fm/result)" ] ||
    fail 'the approved delivery and main do not share the rebased head'
  pass 'the final merge check defers a review opened during rebase and retries on approval'
}

if [ "${FM_TEST_ONLY:-}" = test_auto_land_honors_review_through_fast_forward ]; then
  test_auto_land_honors_review_through_fast_forward
  exit $?
fi
if [ "${FM_TEST_ONLY:-}" = test_review_opened_during_rebase ]; then
  test_auto_land_honors_review_through_fast_forward race
  exit $?
fi

test_task_job_dispatch_continuity() {
  local scenario=$1 dir state record watcher rc i
  dir=$(make_case "job-dispatch-$scenario")
  state="$dir/state"
  local -x FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$dir/data"
  local -x FM_CONFIG_OVERRIDE="$dir/config" FM_DIAGNOSTICS=0 FM_BUDGETS=0
  local -x FM_WORKER_PROCESS_SCOPE=
  mkdir -p "$FM_DATA_OVERRIDE" "$FM_CONFIG_OVERRIDE"
  fm_test_tasks_toml "$dir/.tasks.toml" || fail 'cannot configure dispatch backlog fixture'
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$FM_DATA_OVERRIDE/backlog.md"
  printf 'kind=scout\nbackend=tmux\n' > "$state/probe.meta"

  # Arm and interrupt one real watcher before submitting work for its successor.
  watch_bg "$state" "$dir/fakebin" "$dir/predecessor.out" env FM_WATCH_HANDLING_SUCCESSOR=1
  watcher=$!
  wait_poll_cycle "$state" "$watcher" 600 || { reap "$watcher"; fail 'predecessor did not finish a poll'; }
  reap "$watcher"
  # shellcheck disable=SC2016 # The durable job receives the destination as its own argument.
  record=$(python3 "$ROOT/bin/fm-task-job.py" "$state" probe before /bin/sh -c \
    'printf "%s\n" start >> "$1"' _ "$dir/before.starts") || fail 'cannot submit preexisting job'
  case "$scenario" in
    wake) append_wake "$state" check job-dispatch-cut 'check: job-dispatch-cut' || fail 'cannot queue early wake' ;;
    cleanup)
      rm -f -- "$state/.cleanup-weekly" "$state/.cleanup-probed" || fail 'cannot reset the predecessor cleanup marks'
      mkdir "$state/.cleanup-weekly" || fail 'cannot arrange cleanup failure'
      ;;
  esac

  # A durable test job can inherit the owning watcher's successor mode.
  watch_bg "$state" "$dir/fakebin" "$dir/successor.out" \
    env FM_WATCH_HANDLING_SUCCESSOR=0 FM_WATCH_FOREGROUND_CHECKPOINT=0 2>"$dir/successor.err"
  watcher=$!
  rc=0; wait_for_exit "$watcher" 600 || rc=$?
  case "$scenario" in
    wake)
      assert_equals 0 "$rc" 'wake failed'
      assert_contains "$(cat "$dir/successor.out")" 'check: rearm-resurface' 'early wake was not offered'
      ack_stopped_cycle "$state" || fail 'cannot acknowledge early wake'
      ;;
    cleanup)
      assert_equals 1 "$rc" 'cleanup failure did not close the poll'
      assert_contains "$(cat "$dir/successor.err")" 'maintenance.failed producer failed' 'maintenance failure was not reported'
      [ -f "$state/.cleanup-probed" ] || fail 'maintenance did not reach the failing cleanup probe'
      rmdir "$state/.cleanup-weekly" || fail 'cannot clear cleanup failure'
      ;;
  esac
  # The dispatcher's claim is written before a watcher can reach the exit.
  [ "$(jq -r .state "$record")" != pending ] || fail "the $scenario exit starved the ordinary dispatcher"
  for ((i=0; i<300; i++)); do
    if jq -e '.state == "done"' "$record" >/dev/null; then break; fi
    sleep 0.1
  done
  assert_equals 'done' "$(jq -r .state "$record")" 'the existing job did not finish'
  assert_equals start "$(cat "$dir/before.starts")" 'the existing job ran more than once'

  # shellcheck disable=SC2016 # The durable job receives the destination as its own argument.
  record=$(python3 "$ROOT/bin/fm-task-job.py" "$state" probe after /bin/sh -c \
    'printf "%s\n" start >> "$1"' _ "$dir/after.starts") || fail 'cannot submit subsequent job'
  watch_bg "$state" "$dir/fakebin" "$dir/recovered.out" env FM_WATCH_HANDLING_SUCCESSOR=1
  watcher=$!
  wait_poll_cycle "$state" "$watcher" 600 || { reap "$watcher"; fail 'recovered watcher did not finish a poll'; }
  for ((i=0; i<300; i++)); do
    if jq -e '.state == "done"' "$record" >/dev/null; then break; fi
    sleep 0.1
  done
  reap "$watcher"
  assert_equals 'done' "$(jq -r .state "$record")" 'subsequent job did not finish'
  assert_equals start "$(cat "$dir/after.starts")" 'the subsequent job ran more than once'
  assert_equals start "$(cat "$dir/before.starts")" 'rearm replayed the existing job'
  pass "ordinary dispatch survives $scenario and resumes after a watcher rearm"
}

test_pending_job_redeclared_pause() {
  local dir state record watcher stamp i now holder
  dir=$(make_case job-pause-redeclared)
  state="$dir/state"
  local -x FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$dir/data"
  local -x FM_CONFIG_OVERRIDE="$dir/config" FM_DIAGNOSTICS=0 FM_BUDGETS=0
  local -x FM_FAKE_TMUX_WINDOW=test:fm-probe
  local -x FM_WORKER_PROCESS_SCOPE=
  mkdir -p "$FM_DATA_OVERRIDE" "$FM_CONFIG_OVERRIDE"
  fm_test_tasks_toml "$dir/.tasks.toml" || fail 'cannot configure pause backlog fixture'
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$FM_DATA_OVERRIDE/backlog.md"
  printf 'kind=scout\nbackend=tmux\nharness=claude\nwindow=%s\n' "$FM_FAKE_TMUX_WINDOW" > "$state/probe.meta"
  # shellcheck disable=SC2016 # The durable job receives the destination as its own argument.
  record=$(python3 "$ROOT/bin/fm-task-job.py" "$state" probe build /bin/sh -c \
    'printf "%s\n" start >> "$1"' _ "$dir/build.starts") || fail 'cannot submit job'
  now=$(date +%s)
  set_mtime "$((now - 120))" "$record"
  # The fixture-root cleanup also owns the lock holder if an assertion fails.
  python3 - "$state" "$dir" <<'PY' &
import fcntl
from pathlib import Path
import sys
import time

state, directory = map(Path, sys.argv[1:])
with (state / '.task-job-dispatch.lock').open('a') as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    (directory / 'dispatch-busy').touch()
    while not (directory / 'dispatch-release').exists():
        time.sleep(0.1)
PY
  holder=$!
  for ((i=0; i<200; i++)); do
    [ ! -f "$dir/dispatch-busy" ] || break
    sleep 0.1
  done
  [ -f "$dir/dispatch-busy" ] || fail 'cannot hold the job dispatcher'
  for stamp in 1 2; do
    printf 'paused [at=%s]: [wait-job=build] waiting for the result\n' "$((now - 2 + stamp))" > "$state/probe.status"
    prime_status_seen "$state" "$state/probe.status" || fail 'cannot prime the pause report'
    watch_bg "$state" "$dir/fakebin" "$dir/pause-$stamp.out" env FM_WATCH_HANDLING_SUCCESSOR=1
    watcher=$!
    wait_poll_cycle "$state" "$watcher" 600 ||
      { reap "$watcher"; cat "$dir/pause-$stamp.out"; fail "pending pause $stamp ended the poll"; }
    reap "$watcher"
    [ ! -f "$state/probe.inbox/001.msg" ] || fail 'pending job prompted a resume'
    assert_equals pending "$(jq -r .state "$record")" 'failed claim lost the pending receipt'
  done
  touch "$dir/dispatch-release"
  wait "$holder" || fail 'cannot release the job dispatcher'
  watch_bg "$state" "$dir/fakebin" "$dir/resumed.out" env FM_WATCH_HANDLING_SUCCESSOR=1
  watcher=$!
  for ((i=0; i<600; i++)); do
    [ ! -f "$state/probe.inbox/001.msg" ] || break
    sleep 0.1
  done
  reap "$watcher"
  assert_equals 'done' "$(jq -r .state "$record")" 'rearm after a failed claim did not finish the job'
  assert_equals start "$(cat "$dir/build.starts")" 'repeated pause caused a duplicate job'
  assert_contains "$(cat "$state/probe.inbox/001.msg")" 'Your declared pause condition has been reached.' 'completion did not release the wait'
  [ ! -f "$state/probe.inbox/002.msg" ] || fail 'completion notified the worker twice'
  pass 'redeclaring an old pending job preserves the wait and the next ordinary dispatch'
}

test_live_job_wait_reminds_once() {
  local dir state record build lint start output watcher i
  dir=$(make_case live-job-wait); state="$dir/state"
  local -x FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$dir/data"
  local -x FM_CONFIG_OVERRIDE="$dir/config" FM_DIAGNOSTICS=0 FM_BUDGETS=0
  local -x FM_FAKE_TMUX_WINDOW=test:fm-probe FM_WORKER_PROCESS_SCOPE=
  mkdir -p "$FM_DATA_OVERRIDE" "$FM_CONFIG_OVERRIDE"
  fm_test_tasks_toml "$dir/.tasks.toml" || fail 'cannot configure pause backlog fixture'
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$FM_DATA_OVERRIDE/backlog.md"
  printf 'kind=scout\nbackend=tmux\nharness=claude\nwindow=%s\n' "$FM_FAKE_TMUX_WINDOW" > "$state/probe.meta"
  # The test library reaps fixture-root processes if an assertion fails.
  submit_job() {
    python3 "$ROOT/bin/fm-task-job.py" "$state" probe "$1" python3 -c '
from pathlib import Path
import sys
import time

release = Path(sys.argv[1])
for _ in range(1200):
    if release.exists():
        sys.exit(0)
    time.sleep(0.1)
sys.exit(1)
' "$dir/release-$1"
  }
  wait_for_job_state() {
    local record=$1 expected=$2 i
    for ((i=0; i<600; i++)); do
      jq -e --arg expected "$expected" '.state == $expected' "$record" >/dev/null && return 0
      sleep 0.1
    done
    fail "job did not reach $expected: ${record##*/}"
  }
  observe_wait() {
    # Advance only the obligation clock so all scans use the actual job and wake records.
    # shellcheck disable=SC2016
    FM_OBLIGATION_SECONDS=10 bash -c '
      . "$1"
      obligation_now=$2
      wake() { printf "%s\n" "$1"; }
      task_waits_tick
    ' _ "$WATCH" "$1"
  }
  build=$(submit_job build) || fail 'cannot submit the build'
  python3 "$ROOT/bin/fm-task-job.py" --dispatch "$state" || fail 'cannot dispatch the build'
  wait_for_job_state "$build" running
  lint=$(submit_job lint) || fail 'cannot submit the lint'

  bash "$ROOT/bin/fm-task-status.sh" probe paused 'Waiting for [wait-job=build] [wait-job=lint]' >/dev/null ||
    fail 'cannot declare a wait for two jobs'
  start=$(sed -n 's/.*\[at=\([0-9]*\)\].*/\1/p' "$state/probe.status")
  for i in 10 20; do
    output=$(observe_wait "$((start + i))") || fail 'cannot observe the wait with a queued job'
    assert_contains "$output" 'unresolved wait for probe' 'a live job suppressed reminders for a queued job'
    ack_stopped_cycle "$state" || fail 'cannot acknowledge the queued-job reminder'
  done

  python3 "$ROOT/bin/fm-task-job.py" --dispatch "$state" || fail 'cannot dispatch the lint'
  wait_for_job_state "$lint" running
  output=$(observe_wait "$((start + 120))") || fail 'cannot observe the wait with both jobs running'
  [ -z "$output" ] || fail "an acknowledged wait woke again with both jobs running: $output"

  printf 'paused [at=%s]: [wait-job=build] [wait-job=lint] waiting for both results\n' "$((start + 121))" >> "$state/probe.status"
  output=$(observe_wait "$((start + 131))") || fail 'cannot observe a new wait with both jobs running'
  [ -n "$output" ] || fail 'new wait lost its first notice'
  ack_stopped_cycle "$state" || fail 'cannot acknowledge the live-job notice'
  for i in 250 480; do
    output=$(observe_wait "$((start + i))") || fail 'cannot recheck the live jobs'
    [ -z "$output" ] || fail "live jobs repeatedly woke the primary: $output"
  done
  [ ! -d "$state/probe.inbox" ] || fail 'a live-job scan tried to resume the worker'
  for record in "$build" "$lint"; do
    kill -0 "$(jq -r .pid "$record")" || fail 'the jobs did not stay alive through the rechecks'
  done

  touch "$dir/release-lint"
  wait_for_job_state "$lint" 'done'
  prime_status_seen "$state" "$state/probe.status" || fail 'cannot prime the pause report'
  watch_bg "$state" "$dir/fakebin" "$dir/completed.out" env FM_WATCH_HANDLING_SUCCESSOR=1
  watcher=$!
  for ((i=0; i<600; i++)); do
    [ ! -f "$state/probe.inbox/001.msg" ] || break
    sleep 0.1
  done
  reap "$watcher"
  assert_contains "$(cat "$state/probe.inbox/001.msg")" 'Your declared pause condition has been reached.' 'a finished job did not release the wait'
  [ ! -f "$state/probe.inbox/002.msg" ] || fail 'the same completion notified the worker twice'
  touch "$dir/release-build"
  wait_for_job_state "$build" 'done'
  pass 'live durable jobs keep one notice across watcher restarts and a completion releases the wait'
}

case "${FM_TEST_ONLY:-}" in
  task-job-wake) test_task_job_dispatch_continuity wake; exit $? ;;
  task-job-cleanup) test_task_job_dispatch_continuity cleanup; exit $? ;;
  task-job-pause) test_pending_job_redeclared_pause; exit $? ;;
  task-job-continuity)
    test_task_job_dispatch_continuity wake &&
      test_task_job_dispatch_continuity cleanup &&
      test_pending_job_redeclared_pause
    exit $? ;;
esac

test_state_residue_sweep() {
  local platform dir
  for platform in linux macos; do
    dir=$(make_case "state-sweep-$platform")
    python3 -B "$ROOT/tests/fixtures/fm-watch-state-sweep.py" "$ROOT" "$dir" "$platform" ||
      fail "the ordinary watcher did not safely retire state residues ($platform fixture)"
  done
  pass 'ordinary watcher retires orphaned receipts, window markers and old temporaries'
}

if [ "${FM_TEST_ONLY:-}" = test_state_residue_sweep ]; then
  test_state_residue_sweep
  exit $?
fi

test_ready_work_between_checks() {
  local harness capacity
  for harness in codex claude; do
    for capacity in allow deny; do
      python3 -B "$ROOT/tests/fixtures/fm-rearm-ready-work.py" \
        "$ROOT" "$TMP_ROOT/rearm-$harness-$capacity" "$harness" "$capacity" ||
        fail "the $harness $capacity rearm did not serve the ordinary queue safely"
    done
  done
}

if [ "${FM_TEST_REARM_READY_WORK_ONLY:-0}" = 1 ]; then
  test_ready_work_between_checks
  exit $?
fi

test_changed_detail_preserves_independent_work() {
  python3 -B "$ROOT/tests/fixtures/fm-rearm-ready-work.py" \
    "$ROOT" "$TMP_ROOT/rearm-input-detail" codex allow change-detail ||
    fail 'changing the first task input diagnosis blocked independent ready work'
}

if [ "${FM_TEST_REARM_DETAIL_ONLY:-0}" = 1 ]; then
  test_changed_detail_preserves_independent_work
  exit $?
fi

test_status_wake_keeps_rearm_work_moving() {
  python3 -B "$ROOT/tests/fixtures/fm-rearm-ready-work.py" \
    "$ROOT" "$TMP_ROOT/rearm-mixed-notices" claude allow mixed-notices ||
    fail 'an ordinary status wake bypassed work between acknowledged checks'
}

if [ "${FM_TEST_REARM_MIXED_ONLY:-0}" = 1 ]; then
  test_status_wake_keeps_rearm_work_moving
  exit $?
fi

if [ "${FM_TEST_ONLY:-}" = rearm-ready-work ]; then
  test_ready_work_between_checks
  test_changed_detail_preserves_independent_work
  test_status_wake_keeps_rearm_work_moving
  exit $?
fi

test_progress_reminders_only_wake_at_the_round() {
  local dir home state output
  dir=$(make_case progress-round)
  home="$dir/home"; state="$dir/state"
  printf '1\n1\nunchanged\n' > "$state/.obligation-progress-demo"
  printf '1\n1\nblocked\n' > "$state/.obligation-status-demo"
  date +%s > "$state/.last-info-summary"
  # shellcheck disable=SC2016 # The child shell expands its own positional arguments.
  output=$(FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_DIAGNOSTICS=0 \
    bash -c '
      . "$1"
      wake() { printf "%s\n" "$1"; }
      ! watch_queued_event_actionable check obligation:progress-demo "check: old progress reminder" || exit 2
      obligation_batch_reason=""
      fm_obligation_observe progress-demo no-progress unchanged "unchanged progress" || exit 1
      [ -z "$obligation_batch_reason" ] || exit 2
      printf "1\n" > "$STATE/.last-info-summary"
      watch_info_summary_tick
      fm_obligation_observe status-demo blocked blocked "missing prerequisite" || exit 1
      printf "%s\n" "$obligation_batch_reason"
    ' _ "$WATCH") || fail 'a routine progress reminder woke before the round'
  assert_contains "$output" 'informational summary:' 'the due round lost routine progress'
  assert_contains "$output" 'missing prerequisite' 'a due blocker did not remain actionable'
  assert_not_contains "$(cat "$state/.wake-queue")" 'obligation:progress-demo' 'a routine reminder entered the action queue'
  pass 'batches an overdue progress observation while a blocker remains actionable'
}
test_obligation_reminder_replaces_queued_rows() (
  local dir state output
  dir=$(make_case obligation-replacement); state="$dir/state"
  printf '1\n1\nblocked\n' > "$state/.obligation-status-demo"
  printf '1\t1\tcheck\tobligation:status-demo\tlegacy reminder one\n1\t2\tcheck\tobligation:status-demo\tlegacy reminder two\n' > "$state/.wake-queue"
  append_wake "$state" check unrelated 'another condition' || fail 'cannot queue independent work'
  # shellcheck disable=SC2016 # This clock belongs to the test child.
  output=$(FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_DIAGNOSTICS=0 FM_OBLIGATION_SECONDS=60 \
    bash -c '
      . "$1"
      obligation_batch_reason=""
      obligation_now=601
      fm_obligation_observe status-demo blocked blocked "current reason" "" demo || exit 1
      printf "%s\n" "$obligation_batch_reason"
    ' _ "$WATCH") || fail 'cannot renew the obligation'
  assert_contains "$output" 'still unattended for 10 min: current reason' 'renewed reminder did not wake'
  [ "$(grep -Fc 'obligation:status-demo' "$state/.wake-queue")" = 1 ] || fail 'renewing the reminder left multiple rows'
  assert_contains "$(cat "$state/.wake-queue")" 'still unattended for 10 min: current reason' 'old reminder survived renewal'
  assert_contains "$(cat "$state/.wake-queue")" 'another condition' 'renewal lost an independent row'
  pass 'a new reminder replaces all unread copies and preserves unrelated work'
)

# A changed backlog is answered by one listing with the same codes the per-task
# read gives, not by one tasks-axi show per task (8 Dec: 57,000 processes and
# 162 s against 4,000 and 12 s for the same 174 tasks).
test_backlog_wait_states_read_in_one_listing() (
  local dir state real lote uno
  dir=$(make_case backlog-wait-prefill); state="$dir/state"
  mkdir -p "$dir/data" "$dir/config" "$dir/fakebin"
  fm_test_tasks_toml "$dir/.tasks.toml"
  cat > "$dir/data/backlog.md" <<'BACKLOG'
## In flight

- [ ] open - Open work, with a comma (kind: primary)
- [ ] external - External gate (kind: primary)
- [ ] parked - Parked gate (kind: primary)
- [ ] future - Calendar gate (kind: primary)
- [ ] dependent - Internal gate blocked-by: open (kind: primary)

## Queued

- [ ] queued - "Quoted, title" (kind: primary)

## Done

- [x] closed - Closed here (kind: primary)
BACKLOG
  printf '%s\n' '- [x] archived - Closed long ago (kind: primary)' > "$dir/data/done-archive.md"
  real=$(command -v tasks-axi) || fail 'tasks-axi is required'
  cat > "$dir/fakebin/tasks-axi" <<SH
#!/usr/bin/env bash
printf '%s\\n' "\$1" >> "$dir/calls"
exec "$real" "\$@"
SH
  chmod +x "$dir/fakebin/tasks-axi"
  in_home() {
    PATH="$dir/fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$dir/data" \
      FM_CONFIG_OVERRIDE="$dir/config" FM_DIAGNOSTICS=0 "$@"
  }
  in_home bash "$ROOT/bin/fm-tasks-axi.sh" hold external --kind external --reason waiting >/dev/null || fail 'cannot hold external'
  in_home bash "$ROOT/bin/fm-tasks-axi.sh" hold parked --kind parked --reason waiting >/dev/null || fail 'cannot park'
  in_home bash "$ROOT/bin/fm-tasks-axi.sh" hold future --kind future --until 2099-12-08 --reason waiting >/dev/null || fail 'cannot record future hold'
  probe() {
    rm -f -- "$state/.backlog-wait-state" "$dir/calls"
    # shellcheck disable=SC2016 # The child shell expands its own loop.
    FM_BACKLOG_WAIT_PREFILL=$1 in_home bash -c '. "$1"; triage_log() { :; }
      for id in open external parked future dependent queued closed archived missing; do
        rc=0; fm_watch_backlog_wait_state "$id" obligation || rc=$?; printf "%s=%s " "$id" "$rc"
      done' _ "$WATCH"
  }
  uno=$(probe 0) || fail "per-task read failed: $uno"
  lote=$(probe 1) || fail "listing read failed: $lote"
  assert_equals 'open=1 external=4 parked=4 future=5 dependent=5 queued=1 closed=0 archived=6 missing=3 ' "$uno" 'the per-task codes changed'
  assert_equals "$uno" "$lote" 'the listing answered differently from the per-task read'
  [ "$(grep -c '^list$' "$dir/calls")" -eq 1 ] && [ "$(grep -c '^show$' "$dir/calls")" -eq 1 ] ||
    fail "expected one listing and one show for the missing id: $(tr '\n' ' ' < "$dir/calls")"
  pass 'one backlog listing answers every task wait state with the per-task codes'
)

test_primary_actions_stay_due_during_worker_waits() (
  local dir state task timer reason output sequence
  dir=$(make_case waiting-actions); state="$dir/state"
  mkdir -p "$dir/data" "$dir/config"
  fm_test_tasks_toml "$dir/.tasks.toml"
  cat > "$dir/data/backlog.md" <<'BACKLOG'
## In flight

- [ ] paused - Worker waiting on an unnamed prerequisite (kind: primary)
- [ ] dated - Worker waiting on a date (kind: primary)
- [ ] circular - Worker waiting for the primary's own action (kind: primary)
- [ ] endpoint - Worker endpoint parked (kind: primary)
- [ ] parked - Parked in the backlog (kind: primary)
- [ ] external - External gate (kind: primary)
- [ ] dependent - Internal gate blocked-by: external (kind: primary)

## Queued

## Done
BACKLOG
  in_home() {
    FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$dir/data" \
      FM_CONFIG_OVERRIDE="$dir/config" FM_DIAGNOSTICS=0 FM_OBLIGATION_SECONDS=60 "$@"
  }
  for task in paused dated circular endpoint parked external dependent orphan; do
    in_home bash "$ROOT/bin/fm-primary-action.sh" open "$task" review "review $task" || fail "cannot record $task action"
    printf '1\n1\n%s:review\n' "$task" > "$state/.obligation-action-${#task}-$task-review"
  done
  timer="$state/.obligation-action-6-paused-review"
  printf '1\n1\npaused:review\n600\n' > "$timer"
  # A paused worker can retain its earlier reminder record across an update.
  printf 'paused: waiting for a prerequisite\n' > "$state/paused.status"
  printf 'paused: waiting until 2099-12-08T19:00Z\n' > "$state/dated.status"
  printf 'paused: waiting for the primary [wait-action=review] until 2099-12-08T19:00Z\n' > "$state/circular.status"
  printf 'park_phase=parked\n' > "$state/endpoint.parked"
  in_home bash "$ROOT/bin/fm-tasks-axi.sh" hold parked --kind parked --reason waiting >/dev/null || fail 'cannot park the backlog row'
  in_home bash "$ROOT/bin/fm-tasks-axi.sh" hold external --kind external --reason waiting >/dev/null || fail 'cannot record the external wait'
  output=$(in_home bash "$ROOT/bin/fm-primary-action.sh" pending) || fail 'cannot list eligible actions'
  assert_contains "$output" $'eligible\ttask=dependent' 'the inventory hid an independent primary action'
  assert_contains "$output" $'eligible\ttask=external' 'the inventory hid an unstructured hold'
  # A fixture from before digest reminders can still contain per-action rows.
  in_home append_wake "$state" check obligation:action-6-parked-review 'check: old reminder' || fail 'cannot queue legacy reminder'
  primary_action_probe() {
    # shellcheck disable=SC2016 # The child shell reads its explicit clock.
    FM_CASE_CLOCK="$1" in_home bash -c '
      . "$1"
      fm_platform_epoch() { printf "%s\n" "$FM_CASE_CLOCK"; }
      obligation_batch_reason=""
      primary_action_tick && printf "%s\n" "$obligation_batch_reason"
    ' _ "$WATCH"
  }
  output=$(primary_action_probe 601) || fail 'cannot scan held actions'
  assert_contains "$output" '7 actions for the primary' 'a worker wait hid an independent primary action'
  assert_contains "$output" 'circular (review)' 'the primary-owned wait stayed suppressed'
  [ "$(sed -n '4p' "$timer")" = 600 ] || fail 'an existing deadline was rewritten'
  for task in dated dependent; do
    timer="$state/.obligation-action-${#task}-$task-review"
    [ "$(sed -n '2p' "$timer")" = 601 ] || fail "$task did not retain its primary-action reminder"
    [ "$(sed -n '3p' "$timer")" = "$task:review" ] || fail "$task lost the obligation identity"
    [ -f "$state/primary-actions/$task/review" ] || fail "$task lost its action"
  done
  [ "$(grep -c 'primary-action-orphan:orphan:review' "$state/.wake-queue")" -eq 1 ] ||
    fail 'missing orphan notice'
  printf 'working: resumed\n' >> "$state/paused.status"
  printf 'working: resumed\n' >> "$state/dated.status"
  rm -f -- "$state/endpoint.parked"
  in_home bash "$ROOT/bin/fm-tasks-axi.sh" unhold parked >/dev/null || fail 'cannot release the parked row'
  in_home bash "$ROOT/bin/fm-tasks-axi.sh" unhold external >/dev/null || fail 'cannot release the external wait'
  in_home bash "$ROOT/bin/fm-tasks-axi.sh" unblock dependent --by external >/dev/null || fail 'cannot release the dependency'
  output=$(primary_action_probe 602) || fail 'cannot scan after release'
  [ -z "$output" ] || fail "ending a worker wait repeated an already eligible primary-action reminder: $output"
  output=$(primary_action_probe 603) || fail 'cannot scan renewed reminders'
  [ -z "$output" ] || fail "the same reminder was immediately rearmed: $output"
  reason=$(awk -F '\t' '$4 == "obligation:primary-actions" { print $5 }' "$state/.wake-queue")
  assert_contains "$reason" '7 actions for the primary' 'the original digest did not retain the due actions'
  sequence=$(awk -F '\t' '$4 == "obligation:primary-actions" { print $2 }' "$state/.wake-queue")
  output=$(primary_action_probe 7202) || fail 'cannot renew the outstanding digest'
  assert_contains "$output" 'FIRSTMATE FAULT (code red)' 'an action older than two hours did not raise code red'
  assert_contains "$(cat "$state/.wake-queue")" 'unattended for 120 min' 'the next due digest did not replace the unread reminder'
  [ "$(awk -F '\t' '$4 == "obligation:primary-actions" { print $2 }' "$state/.wake-queue")" -gt "$sequence" ] ||
    fail 'the renewed digest needs exactly one new queue sequence'
  [ "$(grep -c 'primary-action-orphan:orphan:review' "$state/.wake-queue")" -eq 1 ] ||
    fail 'the orphan check was repeated'
  output=$(primary_action_probe 7203) || fail 'cannot rescan code red'
  [ -z "$output" ] || fail "the same code-red episode notified twice: $output"
  printf 'orphan\treview\tresolve\tConfirmed absent from backlog and archive\n' |
    in_home bash "$ROOT/bin/fm-primary-action.sh" reconcile >/dev/null || fail 'the action batch did not settle'
  assert_contains "$(cat "$state/primary-actions/orphan/.settled-review")" 'Confirmed absent' 'the batch lost its evidence'
  pass 'primary actions stay due across worker waits, and orphaned actions surface once'
)

test_parked_worker_waits_for_the_named_prerequisite() (
  local dir state declaration
  dir=$(make_case parked-release); state="$dir/state"
  mkdir -p "$dir/data" "$dir/config"
  fm_test_tasks_toml "$dir/.tasks.toml"
  cat > "$dir/data/backlog.md" <<'BACKLOG'
## In flight

- [ ] parked - Worker waiting for a verifier (kind: scout)
- [ ] verifier - Verify the deliverable (kind: scout)

## Queued

## Done
BACKLOG
  declaration='paused [at=10]: Waiting for verifier [wait-task=verifier] until 2000-01-01T00:00Z'
  printf '%s\n' "$declaration" > "$state/parked.status"
  printf 'kind=scout\nbackend=tmux\nwindow=test:parked\n' > "$state/parked.meta"
  printf 'park_phase=parked\n' > "$state/parked.parked"
  # shellcheck disable=SC2016 # The child receives its arguments directly.
  PATH="$dir/fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config" \
    FM_DIAGNOSTICS=0 bash -c '. "$1"; paused_until_resume test:parked parked "$2" && wait' _ "$WATCH" "$declaration" ||
    fail 'the named wait could not be read'
  [ ! -e "$state/.pause-notice-parked" ] && [ ! -e "$state/parked.inbox/001.msg" ] ||
    fail 'an overdue recheck attempted to relaunch before its prerequisite'
  pass 'an elapsed recheck date cannot relaunch a worker with an open named prerequisite'
)

if [ "${FM_TEST_ONLY:-}" = test_obligation_reminder_transitions ]; then
  test_obligation_reminder_replaces_queued_rows
  test_backlog_wait_states_read_in_one_listing
  test_primary_actions_stay_due_during_worker_waits
  test_parked_worker_waits_for_the_named_prerequisite
  exit $?
fi

test_local_review_releases_only_its_exact_delivery() (
  local dir state project head
  dir=$(make_case local-review); state="$dir/state"; project="$dir/repo"
  mkdir -p "$dir/data" "$dir/config" "$project"
  fm_test_tasks_toml "$dir/.tasks.toml"
  cat > "$dir/data/backlog.md" <<'BACKLOG'
## In flight

- [ ] delivery - Deliver the revision (kind: ship)
- [ ] reviewer - Verify the exact revision (kind: scout)

## Queued

## Done
BACKLOG
  git -C "$project" init -q || fail 'cannot initialize release fixture'
  git -C "$project" -c user.email=example@example.com -c user.name=Test \
    commit -qm fixture --allow-empty || fail 'cannot prepare release fixture'
  head=$(git -C "$project" rev-parse HEAD)
  git -C "$project" branch fm/delivery "$head"
  printf 'mode=local-only\nkind=ship\nproject=%s\nspawn_gen=del-1\n' "$project" > "$state/delivery.meta"
  printf 'kind=scout\nspawn_gen=rev-1\n' > "$state/reviewer.meta"
  printf 'paused [at=1]: Waiting for independent review [wait-task=reviewer]\n' > "$state/delivery.status"
  in_review_home() {
    FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config" "$@"
  }
  tasks() { in_review_home bash "$ROOT/bin/fm-tasks-axi.sh" "$@"; }
  review() { in_review_home bash "$ROOT/bin/fm-local-review.sh" "$@"; }
  # shellcheck disable=SC2016 # The child shell receives the watcher path.
  tick() { in_review_home bash -c '. "$1"; local_review_tick' _ "$WATCH"; }
  tasks hold delivery --kind external --reason 'Pending independent review' >/dev/null || fail 'cannot create review hold'
  in_review_home bash "$ROOT/bin/fm-primary-action.sh" open delivery review 'Track the linked review' || fail 'cannot create old action'
  review link delivery "$head" reviewer round-1 review || fail 'cannot link independent review'
  if FM_TASK_ID=delivery review verdict delivery "$head" round-1 approve 'Independent evidence'; then
    fail 'the delivery owner approved its own head'
  fi
  FM_TASK_ID=reviewer review verdict delivery "$head" round-1 approve 'Independent evidence' || fail 'cannot record approval'
  git -C "$project" -c user.email=example@example.com -c user.name=Test commit -qm moved --allow-empty
  git -C "$project" branch -f fm/delivery HEAD
  tick || fail 'cannot check stale review'
  assert_contains "$(tasks show delivery)" 'held: yes' 'the stale review released another head'
  git -C "$project" branch -f fm/delivery "$head"
  tasks hold delivery --kind external --reason 'Waiting for another prerequisite' >/dev/null || fail 'cannot replace the hold'
  tick || fail 'cannot check changed hold'
  assert_contains "$(tasks show delivery)" 'held: yes' 'the review released a different hold'
  tasks unhold delivery >/dev/null || fail 'cannot retire first review hold'
  in_review_home bash "$ROOT/bin/fm-primary-action.sh" resolve delivery review --evidence withdrawn >/dev/null ||
    fail 'cannot retire first review action'
  tasks hold delivery --kind external --reason 'Pending independent review' >/dev/null || fail 'cannot recreate review hold'
  in_review_home bash "$ROOT/bin/fm-primary-action.sh" open delivery review 'Track the second review' || fail 'cannot create second action'
  tick || fail 'cannot check the replacement hold'
  assert_contains "$(tasks show delivery)" 'held: yes' 'the first verdict released a new hold with the same reason'
  if review link delivery "$head" reviewer round-1 review; then fail 'a retired instance was reused'; fi
  review link delivery "$head" reviewer round-2 review || fail 'cannot link second review'
  if review link delivery "$head" reviewer round-1 review; then fail 'a late link replaced the second review'; fi
  if FM_TASK_ID=reviewer review verdict delivery "$head" round-1 approve 'Independent evidence'; then
    fail 'a late verdict reached the second review'
  fi
  tick || fail 'cannot check pending second review'
  assert_contains "$(tasks show delivery)" 'held: yes' 'the second review released before its verdict'
  FM_TASK_ID=reviewer review verdict delivery "$head" round-2 approve 'Second independent report' || fail 'cannot record second approval'
  review link delivery "$head" reviewer round-2 review || fail 'retry did not preserve the second review'
  tick || fail 'cannot apply approval'
  assert_contains "$(tasks show delivery)" 'held: no' 'the current approval did not release its hold'
  [ ! -f "$state/primary-actions/delivery/review" ] || fail 'the review action remained open'
  assert_contains "$(cat "$state/primary-actions/delivery/.settled-review")" 'Second independent report' 'settlement lost the current verdict'
  review approved delivery "$head" || fail 'landing could not verify the exact revision'
  review link delivery "$head" reviewer round-2 review || fail 'replaying a completed link changed its outcome'
  tick || fail 'cannot replay completed review'
  pass 'the reviewer can release only the bound current head and original hold'

  local record="$state/local-reviews/delivery.json" fixture_hold before after
  tasks hold delivery --kind external --reason 'Review after a long history' >/dev/null || fail 'cannot hold large history fixture'
  jq '.instances += (reduce range(0; 2200) as $n ({}; .[("retired-" + ($n|tostring) + ("x" * 48))] = true))' \
    "$record" > "$dir/history.json" || fail 'cannot create long history'
  mv "$dir/history.json" "$record" || fail 'cannot install long history'
  cp "$record" "$dir/previous.json"
  fixture_hold=$(tasks show delivery --full)
  mkdir "$dir/fault"
  cat > "$dir/fault/mv" <<'FAULT'
#!/usr/bin/env bash
if [ "${4:-}" = "$REVIEW_TEST_RECORD" ]; then
  count=$(cat "$REVIEW_TEST_COUNT")
  printf '%s\n' "$((count + 1))" > "$REVIEW_TEST_COUNT"
  [ "$count" != "$REVIEW_TEST_FAIL_AT" ] || exit 1
fi
exec "$REVIEW_TEST_MV" "$@"
FAULT
  chmod +x "$dir/fault/mv"
  fault_link() {
    REVIEW_TEST_MV="$(command -v mv)" REVIEW_TEST_RECORD="$record" REVIEW_TEST_COUNT="$dir/moves" REVIEW_TEST_FAIL_AT="$1" \
      PATH="$dir/fault:$PATH" review link delivery "$head" reviewer round-3
  }
  printf '0\n' > "$dir/moves"
  if fault_link 0; then fail 'a failed record publication reported a successful link'; fi
  cmp -s "$record" "$dir/previous.json" || fail 'failed publication changed the previous review'
  [ "$(tasks show delivery --full)" = "$fixture_hold" ] || fail 'failed publication changed the native hold'
  printf '0\n' > "$dir/moves"
  if fault_link 1; then fail 'a failed link confirmation reported success'; fi
  assert_contains "$(tasks show delivery --full)" 'fm-review=round-3' 'the fixture did not interrupt the stamped link'
  if FM_TASK_ID=reviewer review verdict delivery "$head" round-3 approve 'Interrupted binding'; then
    fail 'the reviewer approved an unconfirmed link'
  fi
  tick || fail 'the watcher could not complete the interrupted link'
  jq -e '.instances | length >= 2203' "$record" >/dev/null || fail 'the recovered link lost retired instances'
  FM_TASK_ID=reviewer review verdict delivery "$head" round-3 approve 'Large history evidence' || fail 'cannot approve recovered link'
  review link delivery "$head" reviewer round-3 || fail 'retry did not preserve the recovered link'
  tick || fail 'cannot apply recovered approval'
  review approved delivery "$head" || fail 'recovered approval did not enable landing'
  pass 'large history survives publication failure and an interrupted link can be retried'

  tasks hold delivery --kind external --reason 'External review' >/dev/null || fail 'cannot hold legacy fixture'
  review link delivery "$head" reviewer inherited || fail 'cannot create legacy fixture'
  jq 'del(.instances)' "$record" > "$dir/inherited.json" || fail 'cannot remove legacy history'
  mv "$dir/inherited.json" "$record" || fail 'cannot install legacy history'
  before=$(tasks show delivery --full)
  if review link delivery "$head" reviewer round-1; then fail 'a missing legacy history let a retired request replace the current review'; fi
  after=$(tasks show delivery --full)
  [ "$before" = "$after" ] || fail 'a legacy replay changed the hold'
  review link delivery "$head" reviewer inherited || fail 'the active legacy request could not be retried'
  FM_TASK_ID=reviewer review verdict delivery "$head" inherited approve 'Inherited review' || fail 'cannot approve inherited review'
  tick || fail 'cannot release the inherited review'
  tasks hold delivery --kind external --reason 'New review after upgrade' >/dev/null || fail 'cannot hold migration fixture'
  if review link delivery "$head" reviewer round-1; then fail 'the upgrade reused a pre-upgrade instance on a fresh hold'; fi
  review link delivery "$head" reviewer review:round-4 || fail 'cannot open a new review after upgrading legacy history'
  if review link delivery "$head" reviewer round-1; then fail 'a migration forgot the incomplete legacy history'; fi
  FM_TASK_ID=reviewer review verdict delivery "$head" review:round-4 approve 'Review after upgrade' || fail 'cannot approve post-upgrade review'
  tick || fail 'cannot release post-upgrade review'
  review approved delivery "$head" || fail 'post-upgrade approval did not enable landing'
  pass 'a legacy link can finish and fresh post-upgrade instances exclude old replays'
)

if [ "${FM_TEST_ONLY:-}" = test_local_review_releases_only_its_exact_delivery ]; then
  test_local_review_releases_only_its_exact_delivery
  exit $?
fi
test_completed_codex_turn_is_one_review() (
  local dir task=demo win=default:w1:p2 reason
  dir=$(make_case codex-idle-review)
  export FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/state" FM_DIAGNOSTICS=0
  # shellcheck source=/dev/null
  . "$WATCH"
  # shellcheck disable=SC2329 # Test doubles called by the sourced watcher.
  codex_primary_owner() { return 0; }
  # shellcheck disable=SC2329 # Called by codex_idle_review.
  crew_is_provably_working() { return 1; }
  # shellcheck disable=SC2329 # Called on the first eligible row.
  wake() { :; }
  mkdir -p "$STATE/$task.inbox"
  printf 'harness=codex\nspawn_gen=one\nsessions_file=%s/index\n' "$dir" > "$STATE/$task.meta"
  printf 'working: returning work for review\n' > "$STATE/$task.status"
  printf '{"status":"active","launch":"one","harness":"codex","session":"%s/session"}\n' "$dir" > "$dir/index"
  printf '%s\n' '{"type":"event_msg","payload":{"type":"task_started","turn_id":"a"}}' \
    '{"type":"response_item","payload":{"type":"message","role":"assistant","phase":"final_answer","content":"Ready"}}' \
    '{"type":"event_msg","payload":{"type":"task_complete","turn_id":"a"}}' > "$dir/session"
  touch "$STATE/$task.turn-ended"
  (codex_idle_review "$task" "$win") || fail 'completed turn lacked a review'
  (codex_idle_review "$task" "$win") || fail 'successor watcher did not recognize the same review'
  [ "$(wc -l < "$FM_WAKE_QUEUE")" -eq 1 ] || fail 'unchanged idle worker produced duplicate reviews'
  reason=$(cut -f5 "$FM_WAKE_QUEUE")
  watch_queued_event_actionable check idle-review:demo "$reason" || fail 'pending review disappeared on rearm'
  : > "$STATE/$task.inbox/001.msg"
  ! codex_idle_review "$task" "$win" || fail 'idle worker hid an unread instruction'
  rm "$STATE/$task.inbox/001.msg"
  printf 'working: new revision\n' >> "$STATE/$task.status"
  ! watch_queued_event_actionable check idle-review:demo "$reason" || fail 'replayed obsolete idle review'
  codex_idle_review "$task" "$win" || fail 'changed work did not reopen review'
  [ "$(wc -l < "$FM_WAKE_QUEUE")" -eq 2 ] || fail 'new task revision lost its wake'
  printf '%s\n' '{"type":"event_msg","payload":{"type":"task_started","turn_id":"b"}}' >> "$dir/session"
  ! codex_idle_review "$task" "$win" || fail 'stale completion suppressed a new worker turn'
  watch_queued_event_actionable signal demo.status 'signal: failure' || fail 'independent failure was silenced'
  pass 'one Codex review per completed turn, with independent inbox, revision and failure paths'
)
# T1: a lost --handling-delivered handshake must not re-announce forever.
# The real Pi extension drives the real arm/watcher, with only the handshake
# RPC forced to fail. After the first recovery follow-up, wait past the old
# ~52s loop period so a regression would emit a second follow-up.

# T2: a handling successor must enter its poll loop and surface a real crew
# event within a bounded startup-and-poll budget instead of sitting in a
# pre-loop wait that refreshes the liveness beacon and then exits with a
# synthetic rearm-resurface.
test_handling_successor_does_not_go_blind() {
  local dir home state fakebin child event_start now out
  dir=$(make_case recovery-gap-successor)
  home="$dir/home"
  state="$dir/state"
  fakebin="$dir/fakebin"
  mkdir -p "$home/data"
  : > "$state/crew.meta"
  printf 'pending:downtime:gap.1.aaa\n' > "$state/.watcher-down"
  chmod 600 "$state/.watcher-down"
  out="$dir/watch.out"
  PATH="$fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=600 \
    FM_WATCH_HANDLING_SUCCESSOR=1 "$WATCH" > "$out" 2>&1 &
  child=$!
  now=0
  while [ "$now" -lt 40 ]; do
    [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$child" ] && break
    sleep 0.1
    now=$((now + 1))
  done
  [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$child" ] \
    || { kill -TERM "$child" 2>/dev/null || true; fail "handling successor did not take the watcher lock"; }
  sleep 0.4
  # Continuity needs an immediate event; ordinary completions share the fleet batch.
  printf 'blocked: crew needs its missing input\n' >> "$state/crew.status"
  event_start=$(date +%s)
  now=0
  while [ "$now" -lt 300 ]; do
    if grep -q '^signal:' "$out" 2>/dev/null; then
      break
    fi
    sleep 0.5
    now=$((now + 1))
  done
  if ! grep -q '^signal:' "$out" 2>/dev/null; then
    kill -TERM "$child" 2>/dev/null || true
    wait "$child" 2>/dev/null || true
    fail "handling successor did not surface the crew event within the bounded startup-and-poll budget (waited $(( $(date +%s) - event_start ))s): $(cat "$out")"
  fi
  grep -F 'crew.status' "$out" >/dev/null \
    || { kill -TERM "$child" 2>/dev/null || true; fail "handling successor did not name the crew status file: $(cat "$out")"; }
  grep "$(printf '\tsignal\tcrew.status\t')" "$state/.wake-queue" >/dev/null \
    || { kill -TERM "$child" 2>/dev/null || true; fail "handling successor did not enqueue a durable row for the crew event"; }
  ! grep -F 'check: rearm-resurface' "$out" >/dev/null \
    || { kill -TERM "$child" 2>/dev/null || true; fail "handling successor emitted synthetic recovery instead of supervising: $(cat "$out")"; }
  if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
    printf 'T2_WATCH_OUTPUT=%s\n' "$(tr '\n' ' ' < "$out")"
    printf 'T2_QUEUE_ROW=%s\n' "$(grep "$(printf '\tsignal\tcrew.status\t')" "$state/.wake-queue" | tail -1)"
  fi
  kill -TERM "$child" 2>/dev/null || true
  wait "$child" 2>/dev/null || true
  pass "a resurfacing handling successor stays alive and supervises instead of going blind"
}

# T3: a row appended after the predecessor closes but before its handling
# successor can inspect the queue must survive the handoff and reach main.
test_handling_successor_resurfaces_a_row_appended_during_startup() {
  local dir home state fakebin child blocker now out
  dir=$(make_case recovery-startup-append)
  home="$dir/home"
  state="$dir/state"
  fakebin="$dir/fakebin"
  mkdir -p "$home/data"
  printf 'pending:downtime:later.1.aaa\n' > "$state/.watcher-down"
  chmod 600 "$state/.watcher-down"
  printf '%s\t1\tstale\tfm-demo\tstale: fm-demo (the delivered wake)\n' "$(date +%s)" > "$state/.wake-queue"
  printf '1\n' > "$state/.wake-queue.seq"
  out="$dir/watch.out"

  FM_HOME="$home" FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || exit 1
    : > "$2/queue-held"
    while [ ! -e "$2/append-now" ]; do sleep 0.02; done
    fm_wake_append_locked check inbox:n1 "check: captain inbox note n1 - from Basecamp" || exit 1
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$state" &
  blocker=$!
  now=0
  while [ "$now" -lt 100 ] && [ ! -e "$state/queue-held" ]; do
    sleep 0.02
    now=$((now + 1))
  done
  [ -e "$state/queue-held" ] || { kill "$blocker" 2>/dev/null || true; fail "fixture: queue lock was not held"; }

  PATH="$fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=600 \
    FM_WATCH_HANDLING_SUCCESSOR=1 "$WATCH" > "$out" 2>&1 &
  child=$!
  now=0
  while [ "$now" -lt 40 ]; do
    [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$child" ] && break
    sleep 0.1
    now=$((now + 1))
  done
  [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$child" ] \
    || { kill -TERM "$child" "$blocker" 2>/dev/null || true; fail "handling successor did not take the watcher lock"; }
  : > "$state/append-now"
  wait "$blocker" || { kill -TERM "$child" 2>/dev/null || true; fail "fixture: startup append failed"; }
  now=0
  while [ "$now" -lt 40 ] && [ ! -e "$state/.last-watcher-beat" ]; do
    sleep 0.1
    now=$((now + 1))
  done
  [ -e "$state/.last-watcher-beat" ] \
    || { kill -TERM "$child" 2>/dev/null || true; fail "fixture: handling successor never finished startup"; }
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_recovery_marker_begin_handling "$2/.watcher-down" later.1.aaa || exit 1
    fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || exit 1
    awk -F "\t" "\$2 != 1" "$FM_WAKE_QUEUE" > "$FM_WAKE_QUEUE.tmp" \
      && mv -f "$FM_WAKE_QUEUE.tmp" "$FM_WAKE_QUEUE" || exit 1
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    fm_recovery_marker_handling_settled "$2/.watcher-down"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$state" \
    || { kill -TERM "$child" 2>/dev/null || true; fail "fixture: handled-turn settlement failed"; }

  now=0
  while [ "$now" -lt 200 ] && kill -0 "$child" 2>/dev/null; do
    sleep 0.25
    now=$((now + 1))
  done
  if kill -0 "$child" 2>/dev/null; then
    kill -TERM "$child" 2>/dev/null || true
    wait "$child" 2>/dev/null || true
    fail "handling successor never resurfaced the startup-window row: $(cat "$out"; cat "$state/.watcher-down")"
  fi
  wait "$child" 2>/dev/null || true
  [ "$(grep -c '^check: rearm-resurface$' "$out")" -eq 1 ] \
    || fail "handling successor did not close once with the recovery wake: $(cat "$out")"
  grep "$(printf '\tcheck\tinbox:n1\t')" "$state/.wake-queue" >/dev/null \
    || fail "the resurfaced inbox row must stay queued for main"
  grep -E '^(pending|announced):downtime:' "$state/.watcher-down" >/dev/null \
    || fail "the resurfaced close must leave a deliverable downtime episode: $(cat "$state/.watcher-down")"
  pass "a handling successor resurfaces a row appended during startup"
}

# A dispatch opportunity is work for the primary, even just after another delivery.
test_ready_work_wakes_once() {
  local dir home state fakebin out child i id sequence generation
  dir=$(make_case ready-capacity)
  home="$dir/home"; state="$home/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  mkdir -p "$home/data" "$home/config" "$state"
  fm_test_track_watcher_state "$state"
  date +%s > "$state/.cleanup-low-disk"
  date +%s > "$state/.last-info-summary"
  printf '2:demo\n' > "$state/.ready-work-wake"
  # The primary owns a brief that is still missing when its grace expires.
  printf '1\n' > "$state/.unbriefed-seen-demo"
  printf 'backend = "markdown"\n[markdown]\npath = "data/backlog.md"\n' > "$home/.tasks.toml"
  printf '# Tasks\n\n## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  printf '2\nmax-load1 1000\n' > "$home/config/lane-capacity"
  for id in demo held grouped missing; do
    FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" add "$id" "$id work" --repo firstmate >/dev/null 2>&1 || fail "fixture: add $id"
  done
  FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" hold held --kind external --reason waiting >/dev/null 2>&1 || fail "fixture: hold"
  printf "kind=ship\n" > "$state/missing.meta" # A previous attempt left metadata on a queued task.
  FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" add dependent 'Dependent work' --repo firstmate --blocked-by demo >/dev/null 2>&1 || fail "fixture: dependency"
  for id in held dependent grouped; do
    mkdir -p "$home/data/$id"
    printf '# Brief\n' > "$home/data/$id/brief.md"
  done
  printf '%s\n' '- firstmate [local-only] - Fixture project' > "$home/data/projects.md"
  python3 - "$home" <<'PYFIX'
import json, pathlib, sys
home = pathlib.Path(sys.argv[1])
(home/'data/work-structure.json').write_text(json.dumps(dict(schema='fm-work-structure.v1',
    groups={'subproject:firstmate/paused': dict(kind='subproject', repo='firstmate', label='Paused',
        pause=dict(kind='parked', reason='Captain pause'), blocked_by=[])},
    membership={'grouped': 'subproject:firstmate/paused'}, order=[], edge_meta={})))
PYFIX
  FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" work dispatch-check --task demo >/dev/null || fail "fixture: demo dispatch"
  if FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" work dispatch-check --task grouped >/dev/null; then
    fail "fixture: group pause was not active"
  fi
  for id in held grouped; do
    printf '%s\n' "$home" > "$state/$id.spawn-deferred"
  done
  PATH="$fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_OBLIGATION_SECONDS=1 \
    FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=600 FM_DIAGNOSTICS=0 \
    bash "$WATCH" > "$out" 2>&1 &
  child=$!
  for ((i=0; i<600; i++)); do
    kill -0 "$child" 2>/dev/null || break
    sleep 0.1
  done
  if kill -0 "$child" 2>/dev/null; then
    kill -TERM "$child"; wait "$child" 2>/dev/null || true
    fail "eligible dispatch waited for the information batch: $(cat "$out")"
  fi
  wait "$child" 2>/dev/null || true
  grep -F 'check: ready work' "$out" | grep -F '(demo:' >/dev/null || fail "wrong dispatch candidates: $(cat "$out")"
  [ "$(awk -F '\t' '$3=="check" && $4=="ready-work:primary:dispatch"{n++} END{print n+0}' "$state/.wake-queue")" -eq 1 ] \
    || fail "dispatch wake was not queued exactly once"
  ! grep -E 'ready-work:primary:dispatch.*(missing|held|grouped|dependent):' "$state/.wake-queue" >/dev/null ||
    fail "dispatch wake listed work with a worker, hold, pause or unresolved dependency"
  for id in held grouped; do
    [ ! -e "$state/$id.meta" ] || fail "paused work was launched: $id"
    [ -s "$home/data/$id/brief.md" ] || fail "paused work lost its brief: $id"
  done
  grep -Fx "$(cat "$out")" "$state/.ready-work-wake" >/dev/null || fail "published dispatch reason was not preserved"
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" bash "$ROOT/bin/fm-wake-drain.sh" > "$dir/drain.out" 2> "$dir/drain.err" || true
  sequence=$(fm_test_single_wake_sequence "$dir/drain.out")
  generation=$(fm_test_wake_generation "$dir/drain.err")
  [ -n "$sequence" ] && [ -n "$generation" ] || fail 'fixture: no acknowledgement was offered'
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" bash "$ROOT/bin/fm-wake-drain.sh" --ack "$sequence" --recovery-generation "$generation" > /dev/null 2>&1 || fail 'fixture: acknowledgement failed'
  FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" hold missing --kind external --reason resolved >/dev/null || fail 'fixture: hold missing brief'
  PATH="$fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_OBLIGATION_SECONDS=1 \
    FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=600 FM_DIAGNOSTICS=1 FM_DIAGNOSTICS_HOME="$dir/diag" bash "$WATCH" > "$out" 2>&1 &
  child=$!
  for ((i=0; i<600; i++)); do
    kill -0 "$child" 2>/dev/null || break
    sleep 0.1
  done
  if kill -0 "$child" 2>/dev/null; then
    kill -TERM "$child"; wait "$child" 2>/dev/null || true
    fail 'acknowledged ready work was not reminded after its deadline'
  fi
  wait "$child" 2>/dev/null || true
  grep -F 'still unattended for' "$out" | grep -F '(demo:' >/dev/null || fail "wrong reminder: $(cat "$out")"
  jq -e 'select(.e == "obligation.overdue" and .category == "ready-work")' "$dir/diag/firstmate/events.jsonl" >/dev/null || fail 'reminder did not record its category'
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" bash "$ROOT/bin/fm-wake-drain.sh" > "$dir/drain.out" 2> "$dir/drain.err" || true
  sequence=$(fm_test_single_wake_sequence "$dir/drain.out")
  generation=$(fm_test_wake_generation "$dir/drain.err")
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" bash "$ROOT/bin/fm-wake-drain.sh" --ack "$sequence" --recovery-generation "$generation" > /dev/null 2>&1 || fail 'fixture: reminder acknowledgement failed'
  FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" hold demo --kind external --reason resolved >/dev/null || fail 'fixture: hold demo'
  PATH="$fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_OBLIGATION_SECONDS=1 \
    FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=600 FM_DIAGNOSTICS=0 bash "$WATCH" > "$out" 2>&1 &
  child=$!
  for ((i=0; i<600; i++)); do
    [ ! -e "$state/.obligation-ready-dispatch" ] && break
    kill -0 "$child" 2>/dev/null || break
    sleep 0.1
  done
  [ ! -e "$state/.obligation-ready-dispatch" ] || { kill -TERM "$child" 2>/dev/null || true; wait "$child" 2>/dev/null || true; fail 'resolved work retained its deadline'; }
  kill -TERM "$child" 2>/dev/null || true
  wait "$child" 2>/dev/null || true
  ! grep -F 'still unattended for' "$out" >/dev/null || fail 'resolved work woke the primary'
  pass "ready work bypasses the information batch and respects registered workers, holds, group pauses and dependencies"
}

test_upgraded_queue_batches_due_holds() {
  local dir home state id digest child out drain today
  dir=$(make_case upgraded-queue)
  home="$dir/home"; state="$home/state"
  mkdir -p "$home/data" "$home/config" "$state"
  printf 'backend = "markdown"\n[markdown]\npath = "data/backlog.md"\n' > "$home/.tasks.toml"
  digest=$(printf '%064d' 0)
  cat > "$home/data/backlog.md" <<EOF
# Tasks

## In flight

## Queued

- [ ] answered - Previously answered question (kind: captain)
  Resolution recorded by fm-captain-hold.
  Decision digest: $digest
  Resolution mode: answered

- [ ] deferred - Set aside until a later conversation
  Deferred until the captain asks to resume.

## Done
EOF
  # Legacy notices can have been queued by the old watcher just before upgrade.
  printf '1\n1\nbrief:answered\n' > "$state/.obligation-ready-brief-answered"
  printf 'brief:answered\n' > "$state/.ready-work-wake"
  append_wake "$state" check ready-work:primary:brief:answered 'check: legacy brief notice'
  append_wake "$state" check obligation:ready-brief-answered 'check: legacy brief reminder'
  printf '2\nmax-load1 1000\n' > "$home/config/lane-capacity"

  today=$(date +%Y-%m-%d)
  for id in alpha beta later dependent; do
    FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" add "$id" "$id dated work" --repo firstmate >/dev/null 2>&1 ||
      fail "fixture: add $id"
  done
  for id in alpha beta dependent; do
    FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" hold "$id" --kind future --reason date --until "$today" >/dev/null ||
      fail "fixture: hold $id"
  done
  FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" hold later --kind future --reason date --until 2099-01-01 >/dev/null ||
    fail 'fixture: hold later'
  FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" block dependent --by later --because 'needs work from later' >/dev/null ||
    fail 'fixture: dependency alongside dated hold'
  # Alpha was already seen by the old watcher. Beta is due for the first time.
  printf '%s\n' "$today" > "$state/.future-hold-alpha"
  printf '1\n1\n%s\n1\n' "$today" > "$state/.obligation-future-alpha"
  printf '1\n1\n%s\n1\n' "$today" > "$state/.deadline-pending-future-alpha"
  append_wake "$state" check future-hold-alpha 'check: legacy dated hold notice'
  append_wake "$state" check obligation:future-alpha 'check: legacy dated hold reminder'

  out="$dir/watch.out"
  PATH="$dir/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    FM_BUDGETS=0 FM_POLL=1 FM_CHECK_INTERVAL=1 FM_HEARTBEAT=600 FM_DIAGNOSTICS=0 FM_UNBRIEFED_GRACE_SECS=0 \
    bash "$WATCH" > "$out" 2>&1 &
  child=$!
  wait_for_exit "$child" 600 || { reap "$child"; fail "watcher failed: $(cat "$out")"; }
  assert_contains "$(cat "$out")" 'ready work has free lanes' 'first delivered wake should be the ready-work batch'
  [ "$(wc -l < "$out")" -eq 1 ] || fail "more than one wake: $(cat "$out")"
  [ ! -e "$state/.obligation-ready-brief-answered" ] &&
    [ ! -e "$state/.obligation-ready-brief-deferred" ] ||
    fail 'an unbriefed queued record retained or created a reminder'
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" bash "$ROOT/bin/fm-wake-drain.sh" > "$dir/drain.out" 2>"$dir/drain.err" ||
    fail "wake drain failed: $(cat "$dir/drain.err")"
  drain=$(cat "$dir/drain.out")
  assert_equals 1 "$(awk -F '\t' '$3 == "check" {count++} END {print count+0}' "$dir/drain.out")" 'drain delivered duplicate checks'
  for id in alpha beta; do
    assert_contains "$drain" "$id:" "the ready-work batch omitted $id"
    [ ! -e "$state/.future-hold-$id" ] && [ ! -e "$state/.obligation-future-$id" ] &&
      [ ! -e "$state/.deadline-pending-future-$id" ] || fail "retained a retired record for $id"
  done
  ! grep -Eq 'future-hold-|obligation:future-' "$state/.wake-queue" || fail 'queue retained retired hold notices'
  ! grep -Eq '(later|dependent|answered|deferred):' "$dir/drain.out" || fail "ineligible work reached the batch: $drain"
  FM_HOME="$home" ack_drain_output "$state" "$dir/drain.out" "$dir/drain.err" || fail 'cannot acknowledge the ready-work batch'
  pass 'upgraded queue delivers every eligible dated hold in the ordinary ready-work batch'
}

test_uncovered_implementation_wait() {
  local dir home state brief out key before review_state
  dir=$(make_case implementation-wait); home="$dir/home"; state="$home/state"
  brief="$home/data/implementation/brief.md"
  mkdir -p "$home/data/implementation" "$home/config" "$state"
  fm_test_tasks_toml "$home/.tasks.toml"
  printf '%s\n' '- firstmate [local-only] - Fixture project' > "$home/data/projects.md"
  cat > "$home/data/backlog.md" <<'BACKLOG'
## In flight

## Queued

- [ ] implementation - Waiting for its plan (kind: ship) (hold: Commission plan) (hold-kind: future) (hold-until: 2999-01-01)

## Done

- [x] old-review - Review of a previous plan (kind: scout)
BACKLOG
  printf '# Task\nExercise ready work.\n\n# Implementation dispatch\npending\n' > "$brief"
  key='obligation:ready-plan-implementation'
  plan_wait_home() {
    FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
      FM_DIAGNOSTICS=0 FM_TASK_ID='' FM_ROOT_OVERRIDE="$ROOT" "$@"
  }
  plan_wait_notice_count() {
    [ -f "$state/.wake-queue" ] || { printf '0\n'; return; }
    awk -F '\t' -v key="$key" '$4 == key {n++} END {print n+0}' "$state/.wake-queue"
  }
  plan_wait_tick() { plan_wait_home review_tick >/dev/null || fail 'implementation wait tick failed'; }
  plan_wait_projection() { plan_wait_tasks work continuations --poll; }
  plan_wait_tasks() { plan_wait_home bash "$ROOT/bin/fm-tasks-axi.sh" "$@"; }
  plan_wait_drain() { plan_wait_home bash "$DRAIN" > "$dir/drain.out" 2> "$dir/drain.err"; }

  plan_wait_tick
  assert_absent "$state/.obligation-ready-plan-implementation" 'the future hold was ignored'
  # An expired retained hold and a completed earlier dependency match the
  # existing rows an installed watcher sees on its first pass after upgrade.
  sed 's/2999-01-01/2000-01-01/; s/ (kind: ship)/ blocked-by: old-review (kind: ship)/' \
    "$home/data/backlog.md" > "$dir/expired"
  mv "$dir/expired" "$home/data/backlog.md"
  plan_wait_tick
  assert_equals 1 "$(plan_wait_notice_count)" 'expired pending implementation did not surface exactly once'
  assert_present "$state/.obligation-ready-plan-implementation" 'pending implementation lost its standing obligation'
  plan_wait_drain || fail 'cannot drain the implementation notice'
  out=$(cat "$dir/drain.out")
  assert_contains "$out" 'implementation' 'the notice does not name the implementation'
  assert_contains "$out" 'firstmate-planning' 'the notice does not route to the planning workflow'
  plan_wait_home ack_drain_output "$state" "$dir/drain.out" "$dir/drain.err" || fail 'cannot acknowledge the implementation notice'
  plan_wait_tick
  assert_equals 0 "$(plan_wait_notice_count)" 'the acknowledged notice repeated on the next poll'
  assert_present "$state/.obligation-ready-plan-implementation" 'acknowledging settled the standing obligation'

  printf '# Task\nExercise ready work.\n\n# Implementation dispatch\nplanner reviewer\n' > "$brief"
  sed 's/blocked-by: old-review/blocked-by: old-review blocked-by: reviewer/' "$home/data/backlog.md" > "$dir/linked"
  mv "$dir/linked" "$home/data/backlog.md"
  out=$(plan_wait_projection) || fail 'cannot project the missing review'
  jq -e '(.implementation_wait | has("implementation")) and (.uncovered_implementation_wait == ["implementation"])
    and all(.tasks[]; .id != "implementation")' <<< "$out" >/dev/null || fail "the missing review lost its obligation: $out"
  assert_equals "$out" "$(plan_wait_projection)" 'the cached projection differed from the first read'
  before=$(date +%s)
  printf '%s\n%s\n%s\n%s\n' "$((before - 1200))" "$((before - 1200))" 'plan:implementation' "$((before - 600))" \
    > "$state/.obligation-ready-plan-implementation"
  plan_wait_tick
  assert_equals 1 "$(plan_wait_notice_count)" 'the unattended implementation failed to remind'

  plan_wait_tasks add planner 'Plan' --repo firstmate --kind scout >/dev/null || fail 'cannot queue the planner'
  out=$(plan_wait_projection) || fail 'cannot project the newly queued planner'
  jq -e '(.implementation_wait | has("implementation")) and (.uncovered_implementation_wait == [])' \
    <<< "$out" >/dev/null || fail "queued planner did not cover the wait: $out"
  plan_wait_tick
  assert_absent "$state/.obligation-ready-plan-implementation" 'the open planner did not settle the obligation'
  if plan_wait_drain && [[ $(cat "$dir/drain.out") == *'firstmate-planning'* ]]; then fail 'an unread reminder survived coverage'; fi

  plan_wait_tasks add reviewer 'Independent review' --repo firstmate --kind scout >/dev/null || fail 'cannot queue the reviewer'
  mkdir -p "$home/data/planner"
  printf 'Plan ready for review.\n' > "$home/data/planner/plan.md"
  plan_wait_tasks start planner >/dev/null || fail 'cannot start the plan'
  plan_wait_tasks 'done' planner >/dev/null || fail 'cannot complete the plan'
  for review_state in queued in_flight; do
    out=$(plan_wait_projection) || fail 'cannot project the open review'
    jq -e '(.implementation_wait | has("implementation")) and (.uncovered_implementation_wait == [])' \
      <<< "$out" >/dev/null || fail "open review did not cover the wait: $out"
    plan_wait_tick
    assert_absent "$state/.obligation-ready-plan-implementation" 'an open reviewer brought back the obligation'
    if [ "$review_state" = queued ]; then plan_wait_tasks start reviewer >/dev/null || fail 'cannot start the review'; fi
  done
  plan_wait_tasks 'done' reviewer >/dev/null || fail 'cannot complete the review without a verdict'
  plan_wait_tick
  plan_wait_drain || fail 'cannot drain the implementation notice after the review finished'
  assert_contains "$(cat "$dir/drain.out")" 'firstmate-planning' 'the completed review without a verdict did not reopen the wait'
  pass 'expired plan waits surface once, remind while unattended and retire when plans or reviews cover them'
}

test_auto_land_lands_ready_yolo_results() {
  local dir home state repo out i
  dir=$(make_case auto-land); home="$dir/home"; state="$home/state"; repo="$dir/repo"
  mkdir -p "$home/data/result" "$home/config" "$state" "$repo"
  printf 'backend = "markdown"\n[markdown]\npath = "data/backlog.md"\n' > "$home/.tasks.toml"
  printf '# Tasks\n\n## In flight\n\n- [ ] result - Ready result (repo: firstmate)\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  printf '# Legacy brief\n' > "$home/data/result/brief.md"
  git -C "$repo" init -q -b main
  git -C "$repo" config user.name Fixture
  git -C "$repo" config user.email fixture@example.invalid
  git -C "$repo" commit -q --allow-empty -m initial
  git -C "$repo" checkout -qb fm/result
  git -C "$repo" commit -q --allow-empty -m result
  printf 'kind=ship\nmode=local-only\nyolo=on\nproject=%s\nworktree=%s\nbranch=fm/result\nbase_branch=main\n' "$repo" "$repo" > "$state/result.meta"
  printf 'done: ready in branch fm/result\n' > "$state/result.status"
  printf 'on\n' > "$home/config/auto-land"
  # The stand-in records its call, refuses while asked to, and otherwise lands.
  cat > "$dir/merge" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${0%/*}/merge.calls"
if [ -e "${0%/*}/refuse" ]; then echo 'error: rebase of fm/result onto main stopped on a conflict in bin/x.sh' >&2; exit 1; fi
git -C "${0%/*}/repo" branch -f main "$2"
SH
  chmod +x "$dir/merge"
  land_tick() (
    FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_MERGE_LOCAL_BIN="$dir/merge" FM_DIAGNOSTICS=0 \
      bash -c '. "$1"; wake() { printf "%s\n" "$1"; }; ready_work_tick' _ "$WATCH"
  )
  settle() {
    i=0
    while [ "$i" -lt 100 ] && ! awk 'NF >= 2 && $2 != "running" { found=1 } END { exit !found }' "$state/.auto-land-result" 2>/dev/null; do
      sleep 0.1; i=$((i + 1))
    done
  }
  # On 8 Dec a head returned by its independent review landed while the
  # primary's action awaiting that verdict was open.
  mkdir -p "$state/primary-actions/result"
  printf 'Await the independent verdict before landing\n' > "$state/primary-actions/result/await-verdict"
  out=$(land_tick) || fail "held auto-land tick failed: $out"
  [ ! -e "$dir/merge.calls" ] && [ ! -e "$state/.auto-land-result" ] ||
    fail 'auto-land ran ahead of an open primary action on the task'
  assert_contains "$out" 'result (review it before new dispatch' 'the held result did not stay with the primary'
  rm -f -- "$state/primary-actions/result/await-verdict"
  : > "$dir/refuse"
  land_tick > "$dir/first.out" || fail "first auto-land tick failed: $(cat "$dir/first.out")"
  settle
  [ "$(cat "$dir/merge.calls")" = "--expect-head $(git -C "$repo" rev-parse fm/result) result" ] ||
    fail "auto-land did not land the reviewed head: $(cat "$dir/merge.calls" 2>/dev/null)"
  out=$(land_tick) || fail "refused auto-land tick failed: $out"
  # A fast background merge can finish before the first poll checks its result.
  out=$(printf '%s\n%s\n' "$(cat "$dir/first.out")" "$out")
  assert_contains "$out" 'automatic landing of' 'a refused landing did not reach the primary'
  assert_contains "$out" 'conflict in bin/x.sh' 'the refusal lost its cause'
  [ "$(grep -c 'automatic landing of' "$state/.wake-queue")" -eq 1 ] || fail 'expected exactly one queued refusal'
  out=$(land_tick) || fail "repeat tick failed: $out"
  [ "$(wc -l < "$dir/merge.calls")" -eq 1 ] || fail 'a refused head was attempted again'
  rm -f -- "$dir/refuse"
  git -C "$repo" commit -q --allow-empty -m 'returned with a fix'
  land_tick >/dev/null || fail 'new-head auto-land tick failed'
  settle
  [ "$(git -C "$repo" rev-parse main)" = "$(git -C "$repo" rev-parse fm/result)" ] || fail 'the new head was not landed'
  out=$(land_tick) || fail "landed tick failed: $out"
  [ -z "$out" ] && [ ! -e "$state/.obligation-ready-result-result" ] || fail "a landed result stayed actionable: $out"
  rm -f -- "$home/config/auto-land"; git -C "$repo" commit -q --allow-empty -m 'opted out'
  land_tick >/dev/null || fail 'opted-out tick failed'
  [ "$(wc -l < "$dir/merge.calls")" -eq 2 ] || fail 'a home without config/auto-land landed automatically'
  pass 'auto-land waits for open primary actions, lands ready yolo results once per head and reports a refusal'
}

test_ready_result_reminded_until_integrated() {
  local dir home state repo out sequence generation
  dir=$(make_case ready-result); home="$dir/home"; state="$home/state"; repo="$dir/repo"
  mkdir -p "$home/data" "$home/config" "$state" "$repo"
  printf 'backend = "markdown"\n[markdown]\npath = "data/backlog.md"\n' > "$home/.tasks.toml"
  printf '# Tasks\n\n## In flight\n\n- [ ] result - Ready result (repo: firstmate)\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  mkdir -p "$home/data/result"
  printf '# Legacy brief\n' > "$home/data/result/brief.md"
  git -C "$repo" init -q -b main
  git -C "$repo" config user.name Fixture
  git -C "$repo" config user.email fixture@example.invalid
  git -C "$repo" commit -q --allow-empty -m initial
  git -C "$repo" checkout -qb fm/result
  git -C "$repo" commit -q --allow-empty -m result
  printf 'kind=ship\nmode=local-only\nproject=%s\nworktree=%s\nbranch=fm/result\nbase_branch=main\n' "$repo" "$repo" > "$state/result.meta"
  printf 'done: ready in branch fm/result\n' > "$state/result.status"
  printf '60\n' > "$home/config/obligation-seconds"
  result_tick() (
    unset FM_OBLIGATION_SECONDS
    FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_DIAGNOSTICS=0 \
      bash -c '. "$1"; wake() { printf "%s\n" "$1"; }; ready_work_tick' _ "$WATCH"
  )
  acknowledge_result() {
    FM_HOME="$home" FM_STATE_OVERRIDE="$state" bash "$ROOT/bin/fm-wake-drain.sh" > "$dir/drain.out" 2> "$dir/drain.err" || true
    sequence=$(fm_test_single_wake_sequence "$dir/drain.out")
    generation=$(fm_test_wake_generation "$dir/drain.err")
    FM_HOME="$home" FM_STATE_OVERRIDE="$state" bash "$ROOT/bin/fm-wake-drain.sh" --ack "$sequence" --recovery-generation "$generation" >/dev/null 2>&1 || fail 'result acknowledgement failed'
  }
  out=$(result_tick) || fail "first result check failed: $out"
  assert_contains "$out" 'ready work for the primary: result' 'first result wake'
  # An interrupted watcher can leave a durable result without its marker.
  rm -f -- "$state/.ready-work-wake"
  out=$(result_tick) || fail "pending result check failed: $out"
  [ -z "$out" ] && [ "$(grep -Fc 'ready-work:primary:result:result:' "$state/.wake-queue")" -eq 1 ] ||
    fail "queued result was duplicated: $out"
  acknowledge_result
  # Simulate an installation upgrading after it already acknowledged this result.
  python3 - "$state/.obligation-ready-result-result" "$state/.ready-work-wake" <<'PY'
import os, pathlib, sys, time
pathlib.Path(sys.argv[1]).unlink(missing_ok=True)
os.utime(sys.argv[2], (time.time() - 61, time.time() - 61))
PY
  out=$(result_tick) || fail "result reminder failed: $out"
  assert_contains "$out" 'still unattended for' 'unintegrated result was not reminded'
  acknowledge_result
  git -C "$repo" branch -f main fm/result
  out=$(result_tick) || fail "integrated result check failed: $out"
  [ -z "$out" ] && [ ! -e "$state/.obligation-ready-result-result" ] || fail "integrated result remained actionable: $out"
  pass 'an acknowledged result resurfaces until its branch is integrated'

  git clone -q --no-hardlinks --branch fm/result "$repo" "$dir/returned"
  mv "$dir/returned/.git" "$home/.git"
  git -C "$home" branch -f main 'fm/result^'
  printf 'kind=ship\nmode=local-only\nproject=%s\nworktree=%s\nbranch=fm/result\nbase_branch=main\n' "$home" "$home" > "$state/result.meta"
  result_tick >/dev/null || fail 'could not queue the pre-upgrade result'
  grep -Fq 'ready-work:primary:result:result:' "$state/.wake-queue" || fail 'pre-upgrade notice missing'
  printf '1\n1\nresult:result:%s\n' "$(git -C "$home" rev-parse HEAD)" > "$state/.obligation-ready-result-result"
  printf 'remote-mate\n' > "$home/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=remote\n' > "$home/.fm-secondmate-parent"
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$state" bash "$ROOT/bin/fm-wake-drain.sh" 2>/dev/null) || true
  case "$out" in *'ready-work:primary:result:result:'*) fail 'an already queued remote result still asked the secondmate to integrate' ;; esac
  out=$(result_tick) || fail 'remote result observation failed'
  [ -z "$out" ] && [ ! -e "$state/.obligation-ready-result-result" ] || fail "returned result remained a local obligation: $out"
  git -C "$home" -c user.name=Fixture -c user.email=fixture@example.invalid commit -q --allow-empty -m 'New returned result'
  out=$(result_tick) || fail 'new remote result observation failed'
  [ -z "$out" ] && [ ! -e "$state/.obligation-ready-result-result" ] || fail "a fresh returned result woke the secondmate: $out"
  git -C "$repo" branch -f main 'fm/result^'
  printf 'kind=ship\nmode=local-only\nproject=%s\nworktree=%s\nbranch=fm/result\nbase_branch=main\n' "$repo" "$repo" > "$state/result.meta"
  out=$(result_tick) || fail 'secondmate local project observation failed'
  assert_contains "$out" 'ready work for the primary: result' 'secondmate lost the result for its own project'
  pass 'remote secondmates retire previously queued results and keep results they integrate locally'
}

test_ready_result_reuses_its_acceptance_verdict() {
  local dir home state repo out f
  dir=$(make_case ready-accept-reuse); home="$dir/home"; state="$home/state"; repo="$dir/repo"
  mkdir -p "$home/data/result" "$home/config" "$state" "$repo" "$dir/bin"
  printf 'backend = "markdown"\n[markdown]\npath = "data/backlog.md"\n' > "$home/.tasks.toml"
  printf '# Tasks\n\n## In flight\n\n- [ ] result - Ready result (repo: firstmate)\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  printf '# Legacy brief\n' > "$home/data/result/brief.md"
  git -C "$repo" init -q -b main
  git -C "$repo" config user.name Fixture
  git -C "$repo" config user.email fixture@example.invalid
  git -C "$repo" commit -q --allow-empty -m initial
  git -C "$repo" checkout -qb fm/result
  git -C "$repo" commit -q --allow-empty -m result
  printf 'kind=ship\nmode=local-only\nproject=%s\nworktree=%s\nbranch=fm/result\nbase_branch=main\n' "$repo" "$repo" > "$state/result.meta"
  printf 'done: ready in branch fm/result\n' > "$state/result.status"
  for f in "$ROOT"/bin/*; do ln -s "$f" "$dir/bin/"; done
  rm -f -- "$dir/bin/fm-dod-lib.sh"
  cat > "$dir/bin/fm-dod-lib.sh" <<'SH'
fm_dod_accept_ship_done() { printf x >> "$FM_TEST_ACCEPT_LOG"; [ "${FM_TEST_ACCEPT:-1}" = 1 ]; }
SH
  check() (  # <now>
    FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_DIAGNOSTICS=0 FM_TEST_ACCEPT_LOG="$dir/accept.log" \
      bash -c '. "$1"; SCRIPT_DIR=$2; ready_local_result result "$3"' _ "$WATCH" "$dir/bin" "$1"
  )
  calls() { wc -c < "$dir/accept.log" | tr -d ' '; }
  out=$(check 1000) && [ -n "$out" ] && [ "$(calls)" = 1 ] || fail "first acceptance was not checked: $out"
  out=$(check 1100) && [ -n "$out" ] && [ "$(calls)" = 1 ] || fail 'an unchanged result was checked again'
  printf '{}\n' > "$home/data/result/acceptance.json"
  check 1200 >/dev/null && [ "$(calls)" = 2 ] || fail 'a new acceptance record reused the old verdict'
  check 2200 >/dev/null && [ "$(calls)" = 3 ] || fail 'a verdict was reused past its bound'
  printf 'done: ready again in branch fm/result\n' >> "$state/result.status"
  check 2300 >/dev/null && [ "$(calls)" = 4 ] || fail 'a new done line reused the old verdict'
  printf '# Legacy brief, revised\n' > "$home/data/result/brief.md"
  ! FM_TEST_ACCEPT=0 check 2400 >/dev/null && [ "$(calls)" = 5 ] || fail 'a refused result was reported or not checked'
  ! check 2500 >/dev/null && [ "$(calls)" = 5 ] || fail 'a refusal was not reused while nothing changed'
  # A local-only row can remain paused for hours. Avoid a result process
  # for every such row while retaining the first poll after delivery.
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_DIAGNOSTICS=0 \
    bash -c '
      . "$1"
      wake() { :; }
      ready_local_result() { printf "%s\n" "$1" >> "$STATE/probes"; return 1; }
      printf "paused: waiting for a job\n" >> "$STATE/result.status"
      ready_work_tick || exit 1
      [ ! -e "$STATE/probes" ] || exit 2
      printf "done: ready again in branch fm/result\n" >> "$STATE/result.status"
      ready_work_tick || exit 3
      [ "$(cat "$STATE/probes")" = result ]
    ' _ "$WATCH" || fail "wrong result probe during pause or delivery (exit $?)"
  printf '# Tasks\n\n## In flight\n\n## Queued\n\n## Done\n\n- [x] result - Ready result (repo: firstmate)\n' > "$home/data/backlog.md"
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_DIAGNOSTICS=0 \
    bash -c '. "$1"; wake() { :; }; ready_work_tick' _ "$WATCH" >/dev/null 2>&1 || fail 'ready-work tick failed'
  [ ! -e "$state/.ready-accept-result" ] || fail 'the verdict of a task no longer in flight was kept'
  pass 'a ready result reuses its acceptance verdict until its head, status, brief or record changes'
}

# T4: a check row already queued when a watcher arms is delivered before the
# poll's scanners run. Live 2026-11-23: a ready-work row queued during a long
# turn waited 233 s after the turn ended while the first poll scanned under
# load, and its acknowledged age reached 761 s. Observe the foreground scan
# command separately from imports by the independent budget sampler.
test_queued_check_row_resurfaces_before_scanners() {
  local dir home state fakebin codebin child out started
  dir=$(make_case queued-check-before-scan)
  home="$dir/home"; state="$dir/state"; fakebin="$dir/fakebin"; codebin="$dir/code/bin"
  mkdir -p "$home/data" "$dir/code"
  cp -R "$ROOT/bin" "$codebin"
  mkdir -p "$dir/test-slots"
  touch "$dir/test-slots/firstmate-testrun-fixture.root"
  {
    cat <<'PY'
if __name__ == "__main__":
    import os
    from pathlib import Path
    Path(os.environ["FM_FIXTURE_STALL_PROBE"]).touch()
PY
    cat "$ROOT/bin/fm_test_progress.py"
  } > "$codebin/fm_test_progress.py"
  printf '%s\t1\tcheck\tready-work\tcheck: ready work with 4 free lanes: review and dispatch eligible queued tasks (demo)\n' \
    "$(date +%s)" > "$state/.wake-queue"
  printf '1\n' > "$state/.wake-queue.seq"
  out="$dir/watch.out"
  started=$(date +%s)
  PATH="$fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    FM_TEST_LOCK_DIR="$dir/test-slots" FM_FIXTURE_STALL_PROBE="$dir/stall-probed" \
    FM_WATCH_HANDLING_SUCCESSOR=0 FM_WATCH_FOREGROUND_CHECKPOINT=0 FM_WATCH_CHECKPOINT_DEADLINE='' \
    FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=600 \
    "$codebin/fm-watch.sh" > "$out" 2>&1 &
  child=$!
  local rc=0
  wait_for_exit "$child" 1800 || rc=$?
  if [ "$rc" -eq 124 ]; then
    fail "queued check row waited for the poll scanners ($(( $(date +%s) - started ))s): $(cat "$out")"
  fi
  grep -Fx 'check: rearm-resurface' "$out" >/dev/null \
    || fail "queued check row was not resurfaced: $(cat "$out")"
  grep "$(printf '\tcheck\tready-work\t')" "$state/.wake-queue" >/dev/null \
    || fail "the resurfaced row must stay queued for main"
  [ ! -e "$dir/stall-probed" ] || fail "the watcher started a foreground scan before offering the due row"
  FM_FIXTURE_STALL_PROBE="$dir/stall-probed" python3 -B "$codebin/fm_test_progress.py" \
    "$state" "$dir/test-slots" 600 || fail "the control scan failed"
  [ -e "$dir/stall-probed" ] || fail "the control scan did not record a foreground invocation"
  pass "a check row queued before arming is delivered before the poll scanners"
}

test_relay_result_handoff() {
  local dir state
  dir=$(make_case relay-result-handoff)
  state="$dir/state"
  # A new result lands between reading the first one and appending its wake.
  # shellcheck disable=SC2016 # Use the isolated watcher's state directory.
  FM_HOME="$dir/home" FM_STATE_OVERRIDE="$state" FM_DIAGNOSTICS=0 bash -c '
    . "$1"
    target="$STATE/owner.relay-result"
    printf "failed: first result\n" > "$target"
    watch_event_append_try() {
      [ "$1" = check ] && [ "$2" = "$target" ] || return 1
      printf "failed: next result\n" > "$target"
      return 75
    }
    wake() { return 1; }
    watch_relay_results || exit 1
    [ "$(cat "$target.reading")" = "failed: first result" ] &&
      [ "$(cat "$target")" = "failed: next result" ] || exit 2
  ' _ "$WATCH" || fail 'a busy queue failed to retain both relay results'
  # shellcheck disable=SC2016 # Simulate a separate succeeding watcher.
  FM_HOME="$dir/home" FM_STATE_OVERRIDE="$state" FM_DIAGNOSTICS=0 bash -c '
    . "$1"
    watch_event_append_try() {
      [ "$1" = check ] && [ "$2" = "$STATE/owner.relay-result" ] || return 1
      printf "%s\n" "$3" >> "$STATE/offers"
    }
    wake() { printf "%s\n" "$1" >> "$STATE/wakes"; }
    watch_relay_results && watch_relay_results
  ' _ "$WATCH" || fail 'successor could not finish relay results'
  printf 'check: failed: first result\ncheck: failed: next result\n' > "$dir/expected"
  if ! cmp -s "$dir/expected" "$state/offers" || ! cmp -s "$dir/expected" "$state/wakes"; then
    fail 'the successor lost, repeated or reordered a relay result'
  fi
  [ ! -e "$state/owner.relay-result" ] && [ ! -e "$state/owner.relay-result.reading" ] \
    || fail 'the completed relay kept an unread result'
  pass 'a busy queue preserves the newer relay result while the successor retries the first'
}

# On 10 Dec a resurfaced reminder ended every cycle before the relay dispatch,
# and five ready relays waited up to 75 minutes with their workers idle; a
# finished worker also stayed open behind its unread relay result. A stale safe
# point and an informational result, which only those passes remove, show that
# both ran first.
test_relay_work_precedes_a_resurfaced_row() {
  local dir home state fakebin codebin child now out
  dir=$(make_case relay-before-resurface)
  home="$dir/home"; state="$dir/state"; fakebin="$dir/fakebin"; codebin="$dir/code/bin"
  mkdir -p "$home/data" "$dir/code"
  cp -R "$ROOT/bin" "$codebin"
  printf '#!/usr/bin/env bash\nsleep 30\n' > "$codebin/fm-inactive-reconcile.sh"
  chmod +x "$codebin/fm-inactive-reconcile.sh"
  printf '%s\t1\tcheck\tready-work\tcheck: ready work with 4 free lanes: review and dispatch eligible queued tasks (demo)\n' \
    "$(date +%s)" > "$state/.wake-queue"
  printf '1\n' > "$state/.wake-queue.seq"
  printf 'kind=ship\nbackend=tmux\n' > "$state/relayed.meta"
  printf '["gstale", "", 0]\n' > "$state/relayed.relay-ready"
  printf 'working: worker context relay relayed replacement launched\n' > "$state/relayed.relay-result"
  out="$dir/watch.out"
  PATH="$fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_DIAGNOSTICS=0 \
    FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=600 \
    "$codebin/fm-watch.sh" > "$out" 2>&1 &
  child=$!
  now=0
  while [ "$now" -lt 600 ] && kill -0 "$child" 2>/dev/null; do
    sleep 0.1
    now=$((now + 1))
  done
  if kill -0 "$child" 2>/dev/null; then
    kill -TERM "$child" 2>/dev/null || true
    wait "$child" 2>/dev/null || true
    pkill -f "$codebin/fm-inactive-reconcile.sh" 2>/dev/null || true
    fail "the resurfaced row did not end the cycle: $(cat "$out")"
  fi
  wait "$child" 2>/dev/null || true
  pkill -f "$codebin/fm-inactive-reconcile.sh" 2>/dev/null || true
  grep -Fx 'check: rearm-resurface' "$out" >/dev/null \
    || fail "queued check row was not resurfaced: $(cat "$out")"
  [ ! -e "$state/relayed.relay-ready" ] \
    || fail "the resurfaced row ended the cycle before the relay dispatch: $(cat "$out")"
  [ ! -e "$state/relayed.relay-result" ] \
    || fail "the resurfaced row ended the cycle before the relay result was read: $(cat "$out")"
  pass "the relay dispatch and its results run before a resurfaced row ends the cycle"
}

# A queued reminder resurfaced on almost every cycle and ended it before ready
# work, so dispatch and the external-hold review waited 18 minutes at a time on
# 8 Dec. An overdue ready pass now runs before a resurfaced row ends the cycle.
test_overdue_ready_pass_runs_before_a_resurfaced_row() {
  local dir home state fakebin codebin child n out case_name
  for case_name in fresh overdue; do
    dir=$(make_case "ready-pass-$case_name")
    home="$dir/home"; state="$dir/state"; fakebin="$dir/fakebin"; codebin="$dir/code/bin"
    mkdir -p "$home/data" "$dir/code"
    cp -R "$ROOT/bin" "$codebin"
    mv "$codebin/fm-tasks-axi.sh" "$codebin/fm-tasks-axi.real.sh"
    cat > "$codebin/fm-tasks-axi.sh" <<'STUB'
#!/usr/bin/env bash
case " $* " in *" work continuations "*) printf 'probe\n' >> "$FM_READY_PROBES" ;; esac
exec bash "$(dirname "$0")/fm-tasks-axi.real.sh" "$@"
STUB
    chmod +x "$codebin/fm-tasks-axi.sh"
    printf '%s\t1\tcheck\tready-work\tcheck: ready work with 4 free lanes: review and dispatch eligible queued tasks (demo)\n' \
      "$(date +%s)" > "$state/.wake-queue"
    printf '1\n' > "$state/.wake-queue.seq"
    touch "$state/.ready-observed"
    [ "$case_name" = fresh ] || touch -t 202001010000 "$state/.ready-observed"
    out="$dir/watch.out"
    PATH="$fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_READY_PROBES="$dir/probes" \
      FM_WATCH_HANDLING_SUCCESSOR=0 FM_WATCH_FOREGROUND_CHECKPOINT=0 FM_WATCH_CHECKPOINT_DEADLINE='' \
      FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=600 \
      "$codebin/fm-watch.sh" > "$out" 2>&1 &
    child=$!
    n=0
    while [ "$n" -lt 600 ] && kill -0 "$child" 2>/dev/null; do
      sleep 0.1
      n=$((n + 1))
    done
    if kill -0 "$child" 2>/dev/null; then
      kill -TERM "$child" 2>/dev/null || true
      wait "$child" 2>/dev/null || true
      fail "the $case_name watcher did not end its cycle: $(cat "$out")"
    fi
    wait "$child" 2>/dev/null || true
    grep -Fx 'check: rearm-resurface' "$out" >/dev/null \
      || fail "the $case_name queued row was not resurfaced: $(cat "$out")"
    if [ "$case_name" = fresh ]; then
      [ ! -s "$dir/probes" ] || fail 'a recent ready pass ran again before the resurfaced row'
    else
      for ((n=0; n<600; n++)); do [ ! -s "$dir/probes" ] || break; sleep 0.1; done
      [ -s "$dir/probes" ] || fail 'the watcher did not submit an overdue ready pass'
      [ -n "$(find "$state/.ready-observed" -mmin -1)" ] || fail 'the overdue ready pass was not stamped'
    fi
  done
  pass 'an overdue ready pass is submitted even when a resurfaced row ends the cycle'
}

test_new_backlog_row_reaches_next_watcher() {
  local dir home state codebin child
  local -a case_env
  dir=$(make_case ready-backlog-change)
  home="$dir"; state="$home/state"; codebin="$dir/code/bin"
  # The queue reminder belongs to an ordinary rearm after acknowledgement.
  case_env=(env "FM_HOME=$home" "FM_STATE_OVERRIDE=$state" "FM_CONFIG_OVERRIDE=$home/config"
    FM_WATCH_HANDLING_SUCCESSOR=0 FM_WATCH_FOREGROUND_CHECKPOINT=0 FM_WATCH_CHECKPOINT_DEADLINE=
    "FM_DATA_OVERRIDE=$home/data" FM_DIAGNOSTICS=0 "FM_READY_VIEW=$dir/ready-view.json")
  mkdir -p "$home/config" "$home/data" "$dir/code"
  fm_test_tasks_toml "$home/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  cp -R "$ROOT/bin" "$codebin"
  mv "$codebin/fm-tasks-axi.sh" "$codebin/fm-tasks-axi.real.sh"
  cat > "$codebin/fm-tasks-axi.sh" <<'STUB'
#!/usr/bin/env bash
real="$(dirname "$0")/fm-tasks-axi.real.sh"
case " $* " in
  *" work continuations "*)
    set -o pipefail
    bash "$real" "$@" | tee "$FM_READY_VIEW"
    ;;
  *) exec bash "$real" "$@" ;;
esac
STUB
  chmod +x "$codebin/fm-tasks-axi.sh"
  local WATCH="$codebin/fm-watch.sh"
  touch "$state/.ready-observed"
  printf 'blocked: independent worker signal\n' > "$state/urgent.status"
  append_wake "$state" signal urgent.status 'signal: urgent.status' || fail 'cannot queue the predecessor signal'
  watch_bg "$state" "$dir/fakebin" "$dir/first.out" "${case_env[@]}"
  child=$!
  wait_for_exit "$child" 600 || { reap "$child"; fail 'predecessor watcher did not surface the signal'; }
  [ ! -e "$dir/ready-view.json" ] || fail 'the predecessor already reached ready work'
  FM_HOME="$home" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    ack_stopped_cycle "$state" || fail 'cannot acknowledge the predecessor signal'
  "${case_env[@]}" bash "$ROOT/bin/fm-tasks-axi.sh" add new-work 'Newly queued work' --kind scout || fail 'cannot add the new row'
  append_wake "$state" check unrelated-reminder 'check: unrelated reminder' || fail 'cannot queue a reminder for the successor'
  watch_bg "$state" "$dir/fakebin" "$dir/second.out" "${case_env[@]}"
  child=$!
  # The successor also queries the real backlog. Allow for that I/O under
  # host contention while still checking which watcher cycle sees the row.
  wait_for_exit "$child" 1800 || {
    reap "$child"
    cat "$dir/second.out" >&2
    fail 'successor watcher did not surface the wake'
  }
  local n
  for ((n=0; n<600; n++)); do [ ! -s "$dir/ready-view.json" ] || break; sleep 0.1; done
  jq -e 'any(.tasks[]; .id == "new-work" and .state == "queued")' "$dir/ready-view.json" >/dev/null \
    || fail 'the next process did not observe the queued row alongside the unrelated reminder'
  assert_contains "$(cat "$dir/second.out")" 'check: rearm-resurface' 'the unrelated reminder did not end the successor cycle'
  pass 'a new backlog row reaches ready work in the next watcher process'
}

# A completed worker turn must not wait behind an unrelated slow scan.
test_worker_turn_precedes_slow_scan() {
  local dir home state fakebin codebin child gen i out
  dir=$(make_case turn-before-scan); home="$dir/home"; state="$dir/state"
  fakebin="$dir/fakebin"; codebin="$dir/code/bin"; out="$dir/watch.out"
  mkdir -p "$home/data" "$dir/code"
  cp -R "$ROOT/bin" "$codebin"
  printf '#!/usr/bin/env bash\nsleep 300\n' > "$codebin/fm-inactive-reconcile.sh"
  chmod +x "$codebin/fm-inactive-reconcile.sh"
  printf 'window=test:fm-task\nkind=ship\nharness=claude\nbackend=tmux\nsessions_file=%s\n' "$dir/sessions.jsonl" > "$state/task.meta"
  printf '{"status":"active","session":"%s"}\n' "$dir/session.jsonl" > "$dir/sessions.jsonl"
  printf '%s\n' '{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"La investigación quedó incompleta."}]}}' > "$dir/session.jsonl"
  printf 'resolved: terminó el cálculo\n' > "$state/task.status"
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$state" task)
  "$ROOT/bin/fm-busy-event.sh" apply "$state" task idle --gen "$gen" --source claude-hook --event stop
  : > "$state/task.turn-ended"
  PATH="$fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_FAKE_CREW_STATE='state: idle · source: pane' FM_FAKE_TMUX_WINDOW=test:fm-task FM_FAKE_TMUX_CURRENT_COMMAND=claude \
    FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=600 \
    "$codebin/fm-watch.sh" > "$out" 2>&1 &
  child=$!
  i=0
  while [ "$i" -lt 600 ] && kill -0 "$child" 2>/dev/null; do sleep 0.1; i=$((i+1)); done
  if kill -0 "$child" 2>/dev/null; then
    kill -TERM "$child" 2>/dev/null || true
    wait "$child" 2>/dev/null || true
    pkill -f "$codebin/fm-inactive-reconcile.sh" 2>/dev/null || true
    fail "worker turn waited behind an unrelated scan: $(cat "$out")"
  fi
  wait "$child" 2>/dev/null || true
  grep -F 'worker completed a message without declared status' "$out" >/dev/null \
    || fail "worker turn did not wake the primary: $(cat "$out")"
  pass 'a completed undeclared worker turn precedes slow scans'
}

test_codex_action_repeat_interval() (
  local dir CONFIG STATE SCRIPT_DIR fixture_epoch=1000 owner_kind=codex obligation_batch_reason=''
  dir=$(make_case codex-action-repeat)
  STATE="$dir/state"; CONFIG="$dir/home/config"; SCRIPT_DIR="$dir/probe-bin"
  mkdir -p "$CONFIG" "$SCRIPT_DIR"
  printf '1800\n' > "$CONFIG/codex-primary-action-repeat-seconds"
  printf '123\n' > "$STATE/.lock"
  # shellcheck disable=SC2016 # The fixture reads the exported harness at execution.
  printf '#!/bin/sh\necho asked >> "%s/asked"\nprintf "comm %%s\\n" "$owner_kind"\n' "$dir" > "$SCRIPT_DIR/fm-harness.sh"
  chmod +x "$SCRIPT_DIR/fm-harness.sh"
  # A cap equal to the period isolates the Codex spacing from the general backoff.
  export owner_kind FM_OBLIGATION_SECONDS=300 FM_OBLIGATION_MAX_SECONDS=300
  . "$ROOT/bin/fm-obligation-lib.sh"
  fm_platform_epoch() { printf '%s\n' "$fixture_epoch"; }
  fm_task_notice_paused() { return 1; }
  watch_event_append() { printf '%s\n' "$2" >> "$dir/delivered"; }
  observe() { fm_obligation_observe review primary-action same review '' demo; }
  observe
  fixture_epoch=1300; observe
  fixture_epoch=1600; observe
  [ "$(wc -l < "$dir/delivered")" -eq 1 ] || fail 'repeated an unchanged Codex action too early'
  fm_obligation_observe blocker blocked new blocked
  fixture_epoch=1900; fm_obligation_observe blocker blocked new blocked
  grep -Fxq 'obligation:blocker' "$dir/delivered" || fail 'lost a separate due blocker'
  fixture_epoch=2000; observe
  fixture_epoch=2100; observe
  fixture_epoch=3100; observe
  [ "$(grep -Fxc 'obligation:review' "$dir/delivered")" -eq 2 ] || fail 'lost the later reminder'
  [ "$(wc -l < "$dir/asked")" -eq 1 ] || fail 'asked the same owner for its harness again'
  # A new primary is a new lock owner.
  owner_kind=claude; printf '124\n' > "$STATE/.lock"; fixture_epoch=3400; observe
  [ "$(grep -Fxc 'obligation:review' "$dir/delivered")" -eq 3 ] || fail 'changed Claude reminder timing'
  pass 'Codex review repeats are spaced while blocker and Claude deadlines remain independent'
)

test_primary_action_repeats_until_resolved() (
  local dir home state out sequence generation child i opened
  dir=$(make_case primary-action); home="$dir/home"; state="$dir/state"
  mkdir -p "$home/config" "$home/data"
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" bash "$ROOT/bin/fm-primary-action.sh" open demo check 'run the clean main check' || fail 'action was not recorded'
  grep -F 'primary-action:demo:check' "$state/.wake-queue" >/dev/null || fail 'action was not queued immediately'
  # The fixture starts an ordinary watch even when its runner was started by a handling successor.
  PATH="$dir/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$home/config" \
    FM_WATCH_HANDLING_SUCCESSOR=0 FM_DIAGNOSTICS=0 FM_BUDGETS=0 FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=600 \
    bash "$WATCH" > "$dir/initial-wake.out" 2>&1 &
  child=$!
  trap '[ -z "$child" ] || { kill -TERM "$child" 2>/dev/null || true; wait "$child" 2>/dev/null || true; }' EXIT
  for ((i=0; i<600; i++)); do
    kill -0 "$child" 2>/dev/null || break
    sleep 0.1
  done
  if kill -0 "$child" 2>/dev/null; then fail 'the watcher did not wake for the new action'; fi
  wait "$child" 2>/dev/null || true
  child=
  assert_contains "$(cat "$dir/initial-wake.out")" 'check: rearm-resurface' 'the watcher did not deliver the action wake'
  # shellcheck disable=SC2016 # The child shell expands its own positional arguments.
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$home/config" FM_DIAGNOSTICS=0 \
    bash -c '. "$1"; wake() { printf "%s\n" "$1"; }; obligation_batch_reason=""; primary_action_tick; printf "%s" "$obligation_batch_reason"' _ "$WATCH") || fail 'action observation failed'
  [ -z "$out" ] || fail 'pending initial action was duplicated'
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" bash "$ROOT/bin/fm-wake-drain.sh" > "$dir/drain.out" 2> "$dir/drain.err" || true
  sequence=$(fm_test_single_wake_sequence "$dir/drain.out") || fail 'initial action was not presented'
  generation=$(fm_test_wake_generation "$dir/drain.err")
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" bash "$ROOT/bin/fm-wake-drain.sh" --ack "$sequence" --recovery-generation "$generation" >/dev/null 2>&1 || fail 'action acknowledgement failed'
  opened=$(($(date +%s) - 600))
  printf '%s\n%s\ndemo:check\n' "$opened" "$opened" > "$state/.obligation-action-4-demo-check"
  # shellcheck disable=SC2016 # The child shell expands its own positional arguments.
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$home/config" FM_DIAGNOSTICS=0 \
    bash -c '. "$1"; wake() { printf "%s\n" "$1"; }; obligation_batch_reason=""; primary_action_tick; printf "%s" "$obligation_batch_reason"' _ "$WATCH") || fail 'action reminder failed'
  assert_contains "$out" 'still unattended for' 'unresolved action was not repeated'
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" bash "$ROOT/bin/fm-primary-action.sh" resolve demo check || fail 'action resolution failed'
  # shellcheck disable=SC2016 # The child shell expands its own positional arguments.
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$home/config" FM_DIAGNOSTICS=0 \
    bash -c '. "$1"; obligation_batch_reason=""; primary_action_tick' _ "$WATCH" || fail 'resolved action cleanup failed'
  [ ! -e "$state/.obligation-action-4-demo-check" ] || fail 'resolved action retained its reminder'
  pass 'a primary action wakes immediately and repeats until resolved'
)

# Overdue actions are reminded as one digest row, not one row per action.
test_overdue_primary_actions_share_one_digest() (
  local dir home state out n opened now
  dir=$(make_case primary-action-digest); home="$dir/home"; state="$dir/state"
  mkdir -p "$home/config" "$home/data"
  now=$(date +%s)
  for n in 1 2 3 4 5 6 7; do
    FM_HOME="$home" FM_STATE_OVERRIDE="$state" bash "$ROOT/bin/fm-primary-action.sh" open demo "step$n" "integrate step $n" || fail "action $n was not recorded"
    opened=$((now - 900 + n * 10))
    printf '%s\n%s\ndemo:step%s\n' "$opened" "$opened" "$n" > "$state/.obligation-action-4-demo-step$n"
  done
  # A reminder row from before the digest is superseded by it.
  printf '1\t1\tcheck\tobligation:action-4-demo-step1\tcheck: still unattended for 9 min: legacy row\n' > "$state/.wake-queue"
  # shellcheck disable=SC2016 # The child shell expands its own positional arguments.
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$home/config" FM_DIAGNOSTICS=0 \
    bash -c '. "$1"; wake() { printf "%s\n" "$1"; }; obligation_batch_reason=""; primary_action_tick; printf "%s" "$obligation_batch_reason"' _ "$WATCH") || fail 'digest observation failed'
  assert_contains "$out" '7 actions for the primary, oldest first: demo (step1): integrate step 1' 'the digest does not count and order the actions'
  assert_contains "$out" 'and 2 more' 'the digest does not bound its list'
  [ "$(grep -c 'obligation:primary-actions' "$state/.wake-queue")" -eq 1 ] || fail "the digest was not queued once: $(cat "$state/.wake-queue")"
  ! grep -q 'obligation:action-' "$state/.wake-queue" || fail "an action queued its own reminder: $(cat "$state/.wake-queue")"
  for n in 1 2 3 4 5 6 7; do
    FM_HOME="$home" FM_STATE_OVERRIDE="$state" bash "$ROOT/bin/fm-primary-action.sh" resolve demo "step$n" || fail "action $n was not resolved"
  done
  # shellcheck disable=SC2016 # The child shell expands its own positional arguments.
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$home/config" FM_DIAGNOSTICS=0 PRIMARY_ACTION_PROBED_AT=0 \
    bash -c '. "$1"; obligation_batch_reason=""; primary_action_tick' _ "$WATCH" || fail 'digest cleanup failed'
  [ ! -e "$state/.obligation-primary-actions" ] || fail 'the digest outlived its actions'
  pass 'overdue primary actions share one digest reminder that clears when they are resolved'
)

test_primary_action_alarm_keeps_inherited_text_visible() (
  local dir home state out description now opened utf8 rc
  dir=$(make_case primary-action-utf8); home="$dir/home"; state="$dir/state"
  mkdir -p "$home/config" "$home/data" "$state/primary-actions/demo"
  fm_test_tasks_toml "$home/.tasks.toml"
  printf '# Tasks\n\n## In flight\n\n- [ ] demo - Active action owner (kind: ship)\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  utf8=$(locale -a | awk 'tolower($0) ~ /utf-?8/ {print; exit}')
  [ -n "$utf8" ] || fail 'UTF-8 locale is required for the alarm regression'
  in_home() {
    LC_ALL="$utf8" FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$home/config" \
      FM_DIAGNOSTICS=0 "$@"
  }
  action() { in_home bash "$ROOT/bin/fm-primary-action.sh" "$@"; }
  # shellcheck disable=SC2016 # The watcher path is a child-shell argument.
  tick() { in_home bash -c '. "$1"; obligation_batch_reason=""; primary_action_tick' _ "$WATCH"; }
  # The pre-upgrade writer cut the first byte of é at its 300-byte limit.
  printf 'Verify inherited action \303\n' > "$state/primary-actions/demo/legacy"
  now=$(date +%s); opened=$((now - 7300))
  printf '%s\n%s\ndemo:legacy\n%s\n' "$opened" "$opened" "$((opened + 300))" > "$state/.obligation-action-4-demo-legacy"
  tick || fail 'the watcher could not observe the inherited action'
  [ -f "$state/.primary-action-code-red" ] || fail 'an action older than two hours did not raise the alarm'
  rc=0
  # shellcheck disable=SC2016 # The Stop helper is sourced in the child.
  out=$(in_home bash -c 'STATE=$2; CONFIG=$FM_HOME/config; SCRIPT_DIR=${1%/*}; . "$1"; fm_primary_backlog_stop 0' _ \
    "$ROOT/bin/fm-primary-wake-lib.sh" "$state" 2>&1) || rc=$?
  [ "$rc" = 2 ] || fail 'a valid primary-action alarm failed to block Stop'
  assert_contains "$out" 'settle the overdue primary-action batch' 'Stop did not identify the active alarm'
  out=$(action pending) || fail 'cannot read the live primary-action inventory'
  assert_contains "$out" $'eligible\ttask=demo\tkey=legacy' 'the action sustaining the alarm is missing from pending'
  printf '%s\n' "$out" | python3 -c 'import sys; sys.stdin.buffer.read().decode("utf-8")' || fail 'legacy inventory contains invalid UTF-8'
  out=$(utf8=C action pending) || fail 'cannot read the action inventory in the byte locale'
  assert_contains "$out" $'eligible\ttask=demo\tkey=legacy' 'the byte locale lost the legacy action'
  printf '%s\n' "$out" | python3 -c 'import sys; sys.stdin.buffer.read().decode("utf-8")' || fail 'the byte locale exposed invalid UTF-8'
  description=$(python3 -c 'print("a" * 299 + "é")')
  action open demo fresh "$description" || fail 'cannot open an action at the UTF-8 boundary'
  python3 -c 'import sys; from pathlib import Path; assert Path(sys.argv[1]).read_bytes() == b"a" * 299 + b"\n"' \
    "$state/primary-actions/demo/fresh" || fail 'the action writer split a character at its byte limit'
  action resolve demo legacy --evidence 'Verified inherited action' >/dev/null || fail 'cannot settle the inherited action'
  tick || fail 'the watcher could not recheck the alarm'
  [ ! -e "$state/.primary-action-code-red" ] || fail 'the alarm outlived the action keeping it active'
  assert_contains "$(cat "$state/primary-actions/demo/.settled-legacy")" 'Verified inherited action' 'legacy cleanup lost the receipt'
  pass 'the inventory exposes the action behind a valid alarm and the watcher clears it after verified resolution'
)

test_finished_task_closes_action() (
  local dir home state owner entry action_key
  dir=$(make_case finished-action); home="$dir/home"; state="$dir/state"
  mkdir -p "$home/config" "$home/data"
  fm_test_tasks_toml "$home/.tasks.toml"
  printf '## In flight\n\n- [ ] active - Ready for integration (kind: ship)\n\n## Queued\n\n## Done\n\n- [x] demo - Finished (kind: ship) (done 2026-11-25)\n' > "$home/data/backlog.md"
  printf 'kind=ship\n' > "$state/demo.meta"
  printf 'done: completed\n' > "$state/demo.status"
  cat > "$home/data/done-archive.md" <<'ARCHIVE'
- [x] archived-one - First archived delivery (done 2026-11-25)
- [x] archived-two - Second archived delivery (done 2026-11-25)
- [x] archived-three - Third archived delivery (done 2026-11-25)
- [x] active - Earlier occurrence of the current active task (done 2026-11-25)
ARCHIVE
  for owner in archived-one archived-two archived-three; do
    printf 'kind=ship\n' > "$state/$owner.meta"
    printf 'park_phase=stopping\n' > "$state/$owner.parked"
    printf 'done: completed\n' > "$state/$owner.status"
  done
  printf 'needs-decision: obsolete question\n' > "$state/archived-three.status"
  for entry in archived-one:first archived-one:second archived-two:third archived-three:fourth; do
    FM_HOME="$home" FM_STATE_OVERRIDE="$state" bash "$ROOT/bin/fm-primary-action.sh" \
      open "${entry%:*}" "${entry#*:}" 'Follow up on the archived task' || fail 'cannot open an archived action'
    rm -f -- "$state/primary-actions/${entry%:*}/.live-${entry#*:}"
  done
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" bash "$ROOT/bin/fm-primary-action.sh" open demo interface 'restore the profile after the fix lands' || fail 'cannot open action'
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" bash "$ROOT/bin/fm-primary-action.sh" open demo dispatch-internal-1-1 'Retry dispatch' || fail 'cannot open obsolete dispatch action'
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" bash "$ROOT/bin/fm-primary-action.sh" open active integrate 'integrate result' || fail 'cannot open active action'
  # The opening notice was already consumed before the task closed.
  rm -f -- "$state/.wake-queue"
  printf '1\n1\ndemo:interface\n' > "$state/.obligation-action-4-demo-interface"
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$home/config" FM_DIAGNOSTICS=0 \
    bash -c '. "$1"; obligation_batch_reason=""; primary_action_tick' _ "$WATCH" || fail 'action scan failed'
  [ -e "$state/primary-actions/demo/interface" ] || fail 'closure discarded an action needed after the fix'
  [ ! -e "$state/primary-actions/demo/dispatch-internal-1-1" ] || fail 'completed task retained obsolete dispatch action'
  assert_contains "$(cat "$state/.wake-queue")" 'restore the profile after the fix lands' 'closure did not publish a fresh notice'
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$home/config" FM_DIAGNOSTICS=0 \
    bash -c '. "$1"; watch_queued_event_actionable check primary-action:demo:interface "check: action for the primary: demo (interface): restore the profile after the fix lands"' _ "$WATCH" || fail 'closure made the action notice unactionable'

  for entry in archived-one:first archived-one:second archived-two:third archived-three:fourth; do
    owner=${entry%:*}; action_key=${entry#*:}
    [ ! -e "$state/primary-actions/$owner/$action_key" ] || fail "archived action stayed open: $entry"
    assert_contains "$(cat "$state/primary-actions/$owner/.settled-$action_key")" 'Verified closed' "archived action lost its receipt: $entry"
    [ -f "$state/$owner.parked" ] || fail "action reconciliation altered a worker endpoint: $owner"
  done
  [ -e "$state/primary-actions/active/integrate" ] || fail 'in-flight task lost its action'
  printf '## In flight\n\n- [ ] active - Ready for integration (kind: ship)\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  printf '%s\n' '- [x] demo - Finished (done 2026-11-25)' >> "$home/data/done-archive.md"
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$home/config" FM_DIAGNOSTICS=0 \
    bash -c '. "$1"; obligation_batch_reason=""; primary_action_tick' _ "$WATCH" || fail 'archive scan failed'
  [ -e "$state/primary-actions/demo/interface" ] || fail 'archival discarded the still-open action'
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" bash "$ROOT/bin/fm-primary-action.sh" resolve demo interface --evidence 'Profile restored and admission verified' >/dev/null || fail 'cannot resolve action'
  [ ! -e "$state/primary-actions/demo/.live-interface" ] || fail 'resolution retained live protection'
  pass 'closed tasks retain live actions while archived legacy actions close'
)
if [ "${FM_TEST_FINISHED_ACTION_ONLY:-0}" = 1 ]; then
  test_finished_task_closes_action
  exit 0
fi
test_worker_wait_deadline_survives_restart() {
  local dir home before output seq gen
  dir=$(make_case worker-wait-deadline)
  home="$dir/home"
  local -a case_env=(env "FM_HOME=$home" "FM_STATE_OVERRIDE=$dir/state" "FM_CONFIG_OVERRIDE=$home/config" FM_DIAGNOSTICS=0)
  mkdir -p "$home/config" "$home/data"
  printf 'kind=scout\n' > "$dir/state/waiter.meta"
  printf 'kind=scout\n' > "$dir/state/dependency.meta"
  "${case_env[@]}" bash "$ROOT/bin/fm-task-status.sh" waiter paused 'Waiting on validation [wait-task=dependency]' --key validation || fail 'cannot declare a wait'
  before=$(sed -n 's/.*\[at=\([0-9]*\)\].*/\1/p' "$dir/state/waiter.status")
  wait_deadline_round() {
    # shellcheck disable=SC2016 # Expanded by the inner shell.
    "${case_env[@]}" "FM_OBLIGATION_SECONDS=${3:-10}" bash -c '
      . "$1"
      obligation_now=$2
      pause_backlog_hold() { return 0; }
      wake() { printf "%s\n" "$1"; }
      if [ "$3" = interrupted ]; then
        fm_wake_commit_worker_deadline_locked() { return 1; }
      fi
      paused_until_resume copy:worker waiter "$(status_declared_wait_line "$STATE/waiter.status")"
    ' _ "$WATCH" "$1" "${2:-normal}"
  }
  output=$(wait_deadline_round "$((before + 9))") || fail 'cannot observe the initial wait'
  [ -z "$output" ] || fail 'the wait expired early'
  printf 'note [at=%s]: validation is still pending\n' "$((before + 9))" >> "$dir/state/waiter.status"
  printf '%s\nExplicit pause\n' "$((before + 9))" > "$dir/state/.pause-general"
  output=$(wait_deadline_round "$((before + 10))") || fail 'cannot observe a fleet-paused wait'
  [ -z "$output" ] || fail 'a fleet-paused wait raised an alert'
  rm -f -- "$dir/state/.pause-general"
  if wait_deadline_round "$((before + 10))" interrupted 120; then fail 'the receipt interruption should propagate'; fi
  output=$("${case_env[@]}" bash "$ROOT/bin/fm-wake-drain.sh" 2> "$dir/drain.err") || true
  assert_contains "$output" 'primary must review the unresolved wait for waiter' 'unresolved dependency lost its deadline after restart'
  seq=$(awk -F '\t' '$4 == "obligation:wait-waiter" {print $2}' "$dir/state/.wake-queue")
  [[ $seq =~ ^[0-9]+$ ]] || fail 'expected exactly one durable expiration after the note'
  gen=$(fm_test_wake_generation "$dir/drain.err")
  "${case_env[@]}" bash "$ROOT/bin/fm-wake-drain.sh" --ack "$seq" --recovery-generation "$gen" >/dev/null 2>&1 || fail 'cannot acknowledge the wait deadline'
  output=$(wait_deadline_round "$((before + 120))") || fail 'cannot recheck the wait'
  [ -z "$output" ] || fail 'restart repeated the same expiration'
  ! grep -Fq obligation:wait-waiter "$dir/state/.wake-queue" || fail 'restart repeated the acknowledged expiration'
  [ ! -d "$dir/state/waiter.inbox" ] || fail 'deadline tried to resume an unresolved dependency'
  "${case_env[@]}" bash "$ROOT/bin/fm-task-status.sh" waiter resolved 'Validation wait cleared' --key validation || fail 'cannot resolve wait'
  printf 'note: validation finished\n' >> "$dir/state/waiter.status"
  output=$(wait_deadline_round "$((before + 240))") || fail 'cannot observe the resolved wait'
  [ -z "$output" ] || fail 'a note revived the resolved wait'
  # shellcheck disable=SC2016 # Expanded by the inner shell.
  "${case_env[@]}" bash -c '. "$1"; ! watch_queued_event_actionable check obligation:wait-waiter expired' _ "$WATCH" || fail 'resolved wait still wakes the primary'
  pass 'notes preserve a dependency wait through fleet pause and restart, and resolution retires the notice'
}

test_paused_and_resolved_work_deadlines() {
  local dir home output
  dir=$(make_case active-work-deadline)
  home="$dir/home"
  local -a case_env=(env "FM_HOME=$home" "FM_STATE_OVERRIDE=$dir/state" "FM_CONFIG_OVERRIDE=$home/config"
    FM_DIAGNOSTICS=0 FM_WORK_DEADLINE_SECONDS=30)
  mkdir -p "$home/config" "$home/data"
  printf 'kind=scout\n' > "$dir/state/active.meta"
  printf 'kind=scout\n' > "$dir/state/finished.meta"
  printf 'working [at=1000]: retained work\n' > "$dir/state/active.status"
  printf 'working [at=1000]: retained work\ndone [at=1010]: report ready\n' > "$dir/state/finished.status"
  printf '1011\nExplicit pause\n' > "$dir/state/.pause-general"
  work_deadline_round() {
    # shellcheck disable=SC2016 # Expanded by the inner shell.
    "${case_env[@]}" bash -c '
      . "$1"
      fm_platform_epoch() { printf "1030\n"; }
      wake() { printf "%s\n" "$1"; }
      obligation_status_tick
    ' _ "$WATCH"
  }
  output=$(work_deadline_round) || fail 'cannot observe paused work'
  [ -z "$output" ] || fail 'explicitly paused work raised an alert'
  rm -f -- "$dir/state/.pause-general"
  output=$(work_deadline_round) || fail 'cannot observe work after the pause'
  assert_contains "$output" 'verify the next step or prerequisite for active' 'retained work had no deadline after the pause'
  assert_not_contains "$output" 'for finished' 'completed work woke the primary'
  grep -Fxq 'working [at=1000]: retained work' "$dir/state/active.status" || fail 'deadline changed active work'
  pass 'an explicit fleet pause suppresses expiration, and completed work stays complete'
}

test_worker_note_preserves_work_deadline() {
  local dir state output
  dir=$(make_case work-note-deadline); state="$dir/state"
  local -a case_env=(env "FM_HOME=$dir/home" "FM_STATE_OVERRIDE=$state" "FM_CONFIG_OVERRIDE=$dir/home/config"
    FM_DIAGNOSTICS=0 FM_WORK_DEADLINE_SECONDS=30)
  mkdir -p "$dir/home/config" "$dir/home/data"
  printf 'kind=scout\n' > "$state/active.meta"
  printf 'working [at=1000]: retained work\n' > "$state/active.status"
  work_note_round() {
    # shellcheck disable=SC2016 # Expanded by the inner shell.
    "${case_env[@]}" bash -c '
      . "$1"
      fm_platform_epoch() { printf "%s\n" "$now"; }
      wake() { printf "%s\n" "$1"; }
      now=$2
      obligation_status_tick
    ' _ "$WATCH" "$1"
  }
  output=$(work_note_round 1010) || fail 'cannot observe active work'
  [ -z "$output" ] || fail 'active work alerted before its deadline'
  printf 'note [at=1020]: intermediate result\n' >> "$state/active.status"
  output=$(work_note_round 1029) || fail 'cannot observe an active worker after its note'
  [ -z "$output" ] || fail 'an informational note caused an early alert'
  output=$(work_note_round 1030) || fail 'cannot observe the original deadline after a note'
  assert_contains "$output" 'verify the next step or prerequisite for active' 'an informational note cleared the original deadline'
  output=$("${case_env[@]}" bash "$ROOT/bin/fm-wake-drain.sh" 2>&1) || fail 'cannot drain the deadline'
  assert_contains "$output" 'verify the next step or prerequisite for active' 'the queued deadline did not reach the primary'
  output=$(work_note_round 1031) || fail 'cannot reobserve work after restart'
  [ -z "$output" ] || fail 'restart duplicated the deadline'
  [ "$(grep -cF 'obligation:work-active' "$state/.wake-queue")" = 1 ] || fail 'restart did not retain exactly one deadline notice'
  printf 'done [at=1032]: report ready\nnote [at=1033]: delivery details\n' >> "$state/active.status"
  output=$(work_note_round 1060) || fail 'cannot observe finished work'
  [ -z "$output" ] || fail 'an informational note revived finished work'
  output=$("${case_env[@]}" bash "$ROOT/bin/fm-wake-drain.sh" 2>&1) || fail 'cannot drain after completion'
  assert_not_contains "$output" 'verify the next step or prerequisite for active' 'the completed deadline remained actionable'
  pass 'informational notes preserve the original active deadline and keep completed work complete'
}

test_action_deadline_recovers_interrupted_publication() {
  local dir home state output seq gen
  dir=$(make_case action-deadline-recovery); state="$dir/state"
  home="$dir/home"
  local -a case_env=(env "FM_HOME=$home" "FM_STATE_OVERRIDE=$state" "FM_CONFIG_OVERRIDE=$home/config"
    FM_DIAGNOSTICS=0 FM_OBLIGATION_SECONDS=300)
  mkdir -p "$home/config" "$home/data"
  "${case_env[@]}" bash "$ROOT/bin/fm-primary-action.sh" open demo fix 'Verify the retained operation' || fail 'cannot open the action'
  printf '1\n1\ndemo:fix\n' > "$state/.obligation-action-4-demo-fix"
  # shellcheck disable=SC2016 # Expanded by the inner shell.
  if "${case_env[@]}" bash -c '
    . "$1"
    obligation_batch_reason=""
    fm_wake_commit_action_digest_locked() { return 1; }
    primary_action_tick
  ' _ "$WATCH"; then fail 'the receipt interruption should propagate'; fi
  output=$("${case_env[@]}" bash "$ROOT/bin/fm-wake-drain.sh" 2> "$dir/drain.err") || true
  seq=$(awk -F '\t' '$4 == "obligation:primary-actions" {print $2}' "$state/.wake-queue")
  [ -n "$seq" ] || fail 'interrupted publication lost the actionable wake'
  assert_contains "$output" 'Verify the retained operation' 'deadline did not reach the owning primary'
  gen=$(fm_test_wake_generation "$dir/drain.err")
  "${case_env[@]}" bash "$ROOT/bin/fm-wake-drain.sh" --ack "$seq" --recovery-generation "$gen" >/dev/null 2>&1 || fail 'cannot acknowledge the deadline'
  # shellcheck disable=SC2016 # Expanded by the inner shell.
  "${case_env[@]}" bash -c '. "$1"; obligation_batch_reason=""; primary_action_tick' _ "$WATCH" || fail 'cannot recover the receipt'
  ! grep -Fq obligation:primary-actions "$state/.wake-queue" || fail 'restart reproduced the acknowledged reminder'
  output=$("${case_env[@]}" bash "$ROOT/bin/fm-primary-action.sh" pending) || fail 'cannot inspect retained actions'
  assert_contains "$output" 'deadline=' 'the primary action lost its first deadline'
  assert_contains "$output" 'Verify the retained operation' 'an acknowledged expiration closed the work'
  pass 'a primary action survives restart after enqueue and acknowledgement without repeating the expiration'
}

test_watch_probes_reuse_across_processes() {
  local dir home state stamp date_text trace
  local -a case_env
  dir=$(make_case watch-probe-reuse)
  home="$dir/home"; state="$dir/state"; trace="$dir/probes"
  case_env=(env "FM_HOME=$home" "FM_STATE_OVERRIDE=$state" "FM_CONFIG_OVERRIDE=$home/config"
    "FM_DATA_OVERRIDE=$home/data" FM_DIAGNOSTICS=0 FM_OBLIGATION_SECONDS=60)
  mkdir -p "$home/config" "$home/data"
  fm_test_tasks_toml "$home/.tasks.toml"
  printf '## In flight\n\n- [ ] action - Owner (kind: scout)\n- [ ] action-other - Other owner (kind: scout)\n- [ ] waiter - Dated wait (kind: scout)\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  stamp=$(date +%s)
  date_text=$(python3 -c 'import datetime,sys; print(datetime.datetime.fromtimestamp(int(sys.argv[1]), datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))' "$((stamp + 60))")
  "${case_env[@]}" bash "$ROOT/bin/fm-primary-action.sh" open action review 'Review the report' || fail 'cannot publish the primary action'
  printf '%s\n%s\naction:review\n%s\n' "$stamp" "$stamp" "$((stamp + 60))" > "$state/.obligation-action-6-action-review"
  "${case_env[@]}" bash "$ROOT/bin/fm-primary-action.sh" open action-other review 'Review the other report' || fail 'cannot publish the second action'
  printf '%s\n%s\naction-other:review\n%s\n' "$stamp" "$stamp" "$((stamp + 60))" > "$state/.obligation-action-12-action-other-review"
  printf 'kind=scout\nbackend=tmux\nwindow=test:waiter\n' > "$state/waiter.meta"
  printf 'paused [at=%s]: waiting until %s\n' "$stamp" "$date_text" > "$state/waiter.status"
  round() {
    # shellcheck disable=SC2016 # The inner shell uses its own arguments.
    "${case_env[@]}" bash -uc '
      . "$1"
      test_epoch=$2 trace=$3
      fm_platform_epoch() { printf "%s\n" "$test_epoch"; }
      fm_epoch_seconds_to() { printf -v "$1" "%s" "$test_epoch"; }
      fm_backend_target_of_meta() {
        printf "wait\n" >> "$trace"
        printf -v "$2" "%s" "test:waiter"
      }
      fm_primary_action_description() {
        printf "action\n" >> "$trace"
        IFS= read -r "$2" < "$1"
      }
      fm_watch_backlog_wait_prefill() {
        printf "backlog\n" >> "$trace"
        printf "action=1\naction-other=1\nwaiter=1\n"
      }
      pause_operation_start() { printf "resume %s\n" "$1" >> "$trace"; }
      obligation_batch_reason=""
      dependency_remote_waits=()
      task_waits_tick && primary_action_tick
    ' _ "$WATCH" "$1" "$trace"
  }
  round "$stamp" || fail 'initial watcher probes failed'
  assert_equals $'wait\nbacklog\naction\naction' "$(cat "$trace")" 'cold process did not observe all three inputs'
  : > "$trace"
  round "$((stamp + 1))" || fail 'successor watcher probes failed'
  [ ! -s "$trace" ] || fail "unchanged inputs were re-evaluated: $(cat "$trace")"
  printf '\n' >> "$home/data/backlog.md"
  round "$((stamp + 59))" || fail 'changed backlog watcher probes failed'
  assert_equals backlog "$(cat "$trace")" 'the changed backlog did not refresh its wait states independently of unchanged tasks'
  : > "$trace"
  round "$((stamp + 60))" || fail 'deadline watcher probes failed'
  assert_contains "$(cat "$trace")" 'resume waiter' 'dated wait was delayed by an unchanged input'
  grep -qF 'obligation:primary-actions' "$state/.wake-queue" || fail 'unchanged primary action lost its reminder at the deadline'
  pass 'successor processes reuse stable observations, recheck exact deadlines and invalidate changed backlog inputs'
}

test_work_deadlines() {
  test_worker_wait_deadline_survives_restart
  test_paused_and_resolved_work_deadlines
  test_worker_note_preserves_work_deadline
  test_action_deadline_recovers_interrupted_publication
}

if [ -n "${FM_TEST_ONLY:-}" ]; then
  "$FM_TEST_ONLY"
  exit $?
fi
test_progress_reminders_only_wake_at_the_round
test_obligation_reminder_replaces_queued_rows
test_backlog_wait_states_read_in_one_listing
test_primary_actions_stay_due_during_worker_waits
test_parked_worker_waits_for_the_named_prerequisite
test_local_review_releases_only_its_exact_delivery
test_completed_codex_turn_is_one_review

if [ "${FM_TEST_PRIMARY_ACTION_ONLY:-0}" = 1 ]; then
  test_codex_action_repeat_interval
  test_primary_action_repeats_until_resolved
  test_overdue_primary_actions_share_one_digest
  test_finished_task_closes_action
  exit 0
fi
if [ "${FM_TEST_READY_RESULT_ONLY:-0}" = 1 ]; then
  test_ready_result_reminded_until_integrated
  exit 0
fi
test_state_residue_sweep
test_finished_task_closes_action
test_codex_action_repeat_interval
test_primary_action_repeats_until_resolved
test_overdue_primary_actions_share_one_digest
test_primary_action_alarm_keeps_inherited_text_visible
test_work_deadlines
test_watch_probes_reuse_across_processes
test_upgraded_queue_batches_due_holds
test_uncovered_implementation_wait
test_ready_work_wakes_once
test_ready_result_reminded_until_integrated
test_auto_land_lands_ready_yolo_results
test_auto_land_honors_review_through_fast_forward
test_auto_land_honors_review_through_fast_forward race
test_ready_result_reuses_its_acceptance_verdict
test_handling_successor_does_not_go_blind
test_handling_successor_resurfaces_a_row_appended_during_startup
test_queued_check_row_resurfaces_before_scanners
test_relay_result_handoff
test_relay_work_precedes_a_resurfaced_row
test_overdue_ready_pass_runs_before_a_resurfaced_row
test_new_backlog_row_reaches_next_watcher
test_worker_turn_precedes_slow_scan
test_ready_work_between_checks
test_changed_detail_preserves_independent_work
test_status_wake_keeps_rearm_work_moving
test_task_job_dispatch_continuity wake || exit $?
test_task_job_dispatch_continuity cleanup || exit $?
test_pending_job_redeclared_pause || exit $?
test_live_job_wait_reminds_once || exit $?
