#!/usr/bin/env bash
# Tests for bounded foreground watcher checkpoints used by Codex supervision.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

CHECKPOINT="$ROOT/bin/fm-watch-checkpoint.sh"
TMP_ROOT=$(fm_test_tmproot fm-watch-checkpoint)

make_home() {
  local name=$1 home
  home="$TMP_ROOT/$name"
  mkdir -p "$home/state" "$home/data" "$home/config"
  printf '%s\n' "$home"
}

wait_for_checkpoint_lock() {
  local home=$1 pid=$2 i=0
  while [ "$i" -lt 400 ] && is_live_non_zombie "$pid"; do
    if [ -s "$home/state/.watch.lock/pid" ] \
      && [ -e "$home/state/.last-watcher-beat" ]; then
      return 0
    fi
    sleep 0.05
    i=$((i + 1))
  done
  return 1
}

test_quiet_checkpoint_exits_124_cleanly() {
  local home out err status
  home=$(make_home quiet)
  out="$home/out.txt"
  err="$home/err.txt"
  status=0
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 "$CHECKPOINT" --seconds 1 >"$out" 2>"$err" || status=$?
  expect_code 124 "$status" "quiet checkpoint exit"
  assert_contains "$(cat "$out")" "checkpoint: no actionable wake within 1s" "quiet checkpoint line missing"
  assert_absent "$home/state/.watch.lock/pid" "watch lock pid survived quiet checkpoint timeout"
  pass "quiet checkpoint exits 124 with a clean checkpoint line and no live lock"
}

test_checkpoint_during_recovery_releases_its_startup_lock() {
  (
    local home owner checkpoint i status=0
    home=$(make_home interrupted-recovery)
    export FM_HOME="$home" FM_POLL=1 FM_CHECK_INTERVAL=999999
    (
      # shellcheck source=/dev/null # The wake-lock owner has its own lint root.
      . "$ROOT/bin/fm-wake-lib.sh"
      fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || exit 1
      trap 'fm_lock_release "$FM_WAKE_QUEUE_LOCK"' EXIT
      trap 'exit 0' TERM
      touch "$home/queue-locked"
      while :; do sleep 0.1; done
    ) &
    owner=$!
    trap 'kill -TERM "$owner" 2>/dev/null || true; wait "$owner" 2>/dev/null || true' EXIT
    i=0
    until [ -f "$home/queue-locked" ]; do
      [ "$i" -lt 120 ] || fail "fixture did not hold the wake queue lock"
      sleep 0.1
      i=$((i + 1))
    done
    "$CHECKPOINT" --seconds 10 > "$home/out" 2>&1 &
    checkpoint=$!
    i=0
    until [ -s "$home/state/.watch.lock/pid" ]; do
      [ "$i" -lt 120 ] || fail "checkpoint never acquired its startup lock"
      sleep 0.1
      i=$((i + 1))
    done
    assert_absent "$home/state/.last-watcher-beat" "fixture did not stop watcher in initial recovery"
    wait "$checkpoint" || status=$?
    expect_code 124 "$status" "checkpoint expired while initializing recovery"
    assert_absent "$home/state/.watch.lock/pid" "checkpoint leaked its startup watcher lock"
  ) || fail "checkpoint interrupted during startup recovery"
  pass "checkpoint releases its watcher lock when interrupted during startup recovery"
}

test_perl_timeout_fallback_honors_cleanup_bound_before_escalating() {
  local home fallback_bin tool tool_path status watcher_pid
  home=$(make_home perl-fallback)
  fallback_bin="$home/fallback-bin"
  mkdir -p "$home/root/bin" "$fallback_bin"
  cp "$CHECKPOINT" "$home/root/bin/fm-watch-checkpoint.sh"
  cp "$ROOT/bin/fm-supervision-engine-lib.sh" "$home/root/bin/fm-supervision-engine-lib.sh"
  for tool in bash date dirname mktemp rm perl grep cat; do
    tool_path=$(command -v "$tool") || fail "could not locate $tool for the Perl fallback fixture"
    ln -s "$tool_path" "$fallback_bin/$tool"
  done
  cat > "$home/root/bin/fm-watch.sh" <<'PL'
#!/usr/bin/env perl
use strict;
use warnings;
$SIG{INT} = 'IGNORE';
open my $pid_file, '>', "$ENV{FM_HOME}/watcher.pid" or die "open pid file: $!";
printf {$pid_file} "%s\n", $$;
close $pid_file;
sleep 7;
open my $cleanup_file, '>', "$ENV{FM_HOME}/cleanup-reached" or die "open cleanup marker: $!";
print {$cleanup_file} "reached\n";
close $cleanup_file;
END {
  if (open my $exit_file, '>', "$ENV{FM_HOME}/natural-exit") {
    print {$exit_file} "natural\n";
  }
}
sleep 20;
PL
  chmod +x "$home/root/bin/fm-watch-checkpoint.sh" "$home/root/bin/fm-watch.sh"

  status=0
  PATH="$fallback_bin" FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_WATCHER_CLEANUP_LOCK_BOUND=8 \
    "$home/root/bin/fm-watch-checkpoint.sh" --seconds 1 >"$home/out.txt" 2>"$home/err.txt" || status=$?

  expect_code 124 "$status" "Perl fallback checkpoint exit"
  assert_contains "$(cat "$home/out.txt")" "checkpoint: no actionable wake within 1s" \
    "Perl fallback did not return a quiet checkpoint"
  [ -e "$home/cleanup-reached" ] || fail "the Perl fallback killed the watcher before its 8-second cleanup bound"
  [ ! -e "$home/natural-exit" ] || fail "the INT-ignoring watcher exited naturally instead of being killed"
  [ -s "$home/watcher.pid" ] || fail "the INT-ignoring watcher did not start"
  watcher_pid=$(cat "$home/watcher.pid")
  if kill -0 "$watcher_pid" 2>/dev/null; then
    fail "the INT-ignoring watcher survived the Perl fallback escalation"
  fi
  pass "Perl fallback honors the cleanup bound before escalating an INT-ignoring direct watcher"
}

test_announced_recovery_is_not_reannounced_by_next_checkpoint() {
  local home out err status marker
  home=$(make_home announced-recovery)
  out="$home/out.txt"
  err="$home/err.txt"
  append_wake "$home/state" check buried 'check: unacknowledged durable wake' \
    || fail "could not append the unacknowledged durable wake"

  status=0
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
    "$CHECKPOINT" --seconds 5 >"$out" 2>"$err" || status=$?
  expect_code 0 "$status" "first recovery checkpoint exit"
  assert_contains "$(cat "$out")" "check: rearm-resurface" \
    "first checkpoint did not announce the pending recovery"
  marker=$(cat "$home/state/.watcher-down")
  case "$marker" in
    announced:downtime:*) ;;
    *) fail "first checkpoint did not leave an announced generation: $marker" ;;
  esac
  [ -s "$home/state/.wake-queue" ] \
    || fail "durable wake did not stay unacknowledged after the announcement"

  status=0
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
    "$CHECKPOINT" --seconds 1 >"$out" 2>"$err" || status=$?

  expect_code 124 "$status" "announced recovery checkpoint exit"
  assert_contains "$(cat "$out")" "checkpoint: no actionable wake within 1s" \
    "announced recovery checkpoint did not supervise for its bound"
  assert_not_contains "$(cat "$out")" "check: rearm-resurface" \
    "announced recovery was reannounced by the next checkpoint"
  [ "$(cat "$home/state/.watcher-down")" = "$marker" ] \
    || fail "announced recovery checkpoint changed the outstanding generation"
  grep "$(printf '\tcheck\tburied\tcheck: unacknowledged durable wake')" \
    "$home/state/.wake-queue" >/dev/null \
    || fail "unacknowledged durable wake was not retained"
  pass "an announced recovery is not reannounced by the next foreground checkpoint"
}

test_never_announced_recovery_without_eligible_row_stays_quiet() {
  local home out err status
  home=$(make_home pending-recovery)
  out="$home/out.txt"
  err="$home/err.txt"
  printf 'pending:downtime:unreported.1.aaa\n' > "$home/state/.watcher-down"

  status=0
  # This case tests recovery state after initialization, not startup speed.
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
    "$CHECKPOINT" --seconds 8 >"$out" 2>"$err" || status=$?

  expect_code 124 "$status" "recovery without an eligible row checkpoint exit"
  assert_not_contains "$(cat "$out")" 'check: rearm-resurface' \
    "recovery without an eligible row was announced"
  [ "$(cat "$home/state/.watcher-down")" = 'announced:downtime:unreported.1.aaa' ] \
    || fail "recovery without an eligible row did not retain its announced generation"
  pass "recovery without an eligible row is announced internally but produces no rearm wake"
}

test_queue_append_during_checkpoint_still_resurfaces() {
  local home out err status checkpoint_pid
  home=$(make_home queue-append)
  out="$home/out.txt"
  err="$home/err.txt"

  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
    "$CHECKPOINT" --seconds 30 >"$out" 2>"$err" &
  checkpoint_pid=$!
  wait_for_checkpoint_lock "$home" "$checkpoint_pid" || {
    kill "$checkpoint_pid" 2>/dev/null || true
    wait "$checkpoint_pid" 2>/dev/null || true
    fail "queue-append checkpoint did not take the watcher lock"
  }
  append_wake "$home/state" check concurrent 'check: appended during checkpoint' \
    || fail "could not append a durable wake during the checkpoint"
  status=0
  wait "$checkpoint_pid" || status=$?

  expect_code 0 "$status" "queue-append checkpoint exit"
  assert_contains "$(cat "$out")" "check: rearm-resurface" \
    "queue append during checkpoint did not resurface"
  grep "$(printf '\tcheck\tconcurrent\tcheck: appended during checkpoint')" \
    "$home/state/.wake-queue" >/dev/null \
    || fail "queue append was not retained durably after checkpoint recovery"
  pass "a queue append during a foreground checkpoint still resurfaces"
}

test_signal_passes_through_and_exits_zero() {
  local home out err status drained checkpoint_pid
  home=$(make_home signal)
  out="$home/out.txt"
  err="$home/err.txt"
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
    "$CHECKPOINT" --seconds 30 >"$out" 2>"$err" &
  checkpoint_pid=$!
  wait_for_checkpoint_lock "$home" "$checkpoint_pid" || {
    kill "$checkpoint_pid" 2>/dev/null || true
    wait "$checkpoint_pid" 2>/dev/null || true
    fail "signal checkpoint did not take the watcher lock: $(cat "$out" "$err")"
  }
  printf 'done: synthetic wake\n' > "$home/state/demo.status"
  status=0
  wait "$checkpoint_pid" || status=$?
  expect_code 0 "$status" "signal checkpoint exit: $(cat "$out" "$err")"
  assert_contains "$(cat "$out")" "signal:" "signal wake was not passed through"
  drained=$(FM_HOME="$home" "$ROOT/bin/fm-wake-drain.sh")
  assert_contains "$drained" $'\tsignal\tdemo.status\t' "signal wake was not queued durably"
  pass "checkpoint passes through a real watcher wake and leaves the queue for drain"
}

test_registered_check_uses_preserved_watcher_environment() {
  local home out err status
  home=$(make_home check-env)
  out="$home/out.txt"
  err="$home/err.txt"
  cat > "$home/state/env-check.check.sh" <<'SH'
#!/usr/bin/env bash
printf 'env check fired with FM_CHECK_INTERVAL=%s\n' "${FM_CHECK_INTERVAL:-missing}"
SH
  chmod 0700 "$home/state/env-check.check.sh"
  FM_HOME="$home" "$ROOT/bin/fm-check-register.sh" env-check >/dev/null \
    || fail "could not register checkpoint custom check"
  status=0
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=1 \
    "$CHECKPOINT" --seconds 30 >"$out" 2>"$err" || status=$?
  expect_code 0 "$status" "check checkpoint exit: $(cat "$out" "$err")"
  assert_contains "$(cat "$out")" "check:" "check wake was not passed through"
  assert_contains "$(cat "$out")" "FM_CHECK_INTERVAL=1" "watcher environment was not preserved"
  pass "checkpoint preserves watcher environment for registered custom checks"
}

test_existing_singleton_watcher_is_not_success() {
  local home out err status
  home=$(make_home singleton)
  out="$home/out.txt"
  err="$home/err.txt"
  mkdir "$home/state/.watch.lock"
  printf '%s\n' "$$" > "$home/state/.watch.lock/pid"
  status=0
  FM_HOME="$home" FM_GUARD_GRACE=300 "$CHECKPOINT" --seconds 5 >"$out" 2>"$err" || status=$?
  expect_code 1 "$status" "singleton checkpoint exit"
  assert_contains "$(cat "$out")" "watcher: already running" "singleton watcher output was not passed through"
  assert_contains "$(cat "$err")" "outside this foreground checkpoint" "singleton watcher failure was not explained"
  pass "checkpoint rejects an existing watcher singleton as unowned"
}

# A home opted into the supervision host whose checkpoint runs a stub host in
# a fixture code root: the stub records the bound it was given, then closes
# the way $FM_HOME/host-kind says.
make_host_home() {  # <name>
  local home
  home=$(make_home "$1")
  mkdir -p "$home/root/bin"
  cp "$CHECKPOINT" "$home/root/bin/fm-watch-checkpoint.sh"
  cp "$ROOT/bin/fm-supervision-engine-lib.sh" "$home/root/bin/fm-supervision-engine-lib.sh"
  cat > "$home/root/bin/fm-supervision-host.sh" <<'SH'
#!/usr/bin/env bash
printf 'args=%s\nprimary=%s\npark=%s\nlimit=%s\n' "$*" "${FM_SUPERVISION_HOST_PRIMARY:-}" \
  "${FM_SUPERVISION_HOST_PARK_SECONDS:-}" "${FM_SUPERVISION_HOST_PARK_LIMIT:-}" > "$FM_HOME/host-env"
case "$(cat "$FM_HOME/host-kind")" in
  boundary) printf 'supervision-host: cycle boundary - fixture\n' ;;
  handback)
    printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
    printf 'signal: demo.status\nsupervision-host: the away session could not take this wake: fixture; this wake is yours\n'
    ;;
  stood-down) printf 'supervision-host stood down: this session no longer owns supervision\n' ;;
esac
SH
  chmod +x "$home/root/bin/fm-watch-checkpoint.sh" "$home/root/bin/fm-supervision-host.sh"
  : > "$home/config/supervision-host"
  printf '%s\n' "$home"
}

run_host_checkpoint() {  # <home> <kind> [checkpoint args...]; sets STATUS
  local home=$1
  printf '%s\n' "$2" > "$home/host-kind"
  shift 2
  STATUS=0
  FM_HOME="$home" "$home/root/bin/fm-watch-checkpoint.sh" "$@" >"$home/out.txt" 2>"$home/err.txt" || STATUS=$?
}

test_host_checkpoint_bounds_the_park_by_posture() {
  local home f
  home=$(make_host_home host-bound)
  run_host_checkpoint "$home" boundary --seconds 5
  expect_code 124 "$STATUS" "a host park that reached its bound is a quiet checkpoint"
  assert_contains "$(cat "$home/out.txt")" "checkpoint: no actionable wake within 5s" "the boundary must read as the ordinary quiet line"
  assert_contains "$(cat "$home/host-env")" $'args=park\nprimary=codex\npark=5\nlimit=1235' \
    "attended, the host must park for the checkpoint's own bound with the codex pin and a turn limit past it"
  : > "$home/state/.afk-contract"
  run_host_checkpoint "$home" boundary --seconds 5
  expect_code 124 "$STATUS" "an away park that reached its bound is a quiet checkpoint"
  assert_contains "$(cat "$home/out.txt")" "checkpoint: no actionable wake within 3600s" "away, the bound must be raised"
  assert_contains "$(cat "$home/host-env")" 'park=3600' "away, the host must park for the away bound"
  FM_CODEX_WATCH_CHECKPOINT_AWAY=900 run_host_checkpoint "$home" boundary --seconds 5
  assert_contains "$(cat "$home/host-env")" 'park=900' "the away bound must be configurable"
  FM_CODEX_WATCH_CHECKPOINT_AWAY=900 run_host_checkpoint "$home" boundary --seconds 1000
  assert_contains "$(cat "$home/host-env")" 'park=1000' "the away bound must never shorten a longer checkpoint"
  # Quiet mode's record is a present captain (bin/fm-afk-contract.sh AWAY OR
  # QUIET), so the checkpoint keeps its attended bound beside it.
  for f in fm-afk-contract.sh fm-classify-lib.sh fm-timeout-lib.sh; do cp "$ROOT/bin/$f" "$home/root/bin/$f"; done
  rm -f "$home/state/.afk-contract"
  FM_HOME="$home" FM_AFK_MODE=quiet "$ROOT/bin/fm-afk-contract.sh" enter --words 'keep routine wakes off my main' >/dev/null 2>&1 \
    || fail "fixture: could not record quiet mode"
  run_host_checkpoint "$home" boundary --seconds 5
  expect_code 124 "$STATUS" "a park beside a quiet record that reached its bound is a quiet checkpoint"
  assert_contains "$(cat "$home/host-env")" 'park=5' "beside a quiet record the host must park for the attended bound"
  pass "checkpoint: an opted-in home runs the host for the checkpoint's bound, raised only while away"
}

test_host_checkpoint_passes_a_handback_and_reports_a_stand_down() {
  local home
  home=$(make_host_home host-handback)
  run_host_checkpoint "$home" handback --seconds 5
  expect_code 0 "$STATUS" "a handed-back wake is an actionable checkpoint"
  assert_contains "$(cat "$home/out.txt")" $'signal: demo.status\nsupervision-host: the away session could not take this wake' \
    "the wake and its host line must pass through"
  assert_not_contains "$(cat "$home/out.txt")" "watcher: started" "the host's cycle status is not part of the wake"
  run_host_checkpoint "$home" stood-down --seconds 5
  expect_code 1 "$STATUS" "a host that stood down is a failed checkpoint"
  assert_contains "$(cat "$home/out.txt")" "supervision-host stood down" "the stand-down must be shown"
  pass "checkpoint: a handed-back wake passes through, and a host stand-down is a failure"
}

# The Codex owner stays file-gated: without config/supervision-host, or with
# config/supervision-host-off, the checkpoint never runs the host.
test_host_checkpoint_needs_the_file_and_honors_off() {
  local home line
  home=$(make_host_home host-gate)
  for line in - off; do
    rm -f "$home/config/supervision-host" "$home/config/supervision-host-off" "$home/host-env"
    [ "$line" = - ] || : > "$home/config/supervision-host-off"
    run_host_checkpoint "$home" boundary --seconds 1
    [ ! -e "$home/host-env" ] || fail "a Codex home whose config/supervision-host is ${line/-/absent} ran the supervision host"
  done
  pass "checkpoint: a Codex home without config/supervision-host, or with an off file, never runs the host"
}

# The real host under a fake Codex harness that holds the home's session lock.
# shellcheck disable=SC2016 # the fake harness's script expands in its own shell
test_real_host_checkpoint_ends_quietly_at_its_bound() {
  local home fakebin status
  home=$(make_home host-real)
  : > "$home/config/supervision-host"
  fakebin="$TMP_ROOT/host-real-bin"
  mkdir -p "$fakebin"
  ln -s /bin/bash "$fakebin/codex"
  status=0
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$fakebin/codex" -c '
    printf "%s\n" "$$" > "$FM_HOME/state/.lock"
    "$0" --seconds 4
  ' "$CHECKPOINT" >"$home/out.txt" 2>"$home/err.txt" || status=$?
  expect_code 124 "$status" "a quiet host checkpoint: $(cat "$home/out.txt" "$home/err.txt")"
  assert_contains "$(cat "$home/out.txt")" "checkpoint: no actionable wake within 4s" "the real host's boundary must read as the quiet line"
  assert_grep '	boundary	' "$home/state/.supervision-host.log" "the host must have ended its own park"
  if [ -e "$home/state/.watch.lock/pid" ] && kill -0 "$(cat "$home/state/.watch.lock/pid")" 2>/dev/null; then
    fail "a host checkpoint left its watcher running"
  fi
  pass "checkpoint: the real host ends its park at the checkpoint bound as a quiet checkpoint"
}

# The shipped coalescing grace is longer than a short checkpoint, so these run
# with the real 30-second grace rather than the 1-second one above.
checkpoint_with_real_grace() {  # <home> <seconds> [> output]
  FM_HOME="$1" FM_POLL=1 FM_SIGNAL_GRACE=30 FM_CHECK_INTERVAL=999999 "$CHECKPOINT" --seconds "$2"
}

test_settled_status_reaches_a_checkpoint_shorter_than_the_grace() {
  local home out err status
  home=$(make_home settled-status)
  out="$home/out.txt"
  err="$home/err.txt"
  printf 'done [at=1]: ready in branch fm/settled\n' > "$home/state/settled.status"
  touch -d '-5 minutes' "$home/state/settled.status" 2>/dev/null \
    || touch -t "$(date -v-5M +%Y%m%d%H%M.%S)" "$home/state/settled.status"

  status=0
  checkpoint_with_real_grace "$home" 25 >"$out" 2>"$err" || status=$?

  expect_code 0 "$status" "settled-status checkpoint exit"
  assert_contains "$(cat "$out")" "signal:" "a done line older than the grace was reported as a quiet checkpoint"
  pass "a done line older than the grace reaches a checkpoint shorter than the grace"
}

test_fresh_status_is_delivered_inside_a_bound_shorter_than_the_grace() {
  local home out err status
  home=$(make_home fresh-status)
  out="$home/out.txt"
  err="$home/err.txt"
  printf 'done [at=1]: ready in branch fm/fresh\n' > "$home/state/fresh.status"

  status=0
  checkpoint_with_real_grace "$home" 25 >"$out" 2>"$err" || status=$?

  expect_code 0 "$status" "fresh-status checkpoint exit"
  assert_contains "$(cat "$out")" "signal:" "a done line still settling at the bound was reported as quiet"
  grep "$(printf '\tsignal\tfresh.status\t')" "$home/state/.wake-queue" >/dev/null \
    || fail "the delivered signal was not queued durably"
  pass "a fresh done line is delivered inside a bound shorter than the grace"
}

test_quiet_close_leaves_a_retired_episode_retired() {
  local home out err status
  home=$(make_home retired-episode)
  out="$home/out.txt"
  err="$home/err.txt"
  printf 'acked:downtime:retired.1.aaa\n' > "$home/state/.watcher-down"

  status=0
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
    "$CHECKPOINT" --seconds 5 >"$out" 2>"$err" || status=$?
  expect_code 124 "$status" "quiet checkpoint exit"
  [ "$(cat "$home/state/.watcher-down")" = 'acked:downtime:retired.1.aaa' ] \
    || fail "a quiet close reopened a retired episode: $(cat "$home/state/.watcher-down")"

  status=0
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
    "$CHECKPOINT" --seconds 5 >"$out" 2>"$err" || status=$?
  expect_code 124 "$status" "next quiet checkpoint exit"
  assert_not_contains "$(cat "$out")" "check: rearm-resurface" \
    "the next checkpoint announced a downtime nothing had caused"
  pass "a quiet close leaves a retired episode retired and the next checkpoint quiet"
}

test_quiet_close_keeps_a_handling_episode_open_without_reannouncing() {
  local home out err status
  home=$(make_home handling-episode)
  out="$home/out.txt"
  err="$home/err.txt"
  append_wake "$home/state" check presented 'check: presented and still being handled' \
    || fail "could not append the presented wake"
  printf 'announced:handling:handling.1.aaa\n' > "$home/state/.watcher-down"

  status=0
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
    "$CHECKPOINT" --seconds 5 >"$out" 2>"$err" || status=$?
  expect_code 124 "$status" "checkpoint exit during handling"
  [ "$(cat "$home/state/.watcher-down")" = 'announced:handling:handling.1.aaa' ] \
    || fail "a quiet close changed the handling episode: $(cat "$home/state/.watcher-down")"

  status=0
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
    "$CHECKPOINT" --seconds 5 >"$out" 2>"$err" || status=$?
  expect_code 124 "$status" "next checkpoint exit during handling"
  assert_not_contains "$(cat "$out")" "check: rearm-resurface" \
    "a live handling episode was reannounced by the next checkpoint"
  grep "$(printf '\tcheck\tpresented\t')" "$home/state/.wake-queue" >/dev/null \
    || fail "the presented wake did not stay durable until its acknowledgement"
  pass "a quiet close keeps a handling episode open without reannouncing it"
}

test_stop_before_the_bound_still_publishes_downtime() {
  local home out err checkpoint_pid watcher_pid marker
  home=$(make_home early-stop)
  out="$home/out.txt"
  err="$home/err.txt"
  printf 'acked:downtime:retired.1.aaa\n' > "$home/state/.watcher-down"

  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
    "$CHECKPOINT" --seconds 30 >"$out" 2>"$err" &
  checkpoint_pid=$!
  wait_for_checkpoint_lock "$home" "$checkpoint_pid" || {
    kill "$checkpoint_pid" 2>/dev/null || true
    wait "$checkpoint_pid" 2>/dev/null || true
    fail "early-stop checkpoint did not take the watcher lock"
  }
  watcher_pid=$(cat "$home/state/.watch.lock/pid")
  kill -TERM "$watcher_pid" 2>/dev/null || fail "could not stop the checkpoint's watcher"
  wait "$checkpoint_pid" 2>/dev/null || true

  marker=$(cat "$home/state/.watcher-down")
  case "$marker" in
    pending:downtime:*) ;;
    *) fail "a stop before the bound did not publish downtime: $marker" ;;
  esac
  pass "a watcher stopped before its bound still publishes downtime"
}

test_supervision_loop_lands_each_delivery_on_one_wake() {
  local home out err status drained wakes=0 quiet=0 round
  home=$(make_home supervision-loop)
  out="$home/out.txt"
  err="$home/err.txt"
  printf 'paused [at=1]: held for the captain\n' > "$home/state/held.status"
  printf 'done [at=1]: ready in branch fm/one\n' > "$home/state/one.status"
  printf 'done [at=2]: ready in branch fm/two\n' > "$home/state/two.status"
  touch -d '-5 minutes' "$home/state/held.status" "$home/state/one.status" "$home/state/two.status" 2>/dev/null \
    || touch -t "$(date -v-5M +%Y%m%d%H%M.%S)" "$home/state/held.status" "$home/state/one.status" "$home/state/two.status"

  # Two deliveries already written, then one more after the supervisor returns.
  for round in 1 2 3; do
    [ "$round" != 3 ] || printf 'done [at=3]: ready in branch fm/three\n' > "$home/state/three.status"
    status=0
    checkpoint_with_real_grace "$home" 25 >"$out" 2>"$err" || status=$?
    assert_not_contains "$(cat "$out")" "check: rearm-resurface" \
      "a healthy supervision loop was handed a recovery wake"
    if [ "$status" -eq 124 ]; then
      quiet=$((quiet + 1))
      continue
    fi
    expect_code 0 "$status" "supervision-loop checkpoint exit"
    assert_contains "$(cat "$out")" "signal:" "a delivery did not arrive as a signal"
    wakes=$((wakes + 1))
    FM_HOME="$home" "$ROOT/bin/fm-wake-drain.sh" >"$home/drain.out" 2>"$home/drain.err" \
      || fail "drain failed: $(cat "$home/drain.err")"
    drained=$(cat "$home/drain.out")
    assert_contains "$drained" "signal" "the drain did not present the delivery"
    FM_HOME="$home" ack_drain_output "$home/state" "$home/drain.out" "$home/drain.err" \
      || fail "the drain printed no valid acknowledgement"
  done

  [ "$wakes" -eq 2 ] || fail "expected one wake per delivery batch, got $wakes wakes and $quiet quiet closes"
  [ "$quiet" -eq 1 ] || fail "expected the round with no delivery to stay quiet, got $quiet"
  [ ! -s "$home/state/.wake-queue" ] || fail "acknowledged deliveries stayed queued"
  assert_contains "$(cat "$home/state/held.status")" "held for the captain" "held work was disturbed"
  [ "$(wc -l < "$home/state/held.status")" -eq 1 ] || fail "held work gained a status line"
  pass "a supervision loop lands each delivery on one wake and stays quiet between them"
}

test_quiet_checkpoint_exits_124_cleanly
test_checkpoint_during_recovery_releases_its_startup_lock
test_perl_timeout_fallback_honors_cleanup_bound_before_escalating
test_announced_recovery_is_not_reannounced_by_next_checkpoint
test_never_announced_recovery_without_eligible_row_stays_quiet
test_queue_append_during_checkpoint_still_resurfaces
test_signal_passes_through_and_exits_zero
test_registered_check_uses_preserved_watcher_environment
test_existing_singleton_watcher_is_not_success
test_host_checkpoint_bounds_the_park_by_posture
test_host_checkpoint_passes_a_handback_and_reports_a_stand_down
test_host_checkpoint_needs_the_file_and_honors_off
test_real_host_checkpoint_ends_quietly_at_its_bound
test_settled_status_reaches_a_checkpoint_shorter_than_the_grace
test_fresh_status_is_delivered_inside_a_bound_shorter_than_the_grace
test_quiet_close_leaves_a_retired_episode_retired
test_quiet_close_keeps_a_handling_episode_open_without_reannouncing
test_stop_before_the_bound_still_publishes_downtime
test_supervision_loop_lands_each_delivery_on_one_wake

# Exercise the ordinary watcher start, which used to reopen the same old queue.
test_unchanged_queue_is_not_reannounced_on_ordinary_start() {
  local home out pid
  home=$(make_home unchanged-queue)
  out="$home/out.txt"
  append_wake "$home/state" check decision:worker 'check: pending worker decision' || fail "append failed"
  FM_HOME="$home" FM_CHECK_INTERVAL=999999 "$CHECKPOINT" --seconds 5 >"$out" 2>&1
  assert_contains "$(cat "$out")" 'check: rearm-resurface' "initial recovery missing"
  fm_test_track_watcher_state "$home/state"
  FM_HOME="$home" FM_CHECK_INTERVAL=999999 FM_POLL=1 \
    bash "$ROOT/bin/fm-watch.sh" >"$out" 2>&1 &
  pid=$!
  wait_for_checkpoint_lock "$home" "$pid" || fail "ordinary watcher did not start"
  wait_poll_cycle "$home/state" "$pid" \
    || fail "ordinary watcher exited before completing an unchanged-queue poll: $(cat "$out")"
  kill -TERM "$pid"
  wait "$pid" 2>/dev/null || true
  assert_not_contains "$(cat "$out")" 'check: rearm-resurface' "unchanged queue reannounced"
  append_wake "$home/state" check captain-note:new 'check: new unread captain note' || fail "new append failed"
  FM_HOME="$home" FM_CHECK_INTERVAL=999999 "$CHECKPOINT" --seconds 5 >"$out" 2>&1
  assert_contains "$(cat "$out")" 'check: rearm-resurface' "new queue state did not wake"
  pass "unchanged pending rows stay quiet across ordinary starts; new rows still wake"
}

test_progress_reconciliation_waits_for_terminal_status() {
  local home out status
  home=$(make_home progress-state)
  out="$home/out.txt"
  printf '## In flight\n\n- [ ] worker - Worker\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  printf 'kind=scout\n' > "$home/state/worker.meta"
  printf 'working: assignment started\n' > "$home/state/worker.status"
  # Keep the signal scan from preempting the slow progress check.
  FM_HOME="$home" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_wake_status_mark_current "$2" "$2/worker.status"' _ "$ROOT" "$home/state"
  date +%s > "$home/state/.cleanup-low-disk"
  status=0
  FM_HOME="$home" FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=1 "$CHECKPOINT" --seconds 30 >"$out" 2>&1 || status=$?
  expect_code 124 "$status" "progress-only checkpoint"
  assert_contains "$(cat "$home/state/.progress-reconciliation" 2>/dev/null)" 'worker:' \
    "checkpoint ended before the progress check classified the worker"
  assert_not_contains "$(cat "$out")" 'progress reconciliation required' "progress check created a separate turn"
  printf 'done: worker finished\n' >> "$home/state/worker.status"
  status=0
  FM_HOME="$home" FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=1 "$CHECKPOINT" --seconds 30 >"$out" 2>&1 || status=$?
  expect_code 0 "$status" "terminal checkpoint exit: $(cat "$out")"
  assert_contains "$(cat "$out")" 'signal: ' "terminal status did not wake"
  FM_HOME="$home" "$ROOT/bin/fm-wake-drain.sh" >"$home/drain.txt" 2>"$home/drain.err"
  assert_contains "$(cat "$home/drain.txt")" 'progress reconciliation:' "terminal wake omitted progress reconciliation"
  pass "progress reconciliation accompanies the next terminal status wake"
}

test_progress_check_reads_only_worker_presentations() {
  local home
  home=$(make_home progress-policy)
  printf '## In flight\n\n- [ ] worker - Worker\n\n## Queued\n\n- [ ] other-a - Other A\n- [ ] other-b - Other B\n\n## Done\n' > "$home/data/backlog.md"
  printf 'kind=scout\n' > "$home/state/worker.meta"
  printf 'working: assignment started\n' > "$home/state/worker.status"
  # The hold policy needs the checked tasks' presentations alone; a board of
  # retained rows must not be read in full on every drain.
  FM_HOME="$home" FM_SIGNAL_GRACE=0 python3 - "$ROOT" "$home" <<'PY' || fail "the progress check read presentations it does not need"
import pathlib, sys
sys.path.insert(0, sys.argv[1] + '/bin')
import fm_delivery, fm_work
read, original = [], fm_work.read_presentation
def counting(home, task, *args, **kwargs):
    read.append(task)
    return original(home, task, *args, **kwargs)
fm_work.read_presentation = counting
lines = fm_delivery.progress_check(pathlib.Path(sys.argv[2]))
assert set(read) == {'worker'}, read
assert any(line.startswith('worker: ') for line in lines), lines
PY
  pass "the progress check reads the hold policy of its workers only"
}

test_progress_check_parses_each_text_once() {
  local home
  home=$(make_home progress-parse-once)
  printf '## In flight\n\n- [ ] worker - Worker\n\n## Done\n' > "$home/data/backlog.md"
  printf '[markdown]\npath = "data/backlog.md"\n' > "$home/.tasks.toml"
  printf 'kind=scout\n' > "$home/state/worker.meta"
  printf 'working: assignment started\n' > "$home/state/worker.status"
  # The board load and its delivery history read the same config and backlog;
  # each Node start took about half a second of every drain on a loaded host.
  FM_HOME="$home" FM_SIGNAL_GRACE=0 python3 - "$ROOT" "$home" <<'PY' || fail "the progress check parsed one text more than once"
import pathlib, subprocess, sys
sys.path.insert(0, sys.argv[1] + '/bin')
import fm_delivery
parsed, original = [], subprocess.run
def counting(cmd, *args, **kwargs):
    if pathlib.Path(str(cmd[0])).name == 'node':
        parsed.append(kwargs.get('input'))
    return original(cmd, *args, **kwargs)
subprocess.run = counting
fm_delivery.progress_check(pathlib.Path(sys.argv[2]))
assert parsed and len(parsed) == len(set(parsed)), parsed
PY
  pass "the progress check parses each config and backlog text once"
}

test_unchanged_queue_is_not_reannounced_on_ordinary_start
test_progress_reconciliation_waits_for_terminal_status
test_progress_check_reads_only_worker_presentations
test_progress_check_parses_each_text_once
