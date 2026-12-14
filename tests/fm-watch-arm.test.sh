#!/usr/bin/env bash
# tests/fm-watch-arm.test.sh - the arm layer's cycle-close contract when the arm
# did not own the cycle.
#
# The watcher prints its one reason line to its OWN stdout, so only the arm that
# forked it ever reads that line. An arm that ATTACHED to an existing cycle holds
# no handle on it and can observe only a released lock, which is why a completely
# successful cycle used to be reported as
# "watcher: FAILED - cycle ended without an actionable reason" on every harness
# whose protocol reads that line. These are real-process tests: a real
# bin/fm-watch.sh holds the singleton, a real bin/fm-watch-arm.sh attaches to it,
# and a real status change drives a real wake through the watcher-bound delivery
# record and durable queue.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

WATCH="$ROOT/bin/fm-watch.sh"
WATCH_ARM="$ROOT/bin/fm-watch-arm.sh"
DRAIN="$ROOT/bin/fm-wake-drain.sh"

TMP_ROOT=$(fm_test_tmproot fm-watch-arm-tests)

# A re-arm does real work before and during its first poll: it steals the dead
# watcher's lock, publishes and announces the downtime marker, then surfaces the
# recovery wake. That is a long run of short-lived processes, which a contended
# host - a changed-suite run beside three other suites - can slow far more than
# this suite's mostly sleeping poll loops. One re-arm measured about 2s idle, 5-7s
# beside three concurrent copies, and past the arm's default 10s confirmation
# deadline when the case was held to 15% of one CPU. These cases assert recovery,
# not a deadline, so under the CONTRIBUTING.md fixture-budget rule the arm gets an
# explicit confirmation budget with headroom, and each wait on it is an
# iteration-counted ceiling that outlasts that budget. A passing case returns as
# soon as the arm reports or exits, and a watcher that never surfaces its
# recovery still fails once the ceiling is spent.
REARM_CONFIRM_SECONDS=30
# start_rearm_arm polls every 0.05s, so this outlasts the confirmation budget.
REARM_REPORT_POLLS=700
# wait_for_exit polls every 0.1s. The arm can spend its confirmation budget again
# waiting for a successor before it reports a failure, so this outlasts it too.
REARM_EXIT_POLLS=400

# Both starters background a real process the test later waits on, so they set a
# global instead of echoing: a command substitution would make the pid a child of
# a subshell this shell can no longer wait for.
SEED_PID=
ARM_PID=

# Start the real watcher as the singleton holder.
start_seed_watcher() {  # <state> <fakebin> <watch-out> [poll-seconds]
  local state=$1 fakebin=$2 out=$3 poll=${4:-5} i
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL="$poll" FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  SEED_PID=$!
  i=0
  while [ "$i" -lt 60 ]; do
    [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$SEED_PID" ] \
      && [ -e "$state/.last-watcher-beat" ] && break
    sleep 0.1
    i=$((i + 1))
  done
  [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$SEED_PID" ] \
    || fail "seed watcher did not take the lock"
}

# Attach a real arm to the live cycle.
start_attached_arm() {  # <state> <fakebin> <arm-out> <confirm-timeout>
  local state=$1 fakebin=$2 armout=$3 confirm=$4 i
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_ARM_ATTACH_POLL=0.1 \
    FM_ARM_CONFIRM_TIMEOUT="$confirm" "$WATCH_ARM" > "$armout" &
  ARM_PID=$!
  i=0
  while [ "$i" -lt 80 ]; do
    grep -qF "watcher: attached pid=$SEED_PID" "$armout" 2>/dev/null && break
    sleep 0.1
    i=$((i + 1))
  done
  grep -qF "watcher: attached pid=$SEED_PID" "$armout" \
    || fail "arm did not attach to the live watcher: $(cat "$armout")"
}

sha256_file() {  # <path>
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    sha256sum "$1" | awk '{print $1}'
  fi
}

write_remote_delta() {  # <result-path> <status-line>
  local result=$1 line=$2 payload empty payload_bytes payload_hash empty_hash
  payload="$result.payload"
  empty="$result.empty"
  printf '%s\n' "$line" > "$payload"
  : > "$empty"
  payload_bytes=$(LC_ALL=C wc -c < "$payload" | tr -d '[:space:]')
  payload_hash=$(sha256_file "$payload") || fail "could not hash remote delta payload"
  empty_hash=$(sha256_file "$empty") || fail "could not hash empty remote delta prefix"
  {
    printf 'schema=fm-remote-delta.v1\n'
    printf 'status=delta\n'
    printf 'path=state/parent-replies.status\n'
    printf 'from_offset=0\n'
    printf 'to_offset=%s\n' "$payload_bytes"
    printf 'from_prefix_sha256=%s\n' "$empty_hash"
    printf 'to_prefix_sha256=%s\n' "$payload_hash"
    printf 'payload_sha256=%s\n' "$payload_hash"
    printf 'payload_bytes=%s\n' "$payload_bytes"
    printf 'reason=fixture\n\n'
    cat "$payload"
  } > "$result"
  rm -f "$payload" "$empty"
}

status_signature() {  # <status-path>
  bash -c '
    . "$1"
    reported=$(status_observed_signature "$2") || exit 1
    size=$(_fm_status_file_size "$2") || exit 1
    ident=$(_fm_open_decisions_file_ident "$2") || exit 1
    printf "v2\t%s\t%s@%s" "$reported" "$size" "$ident"
  ' _ "$ROOT/bin/fm-classify-lib.sh" "$1"
}

wait_for_file_text() {  # <file> <fixed-text>
  local file=$1 expected=$2 i=0
  while [ "$i" -lt 100 ]; do
    grep -F "$expected" "$file" >/dev/null 2>&1 && return 0
    sleep 0.05
    i=$((i + 1))
  done
  return 1
}

ack_wakes() {  # <state>
  local state=$1 out="$1/.test-ack.out" err="$1/.test-ack.err" rc=0
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" 2> "$err" || return 1
  if grep -q '^WAKE_ACK_REQUIRED:' "$err"; then
    ack_drain_output "$state" "$out" "$err" || rc=$?
  else
    [ ! -s "$state/.wake-queue" ] || rc=1
    case "$(cat "$state/.watcher-down" 2>/dev/null || true)" in pending:*|announced:*) rc=1 ;; esac
  fi
  rm -f "$out" "$err"
  return "$rc"
}

drain_ack_pair() {  # <drain-stdout> <drain-stderr>
  local sequence generation
  sequence=$(fm_test_wake_sequence_or_recovery "$1" "$2") || return 1
  generation=$(fm_test_wake_generation "$2")
  [ -n "$generation" ] || return 1
  printf '%s\t%s\n' "$sequence" "$generation"
}

start_rearm_arm() {  # <home> <state> <fakebin> <arm-out> [predecessor-arm-pid]
  local home=$1 state=$2 fakebin=$3 armout=$4 predecessor=${5:-} i
  PATH="$fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_ARM_CONFIRM_TIMEOUT="$REARM_CONFIRM_SECONDS" \
    FM_WATCH_PREDECESSOR_ARM_PID="$predecessor" \
    "$WATCH_ARM" --restart > "$armout" &
  ARM_PID=$!
  # Wait for the arm to confirm its watcher or exit, within a ceiling that
  # outlasts its confirmation budget. A fixed short count let a slow start fall
  # through mid-confirmation, so the caller's next liveness check or exit wait
  # began from an unknown point in the cycle.
  i=0
  while [ "$i" -lt "$REARM_REPORT_POLLS" ]; do
    grep -q '^watcher: started ' "$armout" 2>/dev/null && return 0
    is_live_non_zombie "$ARM_PID" || return 0
    sleep 0.05
    i=$((i + 1))
  done
  return 0
}

test_attached_arm_reports_the_delivered_wake() {
  local dir state fakebin out armout status
  dir=$(make_case attached-delivered-wake)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  armout="$dir/arm.out"
  start_seed_watcher "$state" "$fakebin" "$out"
  start_attached_arm "$state" "$fakebin" "$armout" 1

  # A real captain-relevant status change: the watcher records it in the durable
  # queue, prints its one reason line to its own stdout, and exits.
  printf 'done: fixture finished\n' > "$state/demo.status"
  wait_for_exit "$SEED_PID" 120
  grep -q '^signal:' "$out" || fail "seed watcher did not surface the signal wake: $(cat "$out")"

  wait_for_exit "$ARM_PID" 120
  status=$?
  grep -q 'demo.status' "$state/.wake-queue" \
    || fail "the wake was not durably recorded, so this case proves nothing"
  ! grep -qF 'watcher: FAILED' "$armout" \
    || fail "attached arm reported a delivered wake as a failed cycle: $(cat "$armout")"
  grep -q '^signal:' "$armout" \
    || fail "attached arm did not report the durably recorded wake reason: $(cat "$armout")"
  expect_code 0 "$status" "an attached arm whose cycle delivered a wake must close successfully"
  grep -q 'reason=attached-delivered-wake' "$state/.watch-cycle-exits.log" \
    || fail "the delivered-wake close was not classified in the lifecycle ledger"
  pass "watch-arm: an attached arm reports the wake its cycle delivered instead of a false failure"
}

# A fixture primary and continuity owner: two live processes, with the owner's
# record bound to the primary's identity the way --maintain writes it.
KEEPER_FIXTURE_PIDS=()
start_fixture_keeper() {  # <state>
  local state=$1 owner keeper
  sleep 600 & owner=$!
  sleep 600 & keeper=$!
  KEEPER_FIXTURE_PIDS+=("$owner" "$keeper")
  printf '%s\n' "$owner" > "$state/.lock"
  mkdir -p "$state/.watch-continuity.lock"
  printf '%s\n' "$keeper" > "$state/.watch-continuity.lock/pid"
  bash -c '. "$1" && fm_pid_identity "$2"' _ "$ROOT/bin/fm-wake-lib.sh" "$owner" \
    > "$state/.watch-continuity.lock/session-identity" || fail 'fixture keeper identity'
}

stop_fixture_keepers() {
  [ "${#KEEPER_FIXTURE_PIDS[@]}" -eq 0 ] || kill "${KEEPER_FIXTURE_PIDS[@]}" 2>/dev/null
  KEEPER_FIXTURE_PIDS=()
}

test_hook_arm_attaches_to_the_continuity_owner_watcher() {
  local dir state fakebin out armout status i
  dir=$(make_case keeper-starts-watcher)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  armout="$dir/arm.out"
  start_fixture_keeper "$state"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_ARM_ATTACH_POLL=0.1 \
    FM_ARM_CONFIRM_TIMEOUT=30 "$WATCH_ARM" > "$armout" &
  ARM_PID=$!
  sleep 1
  [ ! -e "$state/.watch.lock/pid" ] \
    || fail "an arm started a watcher while the live continuity owner owns that start: $(cat "$armout")"
  # The owner's watcher appears; the waiting arm attaches to it.
  start_seed_watcher "$state" "$fakebin" "$out"
  i=0
  while [ "$i" -lt 100 ] && ! grep -qF "watcher: attached pid=$SEED_PID" "$armout" 2>/dev/null; do
    sleep 0.1
    i=$((i + 1))
  done
  grep -qF "watcher: attached pid=$SEED_PID" "$armout" \
    || fail "the arm did not attach to the continuity owner's watcher: $(cat "$armout")"
  printf 'done: fixture finished\n' > "$state/demo.status"
  wait_for_exit "$SEED_PID" 120
  wait_for_exit "$ARM_PID" 120
  status=$?
  expect_code 0 "$status" "the attached arm must close with the delivered wake"
  grep -q '^signal:' "$armout" || fail "the attached arm did not report the wake: $(cat "$armout")"
  ! grep -q "arm_pid=$ARM_PID"$'\t'".*origin=started" "$state/.watch-cycle-exits.log" \
    || fail 'the arm recorded a watcher of its own'
  stop_fixture_keepers
  pass "watch-arm: with a live continuity owner, another arm attaches to the owner's watcher instead of starting one"
}

test_arm_starts_a_watcher_when_the_owner_does_not() {
  local dir state fakebin armout i
  dir=$(make_case keeper-silent)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  start_fixture_keeper "$state"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=5 FM_CHECK_INTERVAL=999999 \
    FM_HEARTBEAT=999999 FM_ARM_ATTACH_POLL=0.1 FM_ARM_CONFIRM_TIMEOUT=1 "$WATCH_ARM" > "$armout" &
  ARM_PID=$!
  i=0
  while [ "$i" -lt 300 ] && ! grep -q '^watcher: started ' "$armout" 2>/dev/null; do
    sleep 0.1
    i=$((i + 1))
  done
  grep -q '^watcher: started ' "$armout" \
    || fail "the arm did not start a watcher after the owner started none: $(cat "$armout")"
  kill -TERM "$ARM_PID" 2>/dev/null
  wait_for_exit "$ARM_PID" 120
  stop_fixture_keepers
  pass "watch-arm: an arm still starts a watcher when the continuity owner starts none within the confirmation window"
}

test_continuity_owner_arm_starts_its_watcher_at_once() {
  local dir state fakebin armout i
  dir=$(make_case keeper-own-arm)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  start_fixture_keeper "$state"
  # The owner's own arm runs as its child: record the parent as the owner.
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=5 FM_CHECK_INTERVAL=999999 \
    FM_HEARTBEAT=999999 FM_ARM_ATTACH_POLL=0.1 FM_ARM_CONFIRM_TIMEOUT=30 \
    bash -c 'printf "%s\n" "$$" > "$1/.watch-continuity.lock/pid"; "$2" > "$3"' \
    _ "$state" "$WATCH_ARM" "$armout" &
  ARM_PID=$!
  i=0
  while [ "$i" -lt 80 ] && ! grep -q '^watcher: started ' "$armout" 2>/dev/null; do
    sleep 0.1
    i=$((i + 1))
  done
  grep -q '^watcher: started ' "$armout" \
    || fail "the continuity owner's own arm waited instead of starting its watcher: $(cat "$armout" 2>/dev/null)"
  kill -TERM "$(cat "$state/.watch.lock/pid" 2>/dev/null)" 2>/dev/null
  wait_for_exit "$ARM_PID" 120
  stop_fixture_keepers
  pass "watch-arm: the continuity owner's own arm starts its watcher without waiting"
}

test_attached_arm_reports_the_delivered_wake_after_drain() {
  local dir state fakebin out armout status
  dir=$(make_case attached-drained-wake)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  armout="$dir/arm.out"
  start_seed_watcher "$state" "$fakebin" "$out"
  # A wider confirmation budget keeps the arm in its successor wait while the
  # handling turn drains, which is the ordering this case exists to cover.
  start_attached_arm "$state" "$fakebin" "$armout" 5

  printf 'done: fixture finished\n' > "$state/demo.status"
  wait_for_exit "$SEED_PID" 120
  # The handling turn consumes the records before the attached arm closes: the
  # queue is empty again, while the watcher's identity-bound terminal record
  # still proves which cycle delivered the reason.
  FM_STATE_OVERRIDE="$state" "$DRAIN" >/dev/null 2>&1 || fail "drain failed"
  ack_wakes "$state" || fail "handling acknowledgement failed"
  [ ! -s "$state/.wake-queue" ] || fail "acknowledgement left records behind"

  wait_for_exit "$ARM_PID" 200
  status=$?
  ! grep -qF 'watcher: FAILED' "$armout" \
    || fail "attached arm reported an already-handled wake as a failed cycle: $(cat "$armout")"
  grep -q '^signal:' "$armout" \
    || fail "attached arm did not report the delivered reason after the queue drain: $(cat "$armout")"
  expect_code 0 "$status" "an attached arm whose wake was already drained must close successfully"
  pass "watch-arm: a delivered wake consumed by the handling turn still closes the attached arm cleanly"
}

test_attached_arm_still_fails_on_a_wake_it_did_not_deliver() {
  local dir state fakebin out armout status
  dir=$(make_case attached-no-delivery)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  armout="$dir/arm.out"
  start_seed_watcher "$state" "$fakebin" "$out"
  start_attached_arm "$state" "$fakebin" "$armout" 1

  # A process-event producer advances the same home-wide queue while the
  # observed watcher remains uninvolved, so only watcher-bound evidence can
  # distinguish this from a delivered watcher cycle.
  append_wake "$state" check process-event "check: process-event result captured: fixture"
  kill "$SEED_PID" 2>/dev/null || true
  wait "$SEED_PID" 2>/dev/null || true
  wait_for_exit "$ARM_PID" 120
  status=$?
  grep -qF 'watcher: FAILED - cycle ended without an actionable reason' "$armout" \
    || fail "a cycle that delivered nothing must still fail loudly: $(cat "$armout")"
  [ "$status" -ne 0 ] && [ "$status" -ne 124 ] \
    || fail "arm did not exit nonzero for a cycle that delivered nothing (status $status)"
  pass "watch-arm: a cycle that delivered no wake of its own still fails loudly"
}

# A slow cycle is not an ended cycle. The holder is frozen past the grace plus
# the successor confirmation window, which is where an attached arm used to
# declare the cycle over and fail while the holder was alive and still held the
# lock; the owner's retry then hit that live holder's refusal (the auto-arm
# FAILED notice), or, if the holder beat again first, nothing followed it at all.
test_attached_arm_follows_a_slow_live_holder() {
  local dir state fakebin out armout status i arm_followed armout_frozen ledger_frozen
  dir=$(make_case attached-slow-holder)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  armout="$dir/arm.out"
  start_seed_watcher "$state" "$fakebin" "$out" 1
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_ARM_ATTACH_POLL=0.1 \
    FM_ARM_CONFIRM_TIMEOUT=1 FM_GUARD_GRACE=4 FM_WATCHER_STALL_BOUND=600 "$WATCH_ARM" > "$armout" &
  ARM_PID=$!
  i=0
  while [ "$i" -lt 80 ]; do
    grep -qF "watcher: attached pid=$SEED_PID" "$armout" 2>/dev/null && break
    sleep 0.1
    i=$((i + 1))
  done
  grep -qF "watcher: attached pid=$SEED_PID" "$armout" \
    || fail "arm did not attach to the live watcher: $(cat "$armout")"

  kill -STOP "$SEED_PID"
  # Grace 4s plus the 1s confirmation window plus its rounding second is where
  # the old arm gave up; hold the holder well past that. Observe while frozen,
  # but resume before asserting so a failure never strands a stopped watcher.
  i=0
  while [ "$(FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_path_age "$2"' _ "$ROOT/bin/fm-wake-lib.sh" "$state/.last-watcher-beat")" -lt 10 ] \
    && [ "$i" -lt 300 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  arm_followed=0
  is_live_non_zombie "$ARM_PID" && arm_followed=1
  armout_frozen=$(cat "$armout")
  ledger_frozen=$(cat "$state/.watch-cycle-exits.log" 2>/dev/null || true)
  kill -CONT "$SEED_PID"
  [ "$arm_followed" = 1 ] || fail "attached arm ended while its holder was alive: $armout_frozen"
  assert_not_contains "$armout_frozen" 'watcher: FAILED' \
    "attached arm failed a live holder's slow cycle"
  assert_not_contains "$ledger_frozen" 'reason=attached-cycle-ended' \
    "attached arm closed a cycle that had not ended"

  # The holder resumes and delivers a wake: the arm that kept following it
  # reports that wake, so nothing is lost.
  printf 'needs-decision: which export format?\n' > "$state/demo.status"
  wait_for_exit "$SEED_PID" 150
  grep -q '^signal:' "$out" || fail "resumed holder did not surface the signal wake: $(cat "$out")"
  wait_for_exit "$ARM_PID" 150
  status=$?
  ! grep -qF 'watcher: FAILED' "$armout" \
    || fail "attached arm failed after its holder resumed: $(cat "$armout")"
  grep -q '^signal:' "$armout" \
    || fail "attached arm did not report the resumed holder's wake: $(cat "$armout")"
  expect_code 0 "$status" "an attached arm that followed a slow holder must close with its wake"
  pass "watch-arm: an attached arm keeps following a slow live holder and reports its wake"
}

# The stall bound is where following ends. A live holder whose beacon reaches it
# is what the watcher's own re-arm evicts, so the attached arm stops there with
# the typed stalled-holder line, and its owner's retry replaces the holder
# instead of being refused.
test_attached_arm_hands_a_stalled_holder_to_its_replacement() {
  local dir state fakebin armout rearmout holder identity status
  dir=$(make_case attached-stalled-holder)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  rearmout="$dir/rearm.out"
  # A live process the lock records under its real identity, which never beats:
  # the shape of a watcher wedged mid-cycle that still answers TERM.
  node -e 'setTimeout(() => {}, 300000)' "$dir/stalled-holder" &
  holder=$!
  identity=$(FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$ROOT/bin/fm-wake-lib.sh" "$holder") \
    || fail "could not identify the fake holder"
  mkdir -p "$state/.watch.lock"
  printf '%s\n' "$holder" > "$state/.watch.lock/pid"
  printf '%s\n' "$dir" > "$state/.watch.lock/fm-home"
  printf '%s\n' "$WATCH" > "$state/.watch.lock/watcher-path"
  printf '%s\n' "$identity" > "$state/.watch.lock/pid-identity"
  : > "$state/.last-watcher-beat"

  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_ARM_ATTACH_POLL=0.1 \
    FM_ARM_CONFIRM_TIMEOUT=1 FM_GUARD_GRACE=5 FM_WATCHER_STALL_BOUND=12 "$WATCH_ARM" > "$armout" &
  ARM_PID=$!
  wait_for_exit "$ARM_PID" 300
  status=$?
  grep -qF "watcher: attached pid=$holder" "$armout" \
    || fail "arm did not attach to the fresh holder: $(cat "$armout")"
  grep -E "^watcher: FAILED - attached watcher pid=$holder stalled \(beacon [0-9]+s at or past hard bound 12s\)\$" "$armout" >/dev/null \
    || fail "attached arm did not report the stalled holder: $(cat "$armout")"
  ! grep -qF 'cycle ended without an actionable reason' "$armout" \
    || fail "attached arm gave up on the live holder before the stall bound: $(cat "$armout")"
  [ "$status" -ne 0 ] && [ "$status" -ne 124 ] \
    || fail "stalled-holder close did not exit nonzero (status $status)"
  grep -q 'reason=attached-holder-stalled' "$state/.watch-cycle-exits.log" \
    || fail "the stalled-holder close was not classified in the lifecycle ledger"
  is_live_non_zombie "$holder" || fail "the attached arm signalled the holder it follows"

  # The owner's retry: a fresh arm reaches the watcher's eviction path, and the
  # replacement surfaces an ordinary wake instead of the refusal that used to
  # end in the auto-arm FAILED notice.
  # A re-arm surfaces durable work, so seed the intended fixture work (c47a03b8).
  append_wake "$state" check startup-network 'check: startup-network stalled-holder retry fixture' \
    || fail "could not seed eligible retry work"
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" \
    FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_ARM_CONFIRM_TIMEOUT=10 FM_GUARD_GRACE=5 FM_WATCHER_STALL_BOUND=12 "$WATCH_ARM" > "$rearmout" 2>&1 &
  ARM_PID=$!
  wait_for_exit "$ARM_PID" 300
  status=$?
  grep -qF "watcher: replaced stalled pid $holder " "$rearmout" \
    || fail "the retry did not replace the stalled holder: $(cat "$rearmout")"
  ! grep -qF 'watcher: FAILED' "$rearmout" \
    || fail "the retry failed instead of replacing the stalled holder: $(cat "$rearmout")"
  grep -Eq '^(signal|stale|check):' "$rearmout" \
    || fail "the replacement surfaced no ordinary wake: $(cat "$rearmout")"
  expect_code 0 "$status" "the retry that replaced a stalled holder must close with an ordinary wake"
  wait_for_pid_gone "$holder" 50 || fail "the stalled holder survived its replacement"
  wait "$holder" 2>/dev/null || true
  pass "watch-arm: an attached arm hands a holder stalled past the bound to its owner's replacement"
}

test_rearm_resurfaces_durable_queue_and_remote_open_decision() {
  local dir home state fakebin result armout drainout status watcher_pid sequence generation decision_recovery_arm decision_successor
  dir=$(make_case rearm-resurface)
  home="$dir/home"
  state="$dir/state"
  fakebin="$dir/fakebin"
  result="$dir/remote.result"
  armout="$dir/arm.out"
  drainout="$dir/drain.out"
  mkdir -p "$home/data"

  # This is the real remote parent-reply ingest boundary. It writes the remote
  # secondmate's decision onto the parent status surface the shared fold owns.
  write_remote_delta "$result" \
    'needs-decision [key=remote-signoff]: remote secondmate is held for captain sign-off'
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$home/data" \
    "$ROOT/bin/fm-procevent-remote-reply.sh" ingest ios "$result" >/dev/null \
    || fail "remote parent-reply ingest failed"

  # Drain once before the outage to establish the incremental cursor and the
  # signal suppressor that a watcher had already observed. The decision remains
  # intentionally open across the watcher-down interval.
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/baseline-drain.out" \
    || fail "baseline drain failed"
  ack_wakes "$state" || fail "baseline handling acknowledgement failed"
  grep -F 'remote secondmate is held for captain sign-off' "$dir/baseline-drain.out" >/dev/null \
    || fail "baseline fold did not expose the remote decision"
  printf '%s' "$(status_signature "$state/ios.status")" > "$state/.seen-ios_status"

  # A real watcher is then interrupted before the next two durable updates.
  # This is the accepted blocking-tool shape: no watcher runs during the gap.
  start_rearm_arm "$home" "$state" "$fakebin" "$dir/down-arm.out"
  is_live_non_zombie "$ARM_PID" || fail "pre-outage watcher did not stay live"
  watcher_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
  kill -KILL "$watcher_pid" 2>/dev/null || fail "could not abruptly stop pre-outage watcher"
  wait "$ARM_PID" 2>/dev/null || true
  [ ! -e "$state/.watcher-down" ] || fail "abrupt watcher exit unexpectedly ran cleanup"

  # Two independent durable wakes arrive while no watcher exists. Neither gets
  # a later status change to rescue it, which is the down-window loss shape.
  append_wake "$state" check remote-reply-ios \
    'check: process-event result captured: remote-reply-ios:7'
  append_wake "$state" check startup-network 'check: startup-network'

  start_rearm_arm "$home" "$state" "$fakebin" "$armout"
  wait_for_exit "$ARM_PID" "$REARM_EXIT_POLLS"
  status=$?
  [ "$status" -ne 124 ] \
    || fail "re-arm stayed live instead of surfacing durable wakes and the still-open remote decision"
  expect_code 0 "$status" "re-arm re-surface wake must close successfully"
  grep -F 'check: rearm-resurface' "$armout" >/dev/null \
    || fail "re-arm did not report the durable recovery wake: $(cat "$armout")"

  # The normal wake-handling drain is the one owner of both queue consumption
  # and the cursor-backed fold. It must expose every queued record and the
  # already-open remote decision without relying on another user message.
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drainout" \
    || fail "drain after re-arm recovery failed"
  grep "$(printf '\tcheck\tremote-reply-ios\t')" "$drainout" >/dev/null \
    || fail "remote-reply wake queued during downtime was not drained"
  grep "$(printf '\tcheck\tstartup-network\t')" "$drainout" >/dev/null \
    || fail "second durable wake queued during downtime was not drained"
  grep -F 'ios [key=remote-signoff] needs-decision: remote secondmate is held for captain sign-off' "$drainout" >/dev/null \
    || fail "remote parent-reply decision was not re-folded after watcher re-arm"
  ack_wakes "$state" || fail "recovery handling acknowledgement failed"
  [ ! -s "$state/.wake-queue" ] || fail "re-arm recovery acknowledgement left durable wakes behind"

  # Persistent adapters establish a successor after the handling drain. Once
  # the durable wake is acknowledged, that successor must remain live instead
  # of replaying the completed recovery cycle.
  start_rearm_arm "$home" "$state" "$fakebin" "$dir/recovery-successor-arm.out"
  is_live_non_zombie "$ARM_PID" || fail "recovery successor did not stay live after the drain"

  # A later down interval can have no new queue rows at all. The unchanged
  # remote decision must still trigger a recovery wake and be folded again.
  kill "$ARM_PID" 2>/dev/null || true
  wait "$ARM_PID" 2>/dev/null || true
  start_rearm_arm "$home" "$state" "$fakebin" "$dir/decision-only-arm.out"
  wait_for_exit "$ARM_PID" "$REARM_EXIT_POLLS" || fail "decision-only re-arm did not surface the open decision"
  decision_recovery_arm=$ARM_PID
  start_rearm_arm "$home" "$state" "$fakebin" "$dir/decision-handling-successor.out" "$decision_recovery_arm"
  is_live_non_zombie "$ARM_PID" || fail "decision handling successor re-triggered before the drain"
  decision_successor=$ARM_PID
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/decision-only-drain.out" \
    2> "$dir/decision-only-drain.err" || fail "decision-only drain after re-arm recovery failed"
  grep -F 'ios [key=remote-signoff] needs-decision: remote secondmate is held for captain sign-off' \
    "$dir/decision-only-drain.out" >/dev/null \
    || fail "unchanged remote decision was not re-folded after a later down interval"
  sequence=$(fm_test_wake_sequence_or_recovery "$dir/decision-only-drain.out" "$dir/decision-only-drain.err")
  generation=$(fm_test_wake_generation "$dir/decision-only-drain.err")
  [ "$sequence" = 0 ] && [ -n "$generation" ] \
    || fail "decision-only recovery did not require generation-bound post-handling acknowledgement"
  is_live_non_zombie "$decision_successor" \
    || fail "decision-only drain spuriously re-triggered its live handling successor"
  ! grep -F 'check: rearm-resurface' "$dir/decision-handling-successor.out" >/dev/null \
    || fail "decision-only handling successor emitted recursive recovery"

  kill -TERM "$decision_successor" 2>/dev/null || fail "could not interrupt decision handling successor"
  wait "$decision_successor" 2>/dev/null || true
  start_rearm_arm "$home" "$state" "$fakebin" "$dir/interrupted-decision-arm.out"
  wait_for_exit "$ARM_PID" "$REARM_EXIT_POLLS" || fail "interrupted decision handling was not recovered on successor re-arm"
  grep -F 'check: rearm-resurface' "$dir/interrupted-decision-arm.out" >/dev/null \
    || fail "successor did not re-surface the unacknowledged decision recovery"
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/replayed-decision-drain.out" \
    2> "$dir/replayed-decision-drain.err" || fail "replayed decision recovery drain failed"
  grep -F 'ios [key=remote-signoff] needs-decision: remote secondmate is held for captain sign-off' \
    "$dir/replayed-decision-drain.out" >/dev/null \
    || fail "interrupted decision recovery did not re-fold the open decision"
  sequence=$(fm_test_wake_sequence_or_recovery "$dir/replayed-decision-drain.out" "$dir/replayed-decision-drain.err")
  generation=$(fm_test_wake_generation "$dir/replayed-decision-drain.err")
  [ "$sequence" = 0 ] && [ -n "$generation" ] \
    || fail "replayed decision recovery omitted its current acknowledgement generation"
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack "$sequence" --recovery-generation "$generation" \
    || fail "completed decision handling could not acknowledge current recovery"
  start_rearm_arm "$home" "$state" "$fakebin" "$dir/decision-successor-arm.out"
  is_live_non_zombie "$ARM_PID" || fail "acknowledged decision recovery did not leave a live successor"
  kill "$ARM_PID" 2>/dev/null || true
  wait "$ARM_PID" 2>/dev/null || true
  pass "watch-arm: re-arm surfaces every queued wake and an open remote decision after downtime"
}

# A contended host starves the short-lived processes a recovery cycle runs while
# this suite's own poll loops, which mostly sleep, keep their pace, so a re-arm
# that is still surfacing its recovery can look like one that stayed live.
# Reproduce that on any host: once the re-armed watcher has published its
# liveness beacon, every mktemp and readlink it runs - the lock and marker steps
# of its first poll and its exit - is delayed, so the cycle outlasts the roughly
# 8s that a fixed 80-poll wait allows on an idle host.
test_slow_rearm_recovery_is_still_surfaced() {
  local dir home state fakebin armout first_arm watcher_pid tool real started status
  dir=$(make_case slow-rearm-recovery)
  home="$dir/home"
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  mkdir -p "$home/data"

  start_rearm_arm "$home" "$state" "$fakebin" "$dir/first-arm.out"
  first_arm=$ARM_PID
  is_live_non_zombie "$first_arm" || fail "slow-recovery fixture watcher did not stay live"
  watcher_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
  kill -KILL "$watcher_pid" 2>/dev/null || fail "could not abruptly stop slow-recovery fixture watcher"
  wait "$first_arm" 2>/dev/null || true
  append_wake "$state" check startup-network 'check: startup-network before a slow re-arm'

  # Removing the dead watcher's beacon makes the delay start exactly when the
  # re-armed watcher publishes its own, so its startup and the arm's confirmation
  # stay at full speed and only the work after confirmation is slowed.
  rm -f "$state/.last-watcher-beat"
  for tool in mktemp readlink; do
    real=$(command -v "$tool") || fail "no $tool to delay"
    cat > "$fakebin/$tool" <<SH
#!/bin/sh
[ -e "$state/.last-watcher-beat" ] && sleep 0.6
exec "$real" "\$@"
SH
    chmod +x "$fakebin/$tool"
  done

  started=$(date +%s)
  start_rearm_arm "$home" "$state" "$fakebin" "$armout"
  wait_for_exit "$ARM_PID" "$REARM_EXIT_POLLS"
  status=$?
  [ "$status" -ne 124 ] \
    || fail "slow re-arm stayed live instead of surfacing its recovery"
  expect_code 0 "$status" "slow re-arm recovery must close successfully"
  grep -F 'check: rearm-resurface' "$armout" >/dev/null \
    || fail "slow re-arm did not report the durable recovery wake: $(cat "$armout")"
  # Without this, a change that stopped the delay from applying would pass here
  # while no longer testing a slow cycle at all.
  [ $(( $(date +%s) - started )) -ge 12 ] \
    || fail "the delayed tools did not hold the re-arm past the old fixed wait"
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/drain.out" \
    || fail "slow re-arm recovery drain failed"
  grep "$(printf '\tcheck\tstartup-network\t')" "$dir/drain.out" >/dev/null \
    || fail "wake queued before the slow re-arm was not drained"
  ack_wakes "$state" || fail "slow re-arm handling acknowledgement failed"
  pass "watch-arm: a re-arm whose recovery cycle runs slowly still surfaces it"
}

test_marker_publish_failure_retains_recovery_evidence() {
  local scenario=$1 dir home state fakebin first_arm watcher_pid armout recovered_pid generation
  dir=$(make_case "downtime-marker-publish-failure-$scenario")
  home="$dir/home"
  state="$dir/state"
  fakebin="$dir/fakebin"
  mkdir -p "$home/data"

  start_rearm_arm "$home" "$state" "$fakebin" "$dir/first-arm.out"
  first_arm=$ARM_PID
  is_live_non_zombie "$first_arm" || fail "marker-failure fixture watcher did not stay live"
  watcher_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
  mkdir "$state/.watcher-down"
  kill -TERM "$watcher_pid" 2>/dev/null || fail "could not stop marker-failure fixture watcher"
  wait "$first_arm" 2>/dev/null || true

  [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$watcher_pid" ] \
    || fail "marker publication failure discarded stale-lock recovery evidence"
  ! is_live_non_zombie "$watcher_pid" \
    || fail "marker-failure fixture watcher remained live"

  rmdir "$state/.watcher-down"
  if [ "$scenario" = queued ]; then
    append_wake "$state" check startup-network 'check: startup-network during downtime' \
      || fail "could not queue a wake during downtime"
    cp "$state/.wake-queue" "$dir/expected-queue" || fail "could not copy the queued wake"
    # Leave the durable row with the marker still missing after the failed close.
    mv "$state/.watcher-down" "$dir/append-marker" || fail "could not restore missing-marker fixture"
  fi
  armout="$dir/recovery-arm.out"
  start_rearm_arm "$home" "$state" "$fakebin" "$armout"
  if [ "$scenario" = empty ]; then
    wait_for_file_text "$state/.watch-triage.log" 'watcher rearmed; no immediate queued event delivered' \
      || fail "the restart did not complete quiet recovery"
    grep -q '^announced:downtime:' "$state/.watcher-down" || fail "quiet restart did not restore the marker"
    recovered_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
    [ "$recovered_pid" != "$watcher_pid" ] || fail "quiet restart kept the old watcher lock"
    is_live_non_zombie "$recovered_pid" || fail "the recovered watcher is not live"
    grep -Fxq "watcher: started pid=$recovered_pid (beacon fresh)" "$armout" \
      || fail "quiet restart did not establish a healthy new watcher"
    kill -TERM "$ARM_PID" 2>/dev/null || true
    wait "$ARM_PID" 2>/dev/null || true
  else
    wait_for_exit "$ARM_PID" "$REARM_EXIT_POLLS" || fail "stale-lock recovery did not surface downtime"
    grep -Fxq 'check: rearm-resurface' "$armout" || fail "recovery wake missing: $(cat "$armout")"
    grep -q '^announced:downtime:' "$state/.watcher-down" || fail "queued restart did not restore the marker"
    generation=$(recovery_marker_generation "$state/.watcher-down")
    cmp -s "$dir/expected-queue" "$state/.wake-queue" || fail "recovery changed the queued wake"
    FM_HOME="$home" FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/drain.out" 2> "$dir/drain.err" \
      || fail "recovery drain failed"
    grep -Fq 'check: startup-network during downtime' "$dir/drain.out" || fail "queued wake was not presented"
    FM_HOME="$home" ack_drain_output "$state" "$dir/drain.out" "$dir/drain.err" \
      || fail "recovery acknowledgement failed"
    [ ! -s "$state/.wake-queue" ] || fail "acknowledgement left the presented wake queued"
    grep -Fxq "acked:handling:$generation" "$state/.watcher-down" \
      || fail "acknowledgement did not retire its recovery generation"
  fi
  pass "watch-arm: marker publication failure retains recovery evidence ($scenario queue)"
}

test_delivery_gap_wake_is_recovered_once() {
  local dir home state fakebin first_arm
  dir=$(make_case delivery-gap-recovery)
  home="$dir/home"
  state="$dir/state"
  fakebin="$dir/fakebin"
  mkdir -p "$home/data"

  start_rearm_arm "$home" "$state" "$fakebin" "$dir/first-arm.out"
  first_arm=$ARM_PID
  is_live_non_zombie "$first_arm" || fail "delivery-gap fixture watcher did not stay live"
  printf 'done: first delivered wake\n' > "$state/first.status"
  wait_for_exit "$first_arm" "$REARM_EXIT_POLLS" || fail "first watcher did not deliver its status wake"
  grep -q '^signal:' "$dir/first-arm.out" \
    || fail "first watcher did not report its delivered wake"

  FM_HOME="$home" FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/first-drain.out" \
    || fail "first handling drain failed"
  ack_wakes "$state" || fail "first handling acknowledgement failed"
  append_wake "$state" check startup-network 'check: startup-network during handling gap'

  start_rearm_arm "$home" "$state" "$fakebin" "$dir/gap-arm.out"
  wait_for_exit "$ARM_PID" "$REARM_EXIT_POLLS" || fail "successor missed the wake queued in the delivery gap"
  grep -F 'check: rearm-resurface' "$dir/gap-arm.out" >/dev/null \
    || fail "delivery-gap successor did not emit one recovery wake: $(cat "$dir/gap-arm.out")"

  FM_HOME="$home" FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/gap-drain.out" \
    || fail "delivery-gap recovery drain failed"
  grep "$(printf '\tcheck\tstartup-network\t')" "$dir/gap-drain.out" >/dev/null \
    || fail "wake queued in the delivery gap was not drained"
  ack_wakes "$state" || fail "delivery-gap handling acknowledgement failed"

  start_rearm_arm "$home" "$state" "$fakebin" "$dir/stable-successor.out"
  is_live_non_zombie "$ARM_PID" || fail "successor looped after the delivery gap was drained"
  kill "$ARM_PID" 2>/dev/null || true
  wait "$ARM_PID" 2>/dev/null || true
  pass "watch-arm: a wake queued after handling drain is recovered once at successor arm"
}

test_interrupted_handling_is_redrained_on_rearm() {
  local dir home state fakebin first_arm recovery_arm sequence generation handling_watcher_pid handling_generation generation_replay
  dir=$(make_case interrupted-handling-redrain)
  home="$dir/home"
  state="$dir/state"
  fakebin="$dir/fakebin"
  mkdir -p "$home/data"

  start_rearm_arm "$home" "$state" "$fakebin" "$dir/first-arm.out"
  first_arm=$ARM_PID
  is_live_non_zombie "$first_arm" || fail "interrupted-handling fixture watcher did not stay live"
  printf 'done: wake whose handling is interrupted\n' > "$state/interrupted.status"
  wait_for_exit "$first_arm" "$REARM_EXIT_POLLS" || fail "fixture watcher did not deliver its wake"
  grep "$(printf '\tsignal\tinterrupted.status\t')" "$state/.wake-queue" >/dev/null \
    || fail "delivered wake was not durable before handling"

  start_rearm_arm "$home" "$state" "$fakebin" "$dir/crash-gap-recovery-arm.out"
  wait_for_exit "$ARM_PID" "$REARM_EXIT_POLLS" || fail "re-arm after a pre-successor crash stranded the durable wake"
  recovery_arm=$ARM_PID
  grep -F 'check: rearm-resurface' "$dir/crash-gap-recovery-arm.out" >/dev/null \
    || fail "re-arm after a pre-successor crash did not re-surface the durable wake"
  grep "$(printf '\tsignal\tinterrupted.status\t')" "$state/.wake-queue" >/dev/null \
    || fail "pre-successor crash recovery removed the unacknowledged durable wake"
  case "$(cat "$state/.watcher-down" 2>/dev/null || true)" in
    pending:downtime:*|announced:downtime:*) ;;
    *) fail "reason emission marked recovery handled before a successor was established" ;;
  esac
  generation_before=$(recovery_marker_generation "$state/.watcher-down")
  [ -n "$generation_before" ] || fail "crash-gap recovery left no recovery generation"

  start_rearm_arm "$home" "$state" "$fakebin" "$dir/reason-emit-crash-replay.out"
  is_live_non_zombie "$ARM_PID" || fail "an unchanged announced episode woke again on restart"
  ! grep -F 'check: rearm-resurface' "$dir/reason-emit-crash-replay.out" >/dev/null \
    || fail "a restart repeated the already-announced recovery"
  generation_replay=$(recovery_marker_generation "$state/.watcher-down")
  [ "$generation_replay" = "$generation_before" ] \
    || fail "an unchanged restart replaced the announced recovery generation"
  grep "$(printf '\tsignal\tinterrupted.status\t')" "$state/.wake-queue" >/dev/null \
    || fail "an unchanged restart removed the unacknowledged durable wake"
  kill -TERM "$ARM_PID" 2>/dev/null || fail "could not stop the quiet restart"
  wait "$ARM_PID" 2>/dev/null || true

  start_rearm_arm "$home" "$state" "$fakebin" "$dir/handling-successor-arm.out" "$recovery_arm"
  is_live_non_zombie "$ARM_PID" \
    || fail "expected handling successor looped on the pending durable wake"
  case "$(cat "$state/.watcher-down" 2>/dev/null || true)" in
    announced:downtime:*|pending:downtime:*) ;;
    *) fail "successor launch marked recovery handled before prompt delivery" ;;
  esac
  handling_generation=$(recovery_marker_generation "$state/.watcher-down")
  handling_watcher_pid=$(sed -n 's/^watcher: started pid=\([0-9][0-9]*\).* recovery-generation=.*$/\1/p' "$dir/handling-successor-arm.out")
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" "$WATCH_ARM" --handling-delivered "$handling_generation" \
    --watcher-pid "$handling_watcher_pid" \
    || fail "confirmed prompt delivery did not begin handling"
  case "$(cat "$state/.watcher-down" 2>/dev/null || true)" in
    pending:handling:"$handling_generation"|announced:handling:"$handling_generation") ;;
    *) fail "confirmed prompt delivery did not transition its recovery generation" ;;
  esac
  ! grep -F 'check: rearm-resurface' "$dir/handling-successor-arm.out" >/dev/null \
    || fail "expected handling successor emitted a recursive recovery wake"
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/interrupted-drain.out" \
    2> "$dir/interrupted-drain.err" || fail "handling drain did not expose the durable wake"
  grep "$(printf '\tsignal\tinterrupted.status\t')" "$dir/interrupted-drain.out" >/dev/null \
    || fail "handling drain did not present the durable wake"
  grep "$(printf '\tsignal\tinterrupted.status\t')" "$state/.wake-queue" >/dev/null \
    || fail "interrupted handling removed the unacknowledged durable wake"
  is_live_non_zombie "$ARM_PID" || fail "handling drain stopped its live successor"

  kill -TERM "$ARM_PID" 2>/dev/null || fail "could not interrupt the handling successor"
  wait "$ARM_PID" 2>/dev/null || true
  case "$(cat "$state/.watcher-down" 2>/dev/null || true)" in
    pending:downtime:*|announced:downtime:*) ;;
    *) fail "interrupted pre-handling successor did not persist downtime recovery" ;;
  esac

  start_rearm_arm "$home" "$state" "$fakebin" "$dir/recovery-arm.out"
  wait_for_exit "$ARM_PID" "$REARM_EXIT_POLLS" || fail "successor after interruption did not re-surface the pending wake"
  grep -F 'check: rearm-resurface' "$dir/recovery-arm.out" >/dev/null \
    || fail "successor after interruption did not emit durable recovery"
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/replay-drain.out" \
    2> "$dir/replay-drain.err" || fail "successor could not re-drain the interrupted wake"
  grep "$(printf '\tsignal\tinterrupted.status\t')" "$dir/replay-drain.out" >/dev/null \
    || fail "successor did not re-drain the still-durable wake"
  sequence=$(fm_test_wake_sequence_or_recovery "$dir/replay-drain.out" "$dir/replay-drain.err")
  generation=$(fm_test_wake_generation "$dir/replay-drain.err")
  [ -n "$sequence" ] && [ -n "$generation" ] \
    || fail "re-drain did not emit a generation-bound post-handling acknowledgement command"
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack "$sequence" \
    --recovery-generation "$generation" \
    || fail "completed replay could not acknowledge the handled wake"
  [ ! -s "$state/.wake-queue" ] || fail "acknowledged replay remained in the durable queue"
  pass "watch-arm: interrupted handling leaves its wake durable for successor re-drain"
}

test_malformed_marker_is_quarantined_once() {
  local dir home state fakebin invalid_count
  dir=$(make_case malformed-downtime-marker)
  home="$dir/home"
  state="$dir/state"
  fakebin="$dir/fakebin"
  mkdir -p "$home/data" "$state/.watcher-down"
  printf 'foreign state\n' > "$state/.watcher-down/payload"

  start_rearm_arm "$home" "$state" "$fakebin" "$dir/recovery-arm.out"
  wait_for_exit "$ARM_PID" "$REARM_EXIT_POLLS" || fail "malformed marker did not produce a bounded recovery wake"
  grep -F 'check: rearm-resurface' "$dir/recovery-arm.out" >/dev/null \
    || fail "malformed marker did not emit the recovery wake"
  invalid_count=$(find "$state" -maxdepth 1 -type d -name '.watcher-down.invalid.*' | wc -l | tr -d '[:space:]')
  [ "$invalid_count" -eq 1 ] || fail "malformed marker was not quarantined exactly once"

  FM_HOME="$home" FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/recovery-drain.out" \
    || fail "malformed-marker recovery drain failed"
  ack_wakes "$state" || fail "malformed-marker handling acknowledgement failed"
  start_rearm_arm "$home" "$state" "$fakebin" "$dir/stable-successor.out"
  is_live_non_zombie "$ARM_PID" || fail "malformed marker caused a persistent recovery loop"
  kill "$ARM_PID" 2>/dev/null || true
  wait "$ARM_PID" 2>/dev/null || true
  pass "watch-arm: malformed recovery state is quarantined without a successor loop"
}

test_recovery_consumption_serializes_queue_publication() {
  local dir home state fakebin
  dir=$(make_case recovery-consumption-race)
  home="$dir/home"
  state="$dir/state"
  fakebin="$dir/fakebin"
  mkdir -p "$home/data"
  printf 'acked:handling:fixture\n' > "$state/.watcher-down"

  start_rearm_arm "$home" "$state" "$fakebin" "$dir/arm.out"
  is_live_non_zombie "$ARM_PID" || fail "acknowledged recovery fixture did not remain live"
  append_wake "$state" check startup-network 'check: concurrent startup-network' \
    || fail "concurrent queue publication failed"
  wait_for_exit "$ARM_PID" "$REARM_EXIT_POLLS" \
    || fail "watcher missed publication after an acknowledged recovery handoff"
  grep -F 'check: rearm-resurface' "$dir/arm.out" >/dev/null \
    || fail "publisher did not restore recovery evidence"
  grep "$(printf '\tcheck\tstartup-network\t')" "$state/.wake-queue" >/dev/null \
    || fail "publisher did not durably append its wake"
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/drain.out" \
    || fail "publisher recovery drain failed"
  grep "$(printf '\tcheck\tstartup-network\t')" "$dir/drain.out" >/dev/null \
    || fail "publisher wake was not surfaced and drained"
  ack_wakes "$state" || fail "publisher handling acknowledgement failed"
  pass "watch-arm: publication after recovery handoff is surfaced"
}

test_restart_preserves_recovery_across_reused_pid_lock() {
  local dir home state fakebin armout unrelated owner
  dir=$(make_case restart-reused-pid-recovery)
  home="$dir/home"
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  owner="$state/.watch.lock.owner.fixture"
  mkdir -p "$home/data" "$owner"

  sleep 300 &
  unrelated=$!
  printf '%s\n' "$unrelated" > "$owner/pid"
  printf '%s\n' "$home" > "$owner/fm-home"
  printf '%s\n' "$WATCH" > "$owner/watcher-path"
  printf '%s\n' 'reused-pid-does-not-match' > "$owner/pid-identity"
  ln -s "$owner" "$state/.watch.lock"
  # A reused PID alone is not an actionable wake. Keep a legacy durable
  # row from the stopped watcher so restart must publish its recovery.
  printf '1\t1\tcheck\treused-pid-pending\tcheck: pending before restart\n' > "$state/.wake-queue"

  start_rearm_arm "$home" "$state" "$fakebin" "$armout"
  wait_for_exit "$ARM_PID" "$REARM_EXIT_POLLS" \
    || fail "restart did not surface recovery after clearing a reused-pid lock: $(cat "$armout")"
  grep -F 'check: rearm-resurface' "$armout" >/dev/null \
    || fail "restart cleared reused-pid lock evidence without a recovery wake: $(cat "$armout")"
  grep -F 'reused-pid-pending' "$state/.wake-queue" >/dev/null || fail "restart lost the pending wake"
  is_live_non_zombie "$unrelated" || fail "restart signaled the unrelated process whose pid was reused"
  kill "$unrelated" 2>/dev/null || true
  wait "$unrelated" 2>/dev/null || true
  pass "watch-arm: restart publishes recovery before clearing a reused-pid watcher lock"
}

test_markerless_legacy_queue_is_recovered_on_arm() {
  local dir home state fakebin row
  dir=$(make_case markerless-legacy-arm)
  home="$dir/home"
  state="$dir/state"
  fakebin="$dir/fakebin"
  mkdir -p "$home/data"
  row=$(printf '1700000000\t7\tcheck\tlegacy-process-event\tcheck: legacy process-event')
  printf '%s\n' "$row" > "$state/.wake-queue"

  start_rearm_arm "$home" "$state" "$fakebin" "$dir/arm.out"
  wait_for_exit "$ARM_PID" "$REARM_EXIT_POLLS" || fail "markerless legacy queue was stranded at re-arm"
  grep -F 'check: rearm-resurface' "$dir/arm.out" >/dev/null \
    || fail "markerless legacy queue did not trigger recovery"
  case "$(cat "$state/.watcher-down" 2>/dev/null || true)" in
    pending:downtime:*|announced:downtime:*) ;;
    *) fail "markerless legacy queue was not adopted into downtime recovery" ;;
  esac
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/drain.out" \
    || fail "adopted legacy queue could not be drained"
  grep -F "$row" "$dir/drain.out" >/dev/null \
    || fail "adopted legacy wake was not presented"
  ack_wakes "$state" || fail "adopted legacy wake could not be acknowledged"
  pass "watch-arm: markerless legacy queues are adopted and recovered"
}

test_idle_lavish_source_stays_quiet_until_result() {
  local dir home state fakebin source trigger idle_out
  dir=$(make_case idle-lavish-source)
  home="$dir/home"
  state="$dir/state"
  fakebin="$dir/fakebin"
  source="$dir/lavish-source.sh"
  trigger="$dir/result-ready"
  idle_out="$dir/idle-arm.out"
  mkdir -p "$home/data"
  cat > "$source" <<'SH'
#!/usr/bin/env bash
set -u
trigger=$1
i=0
while [ ! -e "$trigger" ] && [ "$i" -lt 400 ]; do
  sleep 0.05
  i=$((i + 1))
done
[ -e "$trigger" ] || exit 1
cat <<'RESULT'
session:
  status: feedback
  session_ended: true
prompts[1]{tag,prompt}:
  feedback,"real review result"
RESULT
SH
  chmod +x "$source"

  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    "$ROOT/bin/fm-procevent.sh" register lavish idle-lavish -- "$source" "$trigger" \
    >/dev/null || fail "could not register the Lavish fixture source"
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    "$ROOT/bin/fm-procevent.sh" reconcile >/dev/null \
    || fail "could not start the Lavish fixture source"
  printf 'pending:downtime:idle-lavish.1.fixture\n' > "$state/.watcher-down"

  FM_ROOT_OVERRIDE="$ROOT" start_rearm_arm "$home" "$state" "$fakebin" "$idle_out"
  wait_for_file_text "$state/.watch-triage.log" 'watcher rearmed; no immediate queued event delivered' \
    || fail "the idle Lavish source did not finish quiet recovery: $(cat "$idle_out")"
  [ ! -s "$state/.wake-queue" ] \
    || fail "the idle Lavish source produced a wake before any result"
  grep -Fxq 'announced:downtime:idle-lavish.1.fixture' "$state/.watcher-down" \
    || fail "quiet recovery did not retain the announced Lavish generation"
  is_live_non_zombie "$ARM_PID" || fail "the arm did not keep supervising the idle source"
  ! grep -F 'check: rearm-resurface' "$idle_out" >/dev/null \
    || fail "the idle live Lavish source emitted a repeated recovery wake"

  : > "$trigger"
  wait_for_exit "$ARM_PID" 120 \
    || fail "the live Lavish result did not wake the supervising arm"
  grep -F 'check: process-event result captured: procevent:idle-lavish:1' "$idle_out" >/dev/null \
    || fail "the live Lavish result did not surface promptly: $(cat "$idle_out")"
  grep "$(printf '\tcheck\tprocevent:idle-lavish:1\t')" "$state/.wake-queue" >/dev/null \
    || fail "the live Lavish result was not durable before its wake"
  pass "watch-arm: an idle Lavish source stays quiet and its real result wakes promptly"
}

test_append_wakes_live_announced_watcher() {
  local dir home state fakebin idle_out
  dir=$(make_case append-after-empty-recovery)
  home="$dir/home"
  state="$dir/state"
  fakebin="$dir/fakebin"
  idle_out="$dir/idle-arm.out"
  mkdir -p "$home/data"
  printf 'pending:downtime:append-after-empty.fixture\n' > "$state/.watcher-down"

  start_rearm_arm "$home" "$state" "$fakebin" "$idle_out"
  wait_for_file_text "$state/.watch-triage.log" 'watcher rearmed; no immediate queued event delivered' \
    || fail "the initial empty recovery did not settle quietly: $(cat "$idle_out")"
  grep -Fxq 'announced:downtime:append-after-empty.fixture' "$state/.watcher-down" \
    || fail "quiet recovery did not retain the announced generation"
  [ ! -s "$state/.wake-queue" ] \
    || fail "the empty recovery unexpectedly queued durable work"
  ! grep -F 'check: rearm-resurface' "$idle_out" >/dev/null \
    || fail "the empty recovery unexpectedly woke the primary"
  is_live_non_zombie "$ARM_PID" \
    || fail "the announced empty recovery did not leave a live watcher"
  append_wake "$state" check inbox:fixture 'check: captain inbox note fixture' \
    || fail "the generic producer could not append its wake"
  wait_for_exit "$ARM_PID" 80 \
    || fail "the live watcher stranded work appended after an empty recovery"
  grep -F 'check: rearm-resurface' "$idle_out" >/dev/null \
    || fail "the appended wake did not reopen recovery: $(cat "$idle_out")"
  grep "$(printf '\tcheck\tinbox:fixture\t')" "$state/.wake-queue" >/dev/null \
    || fail "the appended wake was not durable when recovery surfaced"
  pass "watch-arm: appending work reopens an announced empty recovery"
}

test_append_wakes_handling_successor() {
  local phase=$1 seq_state=${2:-intact} repeat=${3:-fresh}
  local dir home state fakebin predecessor successor generation watcher_pid pair sequence
  local new_key=inbox:second new_payload='check: captain inbox note second' datebin real_date inherited_row
  dir=$(make_case "append-handling-$phase-$seq_state-$repeat")
  home="$dir/home"
  state="$dir/state"
  fakebin="$dir/fakebin"
  mkdir -p "$home/data"
  append_wake "$state" check inbox:zeroth 'check: captain inbox note zeroth'
  append_wake "$state" check inbox:first 'check: captain inbox note first'
  inherited_row=$(head -n 1 "$state/.wake-queue")
  start_rearm_arm "$home" "$state" "$fakebin" "$dir/first.out"
  wait_for_exit "$ARM_PID" "$REARM_EXIT_POLLS" || fail "first inbox wake did not surface"
  predecessor=$ARM_PID
  start_rearm_arm "$home" "$state" "$fakebin" "$dir/successor.out" "$predecessor"
  successor=$ARM_PID
  generation=$(recovery_marker_generation "$state/.watcher-down")
  watcher_pid=$(cat "$state/.watch.lock/pid")
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" "$WATCH_ARM" --handling-delivered "$generation" \
    --watcher-pid "$watcher_pid" || fail "could not confirm first notification delivery"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/drain.out" 2> "$dir/drain.err"
  [ "$(awk -F '\t' '$3 == "check" && $4 ~ /^inbox:/ { n++ } END { print n+0 }' "$dir/drain.out")" -eq 2 ] \
    || fail "first drain did not present both inherited notices"
  # Outlast two real polls: the inherited row alone must not loop.
  sleep 3
  is_live_non_zombie "$successor" || fail "successor repeated the inherited notification"
  if [ "$phase" = after-ack ]; then
    ack_drain_output "$state" "$dir/drain.out" "$dir/drain.err" || fail "inherited notices could not be acknowledged"
    [ ! -s "$state/.wake-queue" ] || fail "inherited rows were not acknowledged"
  fi
  # A lost or unreadable counter must not let a new row look inherited.
  case "$seq_state" in
    missing) rm -f "$state/.wake-queue.seq" ;;
    malformed) printf 'not-a-sequence\n' > "$state/.wake-queue.seq" ;;
  esac
  datebin=
  if [ "$repeat" = identical ]; then
    # Re-append the first inherited row's kind, key, and payload inside its
    # epoch second, so the reused sequence makes the new row byte-identical.
    new_key=inbox:zeroth
    new_payload='check: captain inbox note zeroth'
    datebin="$dir/datebin"
    mkdir -p "$datebin"
    real_date=$(command -v date)
    cat > "$datebin/date" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = +%s ]; then
  printf '%s\n' "${inherited_row%%$'\t'*}"
else
  exec "$real_date" "\$@"
fi
SH
    chmod +x "$datebin/date"
  fi
  PATH="${datebin:+$datebin:}$PATH" append_wake "$state" check "$new_key" "$new_payload"
  if [ "$repeat" = identical ]; then
    [ "$(head -n 1 "$state/.wake-queue")" = "$inherited_row" ] \
      || fail "re-append was not byte-identical to the inherited row"
  fi
  if [ "$phase" = before-ack ]; then
    ack_drain_output "$state" "$dir/drain.out" "$dir/drain.err" || fail "inherited notices could not be acknowledged"
  fi
  wait_for_exit "$successor" 100 || fail "handling successor stranded the second inbox wake ($phase)"
  grep -F 'check: rearm-resurface' "$dir/successor.out" >/dev/null \
    || fail "successor did not notify about new work"
  grep "$(printf '\tcheck\t%s\t' "$new_key")" "$state/.wake-queue" >/dev/null \
    || fail "notification or old acknowledgement consumed the second message"
  start_rearm_arm "$home" "$state" "$fakebin" "$dir/next.out" "$successor"
  ack_wakes "$state" || fail "could not acknowledge the second message"
  sleep 3
  is_live_non_zombie "$ARM_PID" || fail "next successor repeated already-handled work"
  [ ! -s "$state/.wake-queue" ] || fail "handled queue was not drained"
  kill -TERM "$ARM_PID"
  wait "$ARM_PID" 2>/dev/null || true
  pass "watch-arm: handling successor delivers $repeat new inbox work $phase ($seq_state counter) without consuming or looping"
}

# Exercise the handling-window recovery invariant owned by
# docs/watcher-continuity.md through real watcher processes.
test_handling_window_close_keeps_the_acknowledgement_valid() {
  local dir home state fakebin pair sequence generation
  dir=$(make_case handling-window-close-acknowledgement)
  home="$dir/home"
  state="$dir/state"
  fakebin="$dir/fakebin"
  mkdir -p "$home/data"

  start_rearm_arm "$home" "$state" "$fakebin" "$dir/first-arm.out"
  is_live_non_zombie "$ARM_PID" || fail "handling-window fixture watcher did not stay live"
  printf 'done: wake handled while a watcher cycle closes\n' > "$state/handled.status"
  wait_for_exit "$ARM_PID" "$REARM_EXIT_POLLS" || fail "fixture watcher did not deliver its wake"
  grep "$(printf '\tsignal\thandled.status\t')" "$state/.wake-queue" >/dev/null \
    || fail "delivered wake was not durable before handling"

  FM_HOME="$home" FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/drain.out" 2> "$dir/drain.err" \
    || fail "handling drain did not present the durable wake"
  pair=$(drain_ack_pair "$dir/drain.out" "$dir/drain.err") \
    || fail "drain did not print a generation-bound acknowledgement command"
  sequence=${pair%%$'\t'*}
  generation=${pair##*$'\t'}

  # One full watcher cycle appends a wake and then closes inside the handling window.
  start_rearm_arm "$home" "$state" "$fakebin" "$dir/handling-window-arm.out"
  is_live_non_zombie "$ARM_PID" || fail "handling-window watcher did not stay live"
  printf 'done: wake published during handling\n' > "$state/during-handling.status"
  wait_for_exit "$ARM_PID" "$REARM_EXIT_POLLS" || fail "handling-window watcher did not deliver its wake"
  grep "$(printf '\tsignal\tduring-handling.status\t')" "$state/.wake-queue" >/dev/null \
    || fail "handling-window watcher did not durably append its wake"

  [ "$(cat "$state/.watcher-down" 2>/dev/null || true)" = "pending:downtime:$generation" ] \
    || fail "repeated publications during handling replaced the outstanding recovery generation"
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack "$sequence" \
    --recovery-generation "$generation" 2> "$dir/ack.err" \
    || fail "the printed acknowledgement was rejected after repeated publications: $(cat "$dir/ack.err")"
  ! grep "$(printf '\tsignal\thandled.status\t')" "$state/.wake-queue" >/dev/null \
    || fail "the acknowledged wake was not consumed"
  grep "$(printf '\tsignal\tduring-handling.status\t')" "$state/.wake-queue" >/dev/null \
    || fail "the newer handling-window wake was over-consumed"

  FM_HOME="$home" FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/remaining-drain.out" \
    2> "$dir/remaining-drain.err" || fail "remaining wake could not be re-drained"
  pair=$(drain_ack_pair "$dir/remaining-drain.out" "$dir/remaining-drain.err") \
    || fail "remaining drain did not print an acknowledgement command"
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack "${pair%%$'\t'*}" \
    --recovery-generation "${pair##*$'\t'}" \
    || fail "remaining handling-window wake could not be acknowledged"
  [ ! -s "$state/.wake-queue" ] || fail "remaining wake was not consumed"
  case "$(cat "$state/.watcher-down" 2>/dev/null || true)" in
    acked:*) ;;
    *) fail "the handled recovery episode was not retired" ;;
  esac

  # The next arm must supervise rather than spend its whole cycle on recovery.
  start_rearm_arm "$home" "$state" "$fakebin" "$dir/next-arm.out"
  is_live_non_zombie "$ARM_PID" \
    || fail "the watcher armed after acknowledgement died inside its first cycle"
  ! grep -F 'check: rearm-resurface' "$dir/next-arm.out" >/dev/null \
    || fail "the watcher armed after acknowledgement re-announced a retired recovery"
  printf 'blocked: a later wake the live watcher must still surface\n' > "$state/later.status"
  wait_for_exit "$ARM_PID" "$REARM_EXIT_POLLS" || fail "the live watcher did not surface a later wake"
  grep -q '^signal:' "$dir/next-arm.out" \
    || fail "the watcher armed after acknowledgement never reached real supervision work: $(cat "$dir/next-arm.out")"
  pass "watch-arm: a watcher close during handling keeps the printed acknowledgement valid"
}

# Exercise the moved-generation recovery invariant owned by
# docs/watcher-continuity.md through real watcher processes.
test_moved_generation_acknowledgement_is_self_healing() {
  local dir home state fakebin pair first_sequence first_generation second_generation
  dir=$(make_case moved-generation-acknowledgement)
  home="$dir/home"
  state="$dir/state"
  fakebin="$dir/fakebin"
  mkdir -p "$home/data"

  start_rearm_arm "$home" "$state" "$fakebin" "$dir/first-arm.out"
  is_live_non_zombie "$ARM_PID" || fail "moved-generation fixture watcher did not stay live"
  printf 'done: first handled wake\n' > "$state/first.status"
  wait_for_exit "$ARM_PID" "$REARM_EXIT_POLLS" || fail "fixture watcher did not deliver its first wake"
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/first-drain.out" \
    2> "$dir/first-drain.err" || fail "first drain did not present the durable wake"
  pair=$(drain_ack_pair "$dir/first-drain.out" "$dir/first-drain.err") \
    || fail "first drain did not print a generation-bound acknowledgement command"
  first_sequence=${pair%%$'\t'*}
  first_generation=${pair##*$'\t'}
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack "$first_sequence" \
    --recovery-generation "$first_generation" \
    || fail "the first handled wake could not be acknowledged"

  # A retired episode does not freeze the generation: the next one is its own.
  start_rearm_arm "$home" "$state" "$fakebin" "$dir/second-arm.out"
  is_live_non_zombie "$ARM_PID" || fail "second fixture watcher did not stay live"
  printf 'done: second wake in a newer recovery episode\n' > "$state/second.status"
  wait_for_exit "$ARM_PID" "$REARM_EXIT_POLLS" || fail "second fixture watcher did not deliver its wake"
  second_generation=$(sed -n 's/^pending:downtime:\(.*\)$/\1/p' "$state/.watcher-down")
  [ -n "$second_generation" ] || fail "a wake after acknowledgement did not open a recovery episode"
  [ "$second_generation" != "$first_generation" ] \
    || fail "an acknowledged episode kept its generation instead of opening a new one"

  # Replaying the stale pair must not fail, must not over-consume, and must not
  # retire the newer episode.
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack "$first_sequence" \
    --recovery-generation "$first_generation" 2> "$dir/stale-ack.err" \
    || fail "a replayed stale acknowledgement was rejected instead of degrading safely"
  grep -F 'drain again' "$dir/stale-ack.err" >/dev/null \
    || fail "a moved recovery generation did not name its remedy: $(cat "$dir/stale-ack.err")"
  grep "$(printf '\tsignal\tsecond.status\t')" "$state/.wake-queue" >/dev/null \
    || fail "a stale acknowledgement consumed an unseen wake"
  [ "$(cat "$state/.watcher-down" 2>/dev/null || true)" = "pending:downtime:$second_generation" ] \
    || fail "a stale acknowledgement retired the newer recovery episode"

  # An arbitrary sequence cannot consume another notice.
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack 999 \
    --recovery-generation "$first_generation" 2> "$dir/stale-consume.err" \
    || fail "a stale acknowledgement failed"
  grep "$(printf '\tsignal\tsecond.status\t')" "$state/.wake-queue" >/dev/null \
    || fail "an unrelated sequence consumed the pending notice"
  [ "$(cat "$state/.watcher-down" 2>/dev/null || true)" = "pending:downtime:$second_generation" ] \
    || fail "an unrelated sequence retired the pending episode"

  # Following the printed remedy closes the episode, so the loop is self-healing.
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/redrain.out" \
    2> "$dir/redrain.err" || fail "the remedy re-drain did not run"
  pair=$(drain_ack_pair "$dir/redrain.out" "$dir/redrain.err") \
    || fail "the remedy re-drain did not print the newer acknowledgement command"
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack "${pair%%$'\t'*}" \
    --recovery-generation "${pair##*$'\t'}" \
    || fail "the newer recovery episode could not be acknowledged"
  case "$(cat "$state/.watcher-down" 2>/dev/null || true)" in
    acked:*) ;;
    *) fail "following the printed remedy did not retire the newer recovery episode" ;;
  esac
  pass "watch-arm: a moved recovery generation preserves unseen rows and names its remedy"
}

# The supervision host ends its own cycle on purpose; --stop is the home-scoped
# stop without a re-arm, and the stopped watcher publishes downtime as any
# close does, so the owner's rewake can commit.
test_stop_ends_the_home_watcher_and_publishes_downtime() {
  local dir home state fakebin out status
  dir="$TMP_ROOT/stop-home-watcher"
  home="$dir/home"
  state="$home/state"
  fakebin=$(make_case stop-home-watcher-bin)/fakebin
  mkdir -p "$state"
  FM_HOME="$home" start_seed_watcher "$state" "$fakebin" "$dir/watch.out"
  out=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$state" "$WATCH_ARM" --stop 2>&1); status=$?
  expect_code 0 "$status" "--stop of a live home watcher must succeed"
  assert_contains "$out" "watcher: stopped pid=$SEED_PID" "--stop must name the watcher it stopped"
  wait_for_exit "$SEED_PID" 50 >/dev/null 2>&1 || true
  kill -0 "$SEED_PID" 2>/dev/null && fail "--stop left the home watcher running"
  case "$(cat "$state/.watcher-down" 2>/dev/null)" in
    pending:downtime:*|announced:downtime:*) ;;
    *) fail "--stop did not leave downtime published: $(cat "$state/.watcher-down" 2>/dev/null)" ;;
  esac
  out=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$state" "$WATCH_ARM" --stop 2>&1); status=$?
  expect_code 0 "$status" "--stop with no watcher must succeed"
  assert_contains "$out" "watcher: none running" "--stop with no watcher must say so"
  pass "watch-arm: --stop ends only this home's watcher, publishes downtime, and reports when none runs"
}

# --take-over stops only a watcher that the named arm itself owns. The seed
# watcher here is this shell's child, so naming any other process leaves it
# running and the arm attaches to it exactly as a plain arm does.
test_take_over_attaches_to_a_cycle_the_named_arm_does_not_own() {
  local dir state fakebin armout other status
  dir=$(make_case take-over-not-owner)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  FM_HOME="$dir" start_seed_watcher "$state" "$fakebin" "$dir/watch.out"
  sleep 60 &
  other=$!
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" "$WATCH_ARM" --take-over 2>/dev/null
  status=$?
  expect_code 2 "$status" "--take-over without an arm pid must be refused"
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_ARM_ATTACH_POLL=0.1 \
    "$WATCH_ARM" --take-over "$other" > "$armout" &
  ARM_PID=$!
  wait_for_file_text "$armout" "watcher: attached pid=$SEED_PID" \
    || fail "--take-over of a cycle the named arm does not own did not attach: $(cat "$armout")"
  sleep 1
  is_live_non_zombie "$SEED_PID" || fail "--take-over stopped a watcher the named arm does not own"
  [ "$(cat "$state/.watch.lock/pid" 2>/dev/null)" = "$SEED_PID" ] || fail "--take-over moved a lock it does not own"
  kill -TERM "$ARM_PID" "$SEED_PID" "$other" 2>/dev/null || true
  wait_for_exit "$ARM_PID" 50 >/dev/null 2>&1 || true
  wait_for_exit "$SEED_PID" 50 >/dev/null 2>&1 || true
  wait "$other" 2>/dev/null || true
  pass "watch-arm: --take-over attaches to a cycle the named arm does not own and leaves it running"
}

# --take-over stops the named real arm's watcher, as it would a successor
# left for main, and owns a fresh cycle. The stop must not open recovery over an episode
# main already acknowledged, and must not hide work still queued.
test_take_over_owns_a_fresh_cycle_and_keeps_queued_work_surfacing() {
  local dir state fakebin armout status owner
  dir=$(make_case take-over-owner)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"

  # Main acknowledged everything: the fresh cycle stays quiet.
  start_rearm_arm "$dir" "$state" "$fakebin" "$dir/owner.out" "$$"
  owner=$ARM_PID
  SEED_PID=$(cat "$state/.watch.lock/pid")
  append_wake "$state" signal take-over "signal: fixture handled by main"
  ack_wakes "$state" >/dev/null || fail "fixture: main could not acknowledge the handled wake"
  case "$(cat "$state/.watcher-down" 2>/dev/null)" in acked:*) ;; *) fail "fixture: the episode was not acknowledged" ;; esac
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" \
    FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$WATCH_ARM" --take-over "$owner" > "$armout" &
  ARM_PID=$!
  wait_for_file_text "$armout" 'watcher: started pid=' \
    || fail "--take-over did not own a fresh cycle: $(cat "$armout")"
  wait_for_exit "$SEED_PID" 50 >/dev/null 2>&1 || true
  ! is_live_non_zombie "$SEED_PID" || fail "--take-over left the watcher it took over running"
  [ "$(cat "$state/.watch.lock/pid" 2>/dev/null)" != "$SEED_PID" ] || fail "--take-over did not take the lock"
  sleep 3
  is_live_non_zombie "$ARM_PID" || fail "the taken-over cycle closed with no new work: $(cat "$armout")"
  case "$(cat "$state/.watcher-down" 2>/dev/null)" in
    acked:*) ;;
    *) fail "the takeover opened a downtime episode: $(cat "$state/.watcher-down" 2>/dev/null)" ;;
  esac
  grep -q 'reason=taken-over	.*successor=started:' "$state/.watch-cycle-exits.log" \
    || fail "the lifecycle ledger does not link the taken-over cycle to the one it started: $(cat "$state/.watch-cycle-exits.log")"
  kill -TERM "$ARM_PID" 2>/dev/null || true
  wait_for_exit "$ARM_PID" 50 >/dev/null 2>&1 || true

  # A wake still queued for main resurfaces from the cycle the arm took over.
  start_rearm_arm "$dir" "$state" "$fakebin" "$dir/owner2.out" "$$"
  owner=$ARM_PID
  SEED_PID=$(cat "$state/.watch.lock/pid")
  append_wake "$state" signal take-over "signal: fixture still queued for main"
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" \
    FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_ARM_CONFIRM_TIMEOUT="$REARM_CONFIRM_SECONDS" "$WATCH_ARM" --take-over "$owner" > "$armout" &
  ARM_PID=$!
  wait_for_exit "$ARM_PID" "$REARM_EXIT_POLLS"
  status=$?
  expect_code 0 "$status" "a takeover that resurfaces queued work closes cleanly"
  grep -q '^check: rearm-resurface' "$armout" \
    || fail "work queued for main did not resurface after the takeover: $(cat "$armout")"
  ! is_live_non_zombie "$SEED_PID" || fail "--take-over left the second watcher running"
  pass "watch-arm: --take-over owns a fresh cycle without a recovery wake and still surfaces queued work"
}

# Pause just after handover releases its snapshot locks, then fail the old
# watcher's secondmate tick write so it exits through cleanup before TERM lands.
# The ledger and recovery wake are public output contracts, not source probes.
test_take_over_preserves_downtime_from_watcher_self_exit() {
  local dir home state fakebin owner watcher armout acknowledged pending real_rm real_touch status i
  dir=$(make_case take-over-self-exit)
  home="$dir/home"
  mkdir -p "$home"
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  real_touch=$(command -v touch)
  printf '#!/usr/bin/env bash\nif [ "$*" = "%s/.secondmate-liveness-tick" ] && [ -e "%s/fail-tick" ]; then exit 1; fi\nexec "%s" "$@"\n' \
    "$state" "$dir" "$real_touch" > "$fakebin/touch"
  chmod +x "$fakebin/touch"
  FM_SECONDMATE_LIVENESS_SECS=1 start_rearm_arm "$home" "$state" "$fakebin" "$dir/owner.out" "$$"
  owner=$ARM_PID
  watcher=$(cat "$state/.watch.lock/pid")
  append_wake "$state" signal take-over "signal: fixture handled by main"
  ack_wakes "$state" >/dev/null || fail "fixture: could not acknowledge wake"
  acknowledged=$(cat "$state/.watcher-down")
  real_rm=$(command -v rm)
  # Only the taking arm gets this shim. Release the real queue lock before
  # exposing the barrier: the self-exiting watcher needs it for cleanup.
  mkdir -p "$dir/barrier-bin"
  printf '#!/usr/bin/env bash\n"%s" "$@"\n' "$real_rm" > "$dir/barrier-bin/rm"
  printf 'if [ "$*" = "-f %s/.wake-queue.lock" ]; then\n' "$state" >> "$dir/barrier-bin/rm"
  printf '  touch "%s/snapshot-read"\n  for ((i=0; i<700; i++)); do\n    [ -e "%s/release" ] && break\n    sleep 0.05\n  done\nfi\n' "$dir" "$dir" >> "$dir/barrier-bin/rm"
  chmod +x "$dir/barrier-bin/rm"
  PATH="$dir/barrier-bin:$fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_ARM_CONFIRM_TIMEOUT="$REARM_CONFIRM_SECONDS" \
    "$WATCH_ARM" --take-over "$owner" > "$armout" &
  ARM_PID=$!
  i=0
  while [ "$i" -lt 200 ] && [ ! -e "$dir/snapshot-read" ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -e "$dir/snapshot-read" ] || fail "takeover never reached its snapshot"
  touch "$dir/fail-tick"
  wait_for_exit "$owner" "$REARM_EXIT_POLLS"
  status=$?
  expect_code 1 "$status" "old watcher must fail through its own cleanup"
  ! is_live_non_zombie "$watcher" || fail "old watcher did not self-exit"
  grep -q "arm_pid=$owner	watcher_pid=$watcher.*exit_code=1	signal=none" "$state/.watch-cycle-exits.log" \
    || fail "owner did not record its watcher's non-signal failure"
  [ ! -s "$state/.wake-queue" ] || fail "self-exit unexpectedly queued a wake"
  ! grep -q "^$watcher	" "$state/.watch-deliveries.log" 2>/dev/null \
    || fail "self-exit unexpectedly delivered a wake"
  pending=$(cat "$state/.watcher-down")
  case "$pending" in pending:downtime:*) ;; *) fail "self-exit did not publish downtime" ;; esac
  append_wake "$state" check take-over-gap 'check: work arrived during takeover' \
    || fail "work could not be queued during the takeover"
  [ "$(cat "$state/.watcher-down")" = "$pending" ] \
    || fail "the append replaced the self-exit's pending generation"
  rm -f "$dir/fail-tick"
  touch "$dir/release"
  i=0
  while [ "$i" -lt "$REARM_REPORT_POLLS" ]; do
    grep -qE '^watcher: started pid=|^check: rearm-resurface' "$armout" && break
    is_live_non_zombie "$ARM_PID" || break
    sleep 0.05
    i=$((i + 1))
  done
  [ "$(cat "$state/.watcher-down")" != "$acknowledged" ] || fail "takeover restored the old acknowledgement"
  wait_for_exit "$ARM_PID" "$REARM_EXIT_POLLS"
  status=$?
  expect_code 0 "$status" "fresh takeover must surface recovery cleanly"
  assert_contains "$(cat "$armout")" 'check: rearm-resurface' "self-exit downtime must surface as recovery"
  grep -Fxq "announced:downtime:${pending##*:}" "$state/.watcher-down" \
    || fail "the takeover did not announce the self-exit's generation"
  grep -Fq "$(printf '\tcheck\ttake-over-gap\t')" "$state/.wake-queue" \
    || fail "the recovery wake lost the durable work"
  pass "watch-arm: takeover preserves self-exit downtime and surfaces a recovery wake"
}

test_downtime_marker_does_not_follow_symlink() {
  local dir home state fakebin armout watcher_pid sentinel
  dir=$(make_case downtime-marker-symlink)
  home="$dir/home"
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  sentinel="$dir/sentinel"
  mkdir -p "$home/data"

  start_rearm_arm "$home" "$state" "$fakebin" "$armout"
  is_live_non_zombie "$ARM_PID" || fail "symlink fixture watcher did not stay live"
  watcher_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
  printf 'must remain intact\n' > "$sentinel"
  ln -s "$sentinel" "$state/.watcher-down"
  kill -TERM "$watcher_pid" 2>/dev/null || fail "could not stop symlink fixture watcher"
  wait "$ARM_PID" 2>/dev/null || true

  [ "$(cat "$sentinel")" = "must remain intact" ] \
    || fail "downtime marker publication followed and truncated a symlink"
  [ -f "$state/.watcher-down" ] && [ ! -L "$state/.watcher-down" ] \
    || fail "downtime marker was not safely published as a regular file"
  pass "watch-arm: downtime marker publication does not follow symlinks"
}

# The watcher validates FM_PROCEVENT_LAUNCH_CONFIRM_SECONDS when it arms and
# refuses to arm on an unusable value. Under a running watcher that value would
# make every per-cycle reconcile refuse by name into a discarded stdout, so no
# source would ever start and the home would sit disarmed while presenting as
# supervised; refusing to arm is loud through the liveness guard instead. This
# drives the real arm entry and asserts the arm STOPPED - non-zero exit, no
# started line, no lock holder, no beacon - and that its refusal names the
# variable, so a validator that merely returned false somewhere would not pass.
test_arm_refuses_an_unusable_launch_confirm_window() {
  local dir home state fakebin armout status lock_pid
  dir=$(make_case confirm-window-refusal)
  home="$dir/home"
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  mkdir -p "$home/data"

  PATH="$fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_ARM_CONFIRM_TIMEOUT=5 FM_PROCEVENT_LAUNCH_CONFIRM_SECONDS=5s \
    "$WATCH_ARM" > "$armout" 2>&1 &
  ARM_PID=$!
  wait_for_exit "$ARM_PID" 200
  status=$?
  [ "$status" -ne 124 ] || fail "arm with an unusable confirm window never stopped: $(cat "$armout")"
  [ "$status" -ne 0 ] || fail "arm reported success with an unusable confirm window: $(cat "$armout")"
  grep -q '^watcher: FAILED' "$armout" \
    || fail "arm did not report the typed failure line: $(cat "$armout")"
  grep -qF 'FM_PROCEVENT_LAUNCH_CONFIRM_SECONDS' "$armout" \
    || fail "the refusal did not name the variable: $(cat "$armout")"
  grep -qF "must be whole seconds from 1 to 600" "$armout" \
    || fail "the refusal did not name the accepted range: $(cat "$armout")"
  ! grep -q '^watcher: started' "$armout" \
    || fail "arm reported a started watcher despite the refusal: $(cat "$armout")"
  [ ! -e "$state/.last-watcher-beat" ] \
    || fail "a refused watcher still published a liveness beacon"
  lock_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
  [ -z "$lock_pid" ] || ! kill -0 "$lock_pid" 2>/dev/null \
    || fail "a refused watcher is still running as pid $lock_pid"
  pass "watch-arm: an unusable launch confirm window refuses to arm by name"
}

# A watcher armed from a disposable no-mistakes validation checkout outlives the
# validation step and keeps writing the real home's state from a path about to be
# deleted (upstream #321). The arm must refuse before touching any state. The
# fixture reaches this checkout's real arm through a symlink whose logical path
# sits under .no-mistakes/worktrees/, with the test harness's own bypass cleared
# for this one launch.
test_arm_refuses_a_disposable_validation_checkout() {
  local dir home state fakebin armout status link
  dir=$(make_case disposable-checkout-refusal)
  home="$dir/home"
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  link="$dir/.no-mistakes/worktrees/run-1/firstmate"
  mkdir -p "$home/data" "$(dirname "$link")"
  ln -s "$ROOT" "$link"

  PATH="$fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_GATE_REFUSE_BYPASS='' \
    FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_ARM_CONFIRM_TIMEOUT=5 "$link/bin/fm-watch-arm.sh" > "$armout" 2>&1 &
  ARM_PID=$!
  wait_for_exit "$ARM_PID" 200
  status=$?
  [ "$status" -ne 124 ] || fail "arm from a disposable checkout never stopped: $(cat "$armout")"
  [ "$status" -ne 0 ] || fail "arm from a disposable checkout reported success: $(cat "$armout")"
  grep -q '^watcher: FAILED' "$armout" \
    || fail "arm did not report the typed failure line: $(cat "$armout")"
  grep -qF 'disposable validation checkout' "$armout" \
    || fail "the refusal did not name the disposable checkout: $(cat "$armout")"
  ! grep -q '^watcher: started' "$armout" \
    || fail "arm reported a started watcher despite the refusal: $(cat "$armout")"
  [ ! -e "$state/.last-watcher-beat" ] \
    || fail "a refused watcher still published a liveness beacon"
  [ ! -e "$state/.watch.lock" ] \
    || fail "a refused watcher still took the singleton lock"
  pass "watch-arm: a disposable validation checkout refuses to arm"
}

# Start a real watcher through the real arm for a temporary home and set
# WATCH_PID from the arm's started line. Both stdout and stderr land in <arm-out>
# so the watcher's own exit reason, which it logs to stderr, is readable there.
WATCH_PID=
start_owned_watcher() {  # <home> <state> <fakebin> <arm-out>
  local home=$1 state=$2 fakebin=$3 armout=$4 i
  PATH="$fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_ARM_CONFIRM_TIMEOUT="$REARM_CONFIRM_SECONDS" "$WATCH_ARM" > "$armout" 2>&1 &
  ARM_PID=$!
  i=0
  while [ "$i" -lt "$REARM_REPORT_POLLS" ]; do
    grep -q '^watcher: started pid=' "$armout" 2>/dev/null && break
    is_live_non_zombie "$ARM_PID" || break
    sleep 0.1
    i=$((i + 1))
  done
  WATCH_PID=$(sed -n 's/^watcher: started pid=\([0-9][0-9]*\).*/\1/p' "$armout" | head -1)
  [ -n "$WATCH_PID" ] || fail "arm did not start a watcher: $(cat "$armout")"
}

# The watcher is the arm's child, not this shell's, so wait on liveness only.
wait_for_pid_gone() {  # <pid> <polls>
  local pid=$1 limit=$2 i=0
  while [ "$i" -lt "$limit" ]; do
    is_live_non_zombie "$pid" || return 0
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

# A running watcher whose state directory is deleted (a torn-down temporary
# home) must exit after noticing the deletion with a logged reason, not run on
# as an orphan (upstream #4760). Allow for a slow CI runner finishing the cycle
# already in progress before its next FM_POLL=1 tick. A busy poll may spend
# longer than ten seconds in subprocesses on a contended CI runner.
# A step that fails because the state directory went after the last check,
# such as the singleton read racing the removal, still says why it exited.
test_a_step_failed_by_state_removal_reports_why() {
  local dir out expected
  dir=$(make_case exit-report)
  # shellcheck disable=SC2016 # Expanded by the inner shell.
  out=$(FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" bash -c '
    . "$1"
    mkdir -p "$WATCH_LOCK" && : > "$WATCH_LOCK/pid"
    watcher_exit_report 1
    echo intact
    rm -rf "$STATE"
    watcher_exit_report 0
    echo clean
    watcher_exit_report 1
    WATCHER_GONE_REPORTED=1 watcher_exit_report 1
  ' _ "$WATCH" 2>&1) || fail "exit report fixture failed: $out"
  expected="intact"$'\n'"clean"$'\n'"watcher: exiting - state directory no longer exists: $dir/state"
  [ "$out" = "$expected" ] || fail "a failed step after state removal gave no single reason: $out"
  pass 'a step failed by state removal reports why the watcher exited'
}

test_watcher_exits_when_its_state_directory_is_removed() {
  local dir home state fakebin armout real_ln
  dir=$(make_case "state-dir-removed-${1:-poll}")
  home="$dir/home"
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  mkdir -p "$home/data"
  if [ "${1:-}" = recovery ]; then
    real_ln=$(command -v ln)
    {
      printf '#!/usr/bin/env bash\nstate=%q\ntrigger=%q\nreal_ln=%q\n' "$state" "$dir/remove-during-recovery" "$real_ln"
      cat <<'SH'
for target in "$@"; do :; done
if [ "$target" = "$state/.watcher-down.lock" ] && [ -f "$trigger" ]; then
  rm -rf -- "$state"
  mv "$trigger" "$trigger.fired"
  exit 1
fi
exec "$real_ln" "$@"
SH
    } > "$fakebin/ln"
    chmod +x "$fakebin/ln"
  fi
  start_owned_watcher "$home" "$state" "$fakebin" "$armout"

  if [ "${1:-}" = recovery ]; then
    : > "$dir/remove-during-recovery"
  else
    rm -rf "$state"
  fi
  wait_for_pid_gone "$WATCH_PID" 400 \
    || { kill -TERM "$WATCH_PID" 2>/dev/null; fail "watcher pid $WATCH_PID outlived its deleted state directory"; }
  wait_for_exit "$ARM_PID" 100 >/dev/null 2>&1 || true
  grep -qF 'watcher: exiting - state directory' "$armout" \
    || fail "watcher did not log the state-gone exit reason: $(cat "$armout")"
  ! grep -q '^signal:\|^check:\|^stale:\|^heartbeat' "$armout" \
    || fail "a state-gone exit was reported as an actionable wake: $(cat "$armout")"
  [ "${1:-}" != recovery ] || [ -f "$dir/remove-during-recovery.fired" ] \
    || fail 'state deletion never interrupted recovery-marker acquisition'
  pass "watch-arm: a watcher exits when its state directory is removed"
}

# The same for a deleted home whose state directory still exists elsewhere: the
# lock is released through the ordinary cleanup so nothing stale is left behind.
test_watcher_exits_when_its_home_is_removed() {
  local dir home state fakebin armout
  dir=$(make_case home-removed)
  home="$dir/home"
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  mkdir -p "$home/data"
  start_owned_watcher "$home" "$state" "$fakebin" "$armout"

  rm -rf "$home"
  wait_for_pid_gone "$WATCH_PID" 400 \
    || { kill -TERM "$WATCH_PID" 2>/dev/null; fail "watcher pid $WATCH_PID outlived its deleted home"; }
  wait_for_exit "$ARM_PID" 100 >/dev/null 2>&1 || true
  grep -qF 'watcher: exiting - home no longer exists' "$armout" \
    || fail "watcher did not log the home-gone exit reason: $(cat "$armout")"
  [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" != "$WATCH_PID" ] \
    || fail "the exited watcher left its lock in place"
  pass "watch-arm: a watcher exits when its home is removed"
}

# An arm whose repository root is deleted mid-flight - the temporary root of a
# torn-down test fixture - must exit within its stated bound with the typed
# ground-removed line instead of polling for a successor that cannot come. The
# owning arm first proves a state directory that does not exist yet is created,
# not mistaken for a removed one. The root's bin is a symlink to this checkout's
# bin, so removing the root removes the arm's script path too.
test_attached_arm_exits_when_its_root_is_removed() {
  local dir repo state fakebin ownerout armout owner attached status
  dir=$(make_case root-removed)
  repo="$dir/repo"
  state="$repo/state"
  fakebin="$dir/fakebin"
  ownerout="$dir/owner.out"
  armout="$dir/arm.out"
  mkdir -p "$repo/data"
  ln -s "$ROOT/bin" "$repo/bin"
  fm_test_track_watcher_state "$state"
  WATCH_ARM="$repo/bin/fm-watch-arm.sh" start_owned_watcher "$repo" "$state" "$fakebin" "$ownerout"
  owner=$ARM_PID
  [ -d "$state" ] || fail "the owning arm did not create the not-yet-existing state directory"
  PATH="$fakebin:$PATH" FM_HOME="$repo" FM_STATE_OVERRIDE="$state" FM_POLL=1 \
    FM_ARM_ATTACH_POLL=0.1 FM_ARM_CONFIRM_TIMEOUT=60 "$repo/bin/fm-watch-arm.sh" > "$armout" 2>&1 &
  attached=$!
  wait_for_file_text "$armout" "watcher: attached pid=$WATCH_PID" \
    || fail "second arm did not attach to the live watcher: $(cat "$armout")"

  rm -rf "$repo"
  # One 0.1s attach poll plus the 0.2s recheck, with headroom for a busy host;
  # far short of the 60s successor window the arm used to poll through.
  wait_for_exit "$attached" 50
  status=$?
  wait_for_exit "$owner" 400 >/dev/null 2>&1 || true
  expect_code 1 "$status" "an arm whose root was removed must exit 1: $(cat "$armout")"
  grep -qF "watcher: FAILED - arm ground removed: $repo/bin/fm-watch-arm.sh no longer exists" "$armout" \
    || fail "arm did not report its removed ground: $(cat "$armout")"
  pass "watch-arm: an attached arm exits within its bound when its root is removed"
}

# tests/lib.sh's exit-time reaper must stop a watcher a suite armed for a
# temporary home, through the home-scoped stop, so no test leaves one behind.
# The reaper is driven with a private registry so this suite's own registry
# keeps covering the other cases.
test_reaper_stops_a_tracked_watcher() {
  local dir state fakebin out
  dir=$(make_case reaper)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  start_seed_watcher "$state" "$fakebin" "$out"
  printf '%s\n' "$state" > "$dir/registry"
  ( FM_TEST_WATCHER_REGISTRY="$dir/registry"; fm_test_reap_watchers )
  wait_for_exit "$SEED_PID" 100 >/dev/null 2>&1 || true
  ! is_live_non_zombie "$SEED_PID" \
    || { kill -TERM "$SEED_PID" 2>/dev/null; fail "reaper left the tracked watcher pid $SEED_PID running"; }
  [ ! -e "$dir/registry" ] || fail "reaper did not consume its registry"
  pass "watch-arm: the test reaper stops a watcher armed for a tracked temporary home"
}

# A handling-delivery confirmation for an episode the drain already
# acknowledged must succeed as a no-op when the generation matches: the pid is
# alive and holds the lock, so the handling is already retired, not rejected.
# A mismatched generation, a dead pid, and a lock mismatch stay rejections.
test_handling_delivered_accepts_already_acked_generation() {
  local dir home state pid identity generation status dead
  dir=$(make_case handling-delivered-acked)
  home="$dir/home"
  state="$dir/state"
  mkdir -p "$home/data" "$state/.watch.lock"
  sleep 60 &
  pid=$!
  identity=$(bash -c '. "$1"; fm_pid_identity "$2"' _ "$ROOT/bin/fm-wake-lib.sh" "$pid") \
    || fail "could not read the fixture watcher identity"
  printf '%s' "$home" > "$state/.watch.lock/fm-home"
  printf '%s' "$WATCH" > "$state/.watch.lock/watcher-path"
  printf '%s' "$identity" > "$state/.watch.lock/pid-identity"
  FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_recovery_marker_publish "$2" downtime' \
    _ "$ROOT/bin/fm-wake-lib.sh" "$state/.watcher-down" \
    || fail "could not publish the fixture downtime episode"
  generation=$(recovery_marker_generation "$state/.watcher-down")
  [ -n "$generation" ] || fail "published episode left no recovery generation"
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" "$WATCH_ARM" --handling-delivered "$generation" \
    --watcher-pid "$pid" || fail "confirmed prompt delivery did not begin handling"
  FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_recovery_marker_ack "$2" "$3"' \
    _ "$ROOT/bin/fm-wake-lib.sh" "$state/.watcher-down" "$generation" \
    || fail "could not acknowledge the fixture handling episode"
  case "$(cat "$state/.watcher-down")" in
    acked:handling:"$generation") ;;
    *) fail "acknowledged episode did not retire: $(cat "$state/.watcher-down")" ;;
  esac
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" "$WATCH_ARM" --handling-delivered "$generation" \
    --watcher-pid "$pid"
  expect_code 0 "$?" "an already-acknowledged confirmation must succeed as a no-op"
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" "$WATCH_ARM" --handling-delivered "superseded.0.deadbeef" \
    --watcher-pid "$pid" 2>/dev/null
  expect_code 3 "$?" "a superseded generation must stay rejected"
  sleep 0 &
  dead=$!
  wait "$dead" 2>/dev/null || true
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" "$WATCH_ARM" --handling-delivered "$generation" \
    --watcher-pid "$dead" 2>/dev/null
  expect_code 1 "$?" "a dead watcher pid must stay rejected"
  printf 'foreign-identity\n' > "$state/.watch.lock/pid-identity"
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" "$WATCH_ARM" --handling-delivered "$generation" \
    --watcher-pid "$pid" 2>/dev/null
  status=$?
  printf '%s' "$identity" > "$state/.watch.lock/pid-identity"
  expect_code 1 "$status" "a lock mismatch must stay rejected"
  kill -KILL "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  pass "watch-arm: an already-acknowledged handling confirmation succeeds as a no-op"
}

# A durable append supersedes an announced downtime generation. Since
# 956f945d, a manual restart keeps that already-announced generation quiet;
# confirming the superseded delivery must still report a mismatch (status 3).
test_handling_delivered_rejects_a_superseded_generation() {
  local dir home state pid identity first second status
  dir=$(make_case handling-delivered-superseded)
  home="$dir/home"
  state="$dir/state"
  mkdir -p "$home/data" "$state/.watch.lock"
  sleep 60 &
  pid=$!
  identity=$(bash -c '. "$1"; fm_pid_identity "$2"' _ "$ROOT/bin/fm-wake-lib.sh" "$pid") \
    || fail "could not read the fixture watcher identity"
  printf '%s' "$home" > "$state/.watch.lock/fm-home"
  printf '%s' "$WATCH" > "$state/.watch.lock/watcher-path"
  printf '%s' "$identity" > "$state/.watch.lock/pid-identity"
  FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_recovery_marker_publish "$2" downtime && fm_recovery_marker_arm_check "$2"' \
    _ "$ROOT/bin/fm-wake-lib.sh" "$state/.watcher-down" \
    || fail "could not announce the fixture downtime episode"
  first=$(recovery_marker_generation "$state/.watcher-down")
  case "$(cat "$state/.watcher-down")" in
    announced:downtime:"$first") ;;
    *) fail "announced episode has the wrong shape: $(cat "$state/.watcher-down")" ;;
  esac
  append_wake "$state" check inbox:fixture 'check: manual-restart churn fixture' \
    || fail "could not queue the fixture wake for the manual restart"
  FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_recovery_marker_arm_check "$2"' \
    _ "$ROOT/bin/fm-wake-lib.sh" "$state/.watcher-down" \
    || fail "could not re-announce the queued fixture episode"
  second=$(recovery_marker_generation "$state/.watcher-down")
  [ -n "$second" ] && [ "$second" != "$first" ] \
    || fail "a durable append did not mint a fresh generation: $(cat "$state/.watcher-down")"
  case "$(cat "$state/.watcher-down")" in
    announced:downtime:"$second") ;;
    *) fail "queued episode has the wrong shape: $(cat "$state/.watcher-down")" ;;
  esac
  FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_recovery_marker_reopen_announced "$2"' \
    _ "$ROOT/bin/fm-wake-lib.sh" "$state/.watcher-down" \
    || fail "a manual arm start could not check the announced episode"
  status=$(recovery_marker_generation "$state/.watcher-down")
  [ "$status" = "$second" ] \
    || fail "a manual restart churned the announced generation: $(cat "$state/.watcher-down")"
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" "$WATCH_ARM" --handling-delivered "$first" \
    --watcher-pid "$pid" 2>/dev/null
  expect_code 3 "$?" "a confirmation for the churned generation must report a mismatch"
  FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_recovery_marker_arm_check "$2"' \
    _ "$ROOT/bin/fm-wake-lib.sh" "$state/.watcher-down" \
    || fail "the arm check after the reopen could not run"
  status=$(recovery_marker_generation "$state/.watcher-down")
  [ "$status" = "$second" ] \
    || fail "an arm check without a reopen minted another generation: $(cat "$state/.watcher-down")"
  kill -KILL "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  pass "watch-arm: a churned generation's handling confirmation reports a mismatch and an arm check keeps it"
}

# The OpenCode arm plugin must decide whether to arm with the shared supervision
# predicate (bin/fm-supervision-lib.sh's fm_supervision_needed), the same
# condition owner bin/fm-turnend-guard.sh decides with, so the plugin and the
# guard can never disagree about whether a watcher is needed. The fixture is a
# minimal primary root carrying the real shared predicate, a home whose state
# directory receives each case's records, and a fake arm that records its own
# run; the plugin is exercised through its public coordinator interface.
make_arm_decision_fixture() {  # <name>
  local name=$1 dir repo home
  dir=$(make_case "$name")
  repo="$dir/repo"
  home="$dir/home"
  mkdir -p "$repo/bin" "$home/state" "$home/config"
  git init -q -b main "$repo"
  : > "$repo/AGENTS.md"
  cp "$ROOT/bin/fm-supervision-lib.sh" "$repo/bin/fm-supervision-lib.sh"
  cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf 'arm\n' >> "${FM_ARM_LOG:?}"
printf 'watcher: healthy pid=1 (beacon 0s)\n'
SH
  chmod +x "$repo/bin/fm-watch-arm.sh"
  printf '%s\n' "$dir"
}

# The fixture's local state stays in this subshell. Only its launcher runs in
# the background, and the parent reads that launcher's PID for cleanup.
# shellcheck disable=SC2030,SC2031
test_continuity_delivers_one_pending_batch() (
  local home state keeper='' socket dir i owner batch observed identity result
  local mode=${1:-}
  dir=$(fm_test_tmproot fm-primary-wake)
  home="$dir/home"
  state="$home/state"
  "$ROOT/bin/fm-lab-home.sh" create "$home" >/dev/null || fail 'create private wake lab'
  socket=$("$ROOT/bin/fm-lab-home.sh" tmux-dir "$home") || fail 'create private tmux directory'
  unset TMUX TMUX_PANE FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_DATA_OVERRIDE
  export TMUX_TMPDIR="$socket" FM_HOME="$home"
  export FM_BACKEND=tmux FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999
  export WAKE_TEST_CODE="$ROOT"
  FM_TEST_REAL_TMUX=$(command -v tmux) || fail 'tmux is required for the idle wake fixture'
  export FM_TEST_REAL_TMUX
  trap 'if [ -n "$keeper" ]; then kill -TERM "$keeper" 2>/dev/null; wait "$keeper" 2>/dev/null; fi
    "$WATCH_ARM" --stop >/dev/null 2>&1 || true
    tmux kill-server 2>/dev/null || true
    "$ROOT/bin/fm-lab-home.sh" teardown "$home"' EXIT
  printf 'lab-mate\n' > "$home/.fm-secondmate-home"
  mkdir "$home/bin"
  cp "$ROOT/tests/fixtures/tmux-draft-at-submit.sh" "$home/bin/tmux"
  chmod +x "$home/bin/tmux"
  touch "$home/AGENTS.md"
  date +%s > "$state/.cleanup-low-disk"
  ln -s "$BASH" "$dir/codex"
  cat > "$dir/harness" <<'HARNESS'
printf '%s\n' "$$" > "$FM_HOME/state/.lock"
"$WAKE_TEST_CODE/bin/fm-question-turn-reset.sh" </dev/null
while printf '› ' && IFS= read -r line; do
  case "$line" in
    Ready)
      "$WAKE_TEST_CODE/bin/fm-watch-arm.sh" --idle-ready
      ;;
    Stop)
      printf '%s\n' '{"hook_event_name":"Stop","session_id":"fixture"}' |
        "$WAKE_TEST_CODE/bin/fm-turnend-guard.sh"
      printf 'Stopped\n'
      ;;
    Begin)
      "$WAKE_TEST_CODE/bin/fm-question-turn-reset.sh" </dev/null
      ;;
    BlockStop|RecoverStop)
      active=false; [ "$line" != RecoverStop ] || active=true
      hook_rc=0
      printf '{"hook_event_name":"Stop","session_id":"fixture","stop_hook_active":%s}\n' "$active" |
        "$WAKE_TEST_CODE/bin/fm-turnend-guard.sh" || hook_rc=$?
      printf '%s\n' "$hook_rc" > "$FM_HOME/$line"
      ;;
    *) printf '%s\n' "$line" >> "$FM_HOME/received" ;;
  esac
done
HARNESS
  tmux -f /dev/null new-session -d -s primary -x 120 -y 24 "$dir/codex $dir/harness" || fail 'launch private composer'
  for ((i=0; i<150; i++)); do [ -s "$state/.lock" ] && break; sleep 0.1; done
  [ -s "$state/.lock" ] || fail 'private harness did not own the lab'
  append_wake "$state" check retained-before-upgrade 'first pending notice'
  if [ "$mode" != recovered-stop ]; then
    printf 'needs-decision [key=choose-format]: Which format?\n' > "$state/fixture.status"
    append_wake "$state" signal fixture.status 'needs-decision: choose format'
  fi
  start_fixture_continuity() {
    (
      # shellcheck source=bin/fm-wake-lib.sh
      . "$ROOT/bin/fm-wake-lib.sh"
      read -r owner < "$state/.lock"
      exec env PATH="$home/bin:$PATH" FM_ARM_CONFIRM_TIMEOUT="$REARM_CONFIRM_SECONDS" \
        "$WATCH_ARM" --maintain "$owner" "$(fm_pid_identity "$owner")"
    ) >> "$dir/continuity.out" 2>&1 &
    keeper=$!
  }
  start_fixture_continuity
  for ((i=0; i<REARM_REPORT_POLLS; i++)); do
    [ -s "$state/.watch-deliveries.log" ] && break
    is_live_non_zombie "$keeper" || break
    sleep 0.1
  done
  [ -s "$state/.watch-deliveries.log" ] || fail "continuity did not see the actionable batch: arm=$(cat "$dir/continuity.out"); recovery=$(cat "$state/.watcher-down" 2>/dev/null); queue=$(cat "$state/.wake-queue" 2>/dev/null)"
  [ ! -e "$home/received" ] || fail 'continuity wrote into an active turn'
  tmux send-keys -t primary Ready Enter
  for ((i=0; i<100; i++)); do
    tmux capture-pane -p -t primary | grep -q 'watcher: idle delivery ready' && break
    sleep 0.1
  done
  [ "$i" -lt 100 ] || fail "the live terminal and continuity owner did not qualify for idle delivery: $(tmux capture-pane -p -t primary | tail -n 12); $(tail -n 4 "$dir/continuity.out")"
  if [ "$mode" = recovered-stop ]; then
    local old_attempt phase new_row remote_key remote_marker draft_gate=0
    tmux send-keys -t primary Stop Enter
    for ((i=0; i<600; i++)); do [ -s "$home/received" ] && break; sleep 0.1; done
    grep -Fxq ': Firstmate wake.' "$home/received" ||
      fail 'the receiver did not get the earlier notice'
    IFS=$'\t' read -r old_attempt _ result < "$state/.primary-wake-attempt" || fail 'no first attempt'
    [ "$result" = attempted ] || fail 'the earlier notice did not use the terminal attempt path'
    ack_wakes "$state" || fail 'native drain and acknowledgement failed for the earlier notice'
    [ ! -s "$state/.wake-queue" ] || fail 'the earlier notice still has a queued row'

    local stopped_watcher queue_owner_pid=''
    stopped_watcher=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
    kill -TERM "$keeper" || fail 'could not suspend the fixture continuity'
    wait "$keeper" || true
    keeper=''

    # A producer from the preceding wake can still be releasing the lab
    # queue lock. Verify its owner and let that producer finish before
    # starting the separate stop operation under the lab's preflight.
    local queue_lock="$state/.wake-queue.lock" queue_owner=''
    for ((i=0; i<REARM_EXIT_POLLS; i++)); do
      [ -L "$queue_lock" ] || break
      queue_owner=$(readlink "$queue_lock") || continue
      case "$queue_owner" in
        "$state"/.wake-queue.lock.owner.*)
          if [ "${queue_owner%/*}" != "$state" ] || [ -L "$queue_owner" ]; then
            fail "queue lock owner left the lab state: $queue_owner"
          fi
          ;;
        *) fail "unexpected lab queue lock owner: $queue_owner" ;;
      esac
      sleep 0.1
    done
    if [ -L "$queue_lock" ]; then
      [ -z "$queue_owner" ] || { IFS= read -r queue_owner_pid < "$queue_owner/pid"; } 2>/dev/null || true
      if [[ "$queue_owner_pid" =~ ^[1-9][0-9]*$ ]]; then
        ps -p "$queue_owner_pid" -o pid= -o ppid= -o stat= -o comm= >&2 || true
      fi
      fail "the verified lab queue owner did not release its lock: $queue_owner (owner: $queue_owner_pid; watcher before stop: $stopped_watcher)"
    fi
    "$WATCH_ARM" --stop >/dev/null || fail 'could not stop the fixture watcher'
    printf 'kind=ship\n' > "$state/need-supervision.meta"
    tmux send-keys -t primary Begin Enter
    tmux send-keys -t primary BlockStop Enter
    for ((i=0; i<300; i++)); do [ -s "$home/BlockStop" ] && break; sleep 0.1; done
    [ "$(cat "$home/BlockStop" 2>/dev/null)" = 2 ] || fail 'the original Stop did not block on missing coverage'
    IFS=$'\t' read -r phase _ < "$state/.primary-turn" || fail 'no active turn record after the blocked Stop'
    [ "$phase" = active ] || fail 'the blocked Stop incorrectly recorded idle'
    rm -f -- "$state/need-supervision.meta"

    # Match the prior surfacing of a deferred process event. Its row is still
    # unread, and neither its bytes nor the prior claim may change.
    remote_key=procevent:remote-reply-fixture:launch-failed:deferred
    remote_marker=$(printf '%s' "$remote_key" | LC_ALL=C od -An -tx1 | tr -d ' \n')
    : > "$state/.seen-procevent-$remote_marker"
    printf '18721\n' > "$state/.wake-queue.seq"
    append_wake "$state" check "$remote_key" 'Deferred fixture reply'
    awk -F '\t' '$2 == 18722' "$state/.wake-queue" > "$dir/remote-before"
    [ -s "$dir/remote-before" ] || fail 'fixture did not create deferred row 18722'
    printf '18722\n' > "$state/.main-eligible-rows"
    cp "$state/.main-eligible-rows" "$dir/claim-before"
    printf '123\nGeneral pause\nwakeup-lane\n' > "$state/.pause-general"
    cp "$state/.pause-general" "$dir/pause-before"
    start_fixture_continuity
    tmux send-keys -t primary RecoverStop Enter
    for ((i=0; i<300; i++)); do [ -s "$home/RecoverStop" ] && break; sleep 0.1; done
    [ "$(cat "$home/RecoverStop" 2>/dev/null)" = 0 ] || fail 'the second Stop did not allow the turn to end'
    tmux send-keys -t primary -l 'operator draft'
    "$ROOT/bin/fm-primary-action.sh" open wakeup-lane review-new 'Review the fresh local result' ||
      fail 'could not open the local action'
    "$ROOT/bin/fm-primary-action.sh" open paused-lane review-held 'Keep the later action paused' ||
      fail 'could not open the action subject to the pause'
    new_row=$(awk -F '\t' '$4 == "primary-action:wakeup-lane:review-new" {print $1 "-" $2}' "$state/.wake-queue")
    [ -n "$new_row" ] && [ "$new_row" != "$old_attempt" ] || fail 'missing distinct new action'
    for ((i=0; i<500; i++)); do
      IFS=$'\t' read -r observed _ result _ < "$state/.primary-wake-attempt" || continue
      if [ "$observed:$result" = "$new_row:blocked-draft" ]; then draft_gate=1; break; fi
      sleep 0.1
    done
    read -r batch _ < "$state/.primary-wake-batch" || fail 'the watcher never captured a fresh batch'
    [ "$batch" = "$new_row" ] || fail 'the watcher did not select the eligible local action'
    tmux capture-pane -p -t primary | grep -Fq '› operator draft' || fail 'idle continuity changed the draft'
    [ "$(wc -l < "$home/received")" -eq 1 ] || fail 'continuity submitted while the operator draft was present'
    tmux send-keys -t primary C-u
    for ((i=0; i<450; i++)); do [ "$(wc -l < "$home/received")" -ge 2 ] && break; sleep 0.1; done
    IFS=$'\t' read -r phase _ < "$state/.primary-turn" || fail 'turn record disappeared'
    [ "$(wc -l < "$home/received")" -eq 2 ] ||
      fail "receiver never got the new local action after the permitted Stop (phase=$phase)"
    [ "$draft_gate" -eq 1 ] || fail 'the native composer guard did not refuse the operator draft'
    IFS=$'\t' read -r observed _ result < "$state/.primary-wake-attempt" || fail 'no new attempt'
    [ "$observed:$result" = "$new_row:attempted" ] || fail 'the draft clearance did not deliver the selected local action'
    awk -F '\t' '$2 == 18722' "$state/.wake-queue" | cmp -s "$dir/remote-before" - ||
      fail 'the deferred row changed'
    cmp -s "$dir/claim-before" "$state/.main-eligible-rows" || fail 'the watcher changed an existing claim'
    cmp -s "$dir/pause-before" "$state/.pause-general" || fail 'the watcher changed the pause'
    ! grep -Fq 'retained-before-upgrade' "$state/.wake-queue" || fail 'the handled notice was requeued'
    pass 'idle Codex receives the new local action after an allowed recovery Stop and preserves other work'
    exit 0
  fi
  : > "$home/inject-draft"
  : > "$home/hold-claim"
  tmux send-keys -t primary Stop Enter
  for ((i=0; i<160; i++)); do
    tmux capture-pane -p -t primary | grep -q '^Stopped$' && break
    sleep 0.1
  done
  tmux capture-pane -p -t primary | grep -q '^Stopped$' || fail 'the stop hook did not finish'
  for ((i=0; i<250; i++)); do
    [ -e "$home/draft-seen" ] && break
    sleep 0.1
  done
  [ -e "$home/draft-seen" ] || fail 'the backend composer check did not observe the boundary draft'
  tmux capture-pane -p -t primary | grep -Fq '› operator draft' || fail 'idle continuity changed the draft'
  read -r batch _ < "$state/.primary-wake-batch" || fail 'no durable batch for the draft test'
  IFS=$'\t' read -r observed identity result < "$state/.primary-wake-attempt" || fail 'no guarded attempt'
  [ "$observed:$result" = "$batch:attempted" ] || fail 'draft injected outside the guarded submit'
  (
    # shellcheck source=bin/fm-wake-lib.sh
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_acquire_wait "$state/.claude-autoarm.lock" || exit 1
    trap 'fm_lock_release "$state/.claude-autoarm.lock"' EXIT
    : > "$home/resume-submit"
    sleep 3
    if [ "${1:-}" = native ]; then
      # shellcheck source=bin/fm-primary-wake-lib.sh
      . "$ROOT/bin/fm-primary-wake-lib.sh"
      fm_primary_wake_record "$state/.primary-wake-attempt" "$batch" "$identity" native
    fi
  ) || fail 'could not exercise the lock around the known refusal'
  for ((i=0; i<100; i++)); do
    IFS=$'\t' read -r observed _ result _ < "$state/.primary-wake-attempt" || continue
    [ "$result" = "${1:-blocked-draft}" ] && break
    sleep 0.1
  done
  [ "$observed:$result" = "$batch:${1:-blocked-draft}" ] || fail "batch $batch kept state $result after releasing the submission lock"
  if [ "${1:-}" = native ]; then
    tmux send-keys -t primary C-u
    sleep 2
    [ ! -s "$home/received" ] || fail 'the native claim was typed again'
    pass "idle continuity preserves the later native claim for batch $batch"
    exit 0
  fi
  tmux send-keys -t primary C-u
  for ((i=0; i<300; i++)); do [ -s "$home/received" ] && break; sleep 0.1; done
  grep -Fxq ': Firstmate wake.' "$home/received" ||
    fail "batch $batch was not retried after clearing the draft: $(cat "$state/.primary-wake-attempt")"
  read -r observed _ < "$state/.primary-wake-attempt" || fail 'no durable attempt for the retried batch'
  [ "$observed" = "$batch" ] || fail 'the retry did not preserve the original batch ID'
  [ "$(wc -l < "$home/received")" -eq 1 ] || fail 'the pending batch submitted more than once'
  "$DRAIN" > "$dir/drain.out" 2>&1 || fail 'drain after continuity wake'
  grep -Fq 'retained-before-upgrade' "$dir/drain.out" || fail 'retained notice did not reach the drain'
  grep -Fq 'fixture [key=choose-format] needs-decision:' "$dir/drain.out" || fail 'decision did not reach the drain'
  ack_wakes "$state" || fail 'continuity wake could not be acknowledged'
  pass "idle continuity retries and acknowledges batch $batch without submitting the operator draft"
)


# This fixture keeps its environment, child PIDs and state in its own subshell.
# Modes: none pauses the outgoing Stop before its ownership recheck; checked
# pauses it after the recheck, inside its turn-record write; claim-held keeps
# the session-lock claim held, as the Claude Stop delivery does, for the whole
# outgoing Stop.
# shellcheck disable=SC2030,SC2031
test_outgoing_stop_preserves_successor_turn() (
  local mode=${1:-} dir home state file outgoing='' successor='' holder='' writer='' i phase owner rc
  dir=$(fm_test_tmproot fm-stop-handoff)
  home="$dir/home"
  state="$home/state"
  export FM_HOME="$home" FM_ROOT_OVERRIDE="$home" FM_STATE_OVERRIDE="$state"
  export FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data"
  export FM_STOP_FIXTURE="$dir" FM_STOP_FIXTURE_CODE="$ROOT"
  mkdir -p "$home/bin" "$home/config" "$home/data" "$state"
  printf 'lab-mate\n' > "$home/.fm-secondmate-home"
  touch "$home/AGENTS.md"
  trap 'touch "$dir/proceed" "$dir/release"
    for pid in "$outgoing" "$successor" "$holder" "$writer"; do
      if [ -n "$pid" ]; then kill -TERM "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; fi
    done' EXIT
  for file in "$ROOT"/bin/*; do
    [ "${file##*/}" != fm-primary-wake-lib.sh ] || continue
    ln -s "$file" "$home/bin/${file##*/}" || fail 'could not link fixture code'
  done
  case "$mode" in
    '') cat > "$home/bin/fm-primary-wake-lib.sh" <<'SH'
# Pause the old hook at its EXIT writer, before the writer's ownership recheck.
. "$FM_STOP_FIXTURE_CODE/bin/fm-primary-wake-lib.sh"
: > "$FM_STOP_FIXTURE/checked"
for ((handoff_poll=0; handoff_poll<300; handoff_poll++)); do
  [ ! -f "$FM_STOP_FIXTURE/proceed" ] || break
  sleep 0.1
done
[ -f "$FM_STOP_FIXTURE/proceed" ] || exit 1
SH
      ;;
    checked) cat > "$home/bin/fm-primary-wake-lib.sh" <<'SH'
# Pause the old hook inside its record write, after the ownership recheck.
. "$FM_STOP_FIXTURE_CODE/bin/fm-primary-wake-lib.sh"
eval "fixture_turn_write() $(declare -f fm_primary_turn_write | sed 1d)"
fm_primary_turn_write() {
  local handoff_poll
  : > "$FM_STOP_FIXTURE/checked"
  for ((handoff_poll=0; handoff_poll<300; handoff_poll++)); do
    [ ! -f "$FM_STOP_FIXTURE/proceed" ] || break
    sleep 0.1
  done
  [ -f "$FM_STOP_FIXTURE/proceed" ] || return 1
  fixture_turn_write "$@"
}
SH
      ;;
    claim-held) ln -s "$ROOT/bin/fm-primary-wake-lib.sh" "$home/bin/fm-primary-wake-lib.sh" ;;
    *) fail "unknown outgoing Stop mode: $mode" ;;
  esac
  ln -s "$BASH" "$dir/codex"
  cat > "$dir/outgoing" <<'SH'
printf '%s\n' "$$" > "$FM_STATE_OVERRIDE/.lock"
printf '%s\n' '{"hook_event_name":"Stop","stop_hook_active":true}' |
  bash "$FM_HOME/bin/fm-turnend-guard.sh"
SH
  cat > "$dir/successor" <<'SH'
printf '%s\n' "$$" > "$FM_STOP_FIXTURE/successor-ready"
while :; do sleep 1; done
SH
  if [ "$mode" = claim-held ]; then
    cat > "$dir/holder" <<'SH'
. "$FM_STOP_FIXTURE_CODE/bin/fm-wake-lib.sh"
fm_lock_try_acquire "$FM_STATE_OVERRIDE/.lock.acquire" || exit 1
: > "$FM_STOP_FIXTURE/held"
for ((poll=0; poll<1200; poll++)); do [ ! -f "$FM_STOP_FIXTURE/release" ] || break; sleep 0.1; done
fm_lock_release "$FM_STATE_OVERRIDE/.lock.acquire"
SH
    bash "$dir/holder" >"$dir/holder.log" 2>&1 &
    holder=$!
    for ((i=0; i<100; i++)); do [ -f "$dir/held" ] && break; sleep 0.1; done
    [ -f "$dir/held" ] || fail 'the fixture could not hold the session-lock claim'
    "$dir/codex" "$dir/outgoing" >"$dir/outgoing.log" 2>&1 &
    outgoing=$!
    rc=0
    wait "$outgoing" || rc=$?
    outgoing=''
    [ "$rc" -eq 0 ] || fail "the outgoing Stop did not allow the turn end (rc=$rc)"
    kill -0 "$holder" 2>/dev/null && [ ! -f "$dir/release" ] ||
      fail 'the claim holder stopped before the outgoing Stop ended'
    [ "$(cat "$state/.lock.acquire/pid" 2>/dev/null)" = "$holder" ] ||
      fail 'the session-lock claim was not held for the whole outgoing Stop'
    IFS=$'\t' read -r phase _ owner _ < "$state/.primary-turn" 2>/dev/null ||
      fail 'the outgoing Stop recorded no turn end while the session-lock claim was held'
    [ "$phase" = idle ] && [ "$owner" = "$(cat "$state/.lock")" ] ||
      fail "the outgoing Stop recorded $phase for $owner instead of its own idle turn"
    : > "$dir/release"
    wait "$holder" || fail 'the claim holder did not release cleanly'
    holder=''
    pass 'the Stop records its idle turn without waiting on a held session-lock claim'
    return 0
  fi
  "$dir/codex" "$dir/outgoing" >"$dir/outgoing.log" 2>&1 &
  outgoing=$!
  for ((i=0; i<300; i++)); do [ -f "$dir/checked" ] && break; sleep 0.1; done
  [ -f "$dir/checked" ] || fail 'the outgoing Stop did not reach its EXIT writer'
  "$dir/codex" "$dir/successor" >/dev/null 2>&1 &
  successor=$!
  for ((i=0; i<100; i++)); do [ -s "$dir/successor-ready" ] && break; sleep 0.1; done
  [ "$(cat "$dir/successor-ready" 2>/dev/null)" = "$successor" ] || fail 'successor did not start'
  if [ "$mode" = checked ]; then
    # The session lock moves while the outgoing writer is past its recheck. The
    # successor's own record must then wait for that writer and land last.
    (
      # shellcheck source=bin/fm-wake-lib.sh
      . "$ROOT/bin/fm-wake-lib.sh"
      # shellcheck source=/dev/null
      . "$ROOT/bin/fm-primary-wake-lib.sh"
      fm_lock_acquire_wait_max "$state/.lock.acquire" 5 || exit 1
      trap 'fm_lock_release "$state/.lock.acquire"' EXIT
      fm_primary_wake_record "$state/.lock" "$successor"
    ) || fail 'the session-lock claim was not free while the outgoing Stop wrote its record'
    (
      # shellcheck source=bin/fm-wake-lib.sh
      . "$ROOT/bin/fm-wake-lib.sh"
      # shellcheck source=/dev/null
      . "$ROOT/bin/fm-primary-wake-lib.sh"
      fm_primary_turn_record active
    ) &
    writer=$!
    sleep 1
    kill -0 "$writer" 2>/dev/null ||
      fail 'the successor turn record did not wait for the outgoing writer'
    [ ! -e "$state/.primary-turn" ] || fail 'a turn record landed while the outgoing writer held its lock'
    : > "$dir/proceed"
    wait "$outgoing" || fail 'the outgoing Stop did not keep its original success'
    outgoing=''
    wait "$writer" || fail 'the successor could not record its active turn'
    writer=''
    IFS=$'\t' read -r phase _ owner _ < "$state/.primary-turn" || fail 'no turn record after the handoff'
    [ "$phase:$owner" = "active:$successor" ] ||
      fail "the outgoing Stop replaced the successor active record ($phase for $owner)"
    pass 'a successor turn record written after the lock moves lands after the outgoing Stop'
    return 0
  fi
  (
    # shellcheck source=bin/fm-wake-lib.sh
    . "$ROOT/bin/fm-wake-lib.sh"
    # shellcheck source=/dev/null
    . "$ROOT/bin/fm-primary-wake-lib.sh"
    fm_lock_acquire_wait_max "$state/.lock.acquire" 5 || exit 1
    trap 'fm_lock_release "$state/.lock.acquire"' EXIT
    fm_primary_wake_record "$state/.lock" "$successor" &&
      fm_primary_turn_record active &&
      cp "$state/.primary-turn" "$dir/successor-turn"
  ) || fail 'the fixture handoff did not publish the successor turn'
  : > "$dir/proceed"
  wait "$outgoing" || fail 'the outgoing Stop did not keep its original success'
  outgoing=''
  cmp -s "$dir/successor-turn" "$state/.primary-turn" ||
    fail 'the outgoing Stop replaced the successor active record'
  pass 'the outgoing Stop cannot mark the new owner idle after the lock changes'
)

if [ "${FM_TEST_ONLY:-}" = keeper ]; then
  test_hook_arm_attaches_to_the_continuity_owner_watcher
  test_arm_starts_a_watcher_when_the_owner_does_not
  test_continuity_owner_arm_starts_its_watcher_at_once
  exit 0
fi

if [ "${FM_TEST_ONLY:-}" = continuity ]; then
  test_continuity_delivers_one_pending_batch
  test_continuity_delivers_one_pending_batch native
  test_continuity_delivers_one_pending_batch recovered-stop
  exit 0
fi

if [ "${FM_TEST_ONLY:-}" = outgoing-stop-owner ]; then
  test_outgoing_stop_preserves_successor_turn
  test_outgoing_stop_preserves_successor_turn checked
  test_outgoing_stop_preserves_successor_turn claim-held
  exit $?
fi

if [ "${FM_TEST_ONLY:-}" = recovered-stop-wake ]; then
  test_continuity_delivers_one_pending_batch recovered-stop
  exit $?
fi

if [ "${FM_TEST_ONLY:-}" = rearm-decision ]; then
  test_rearm_resurfaces_durable_queue_and_remote_open_decision
  exit $?
fi

if [ "${FM_TEST_ONLY:-}" = state-removal ]; then
  test_a_step_failed_by_state_removal_reports_why
  test_watcher_exits_when_its_state_directory_is_removed
  test_watcher_exits_when_its_state_directory_is_removed recovery
  test_watcher_exits_when_its_home_is_removed
  test_attached_arm_exits_when_its_root_is_removed
  exit 0
fi

test_append_wakes_handling_successor after-ack
test_append_wakes_handling_successor before-ack
test_append_wakes_handling_successor after-ack missing
test_append_wakes_handling_successor before-ack missing
test_append_wakes_handling_successor after-ack malformed
test_append_wakes_handling_successor before-ack malformed
test_append_wakes_handling_successor after-ack missing identical
test_append_wakes_handling_successor after-ack malformed identical
test_attached_arm_reports_the_delivered_wake
test_hook_arm_attaches_to_the_continuity_owner_watcher
test_arm_starts_a_watcher_when_the_owner_does_not
test_continuity_owner_arm_starts_its_watcher_at_once
test_continuity_delivers_one_pending_batch
test_continuity_delivers_one_pending_batch native
test_continuity_delivers_one_pending_batch recovered-stop
test_outgoing_stop_preserves_successor_turn
test_outgoing_stop_preserves_successor_turn checked
test_outgoing_stop_preserves_successor_turn claim-held
test_attached_arm_reports_the_delivered_wake_after_drain
test_arm_refuses_an_unusable_launch_confirm_window
test_arm_refuses_a_disposable_validation_checkout
test_a_step_failed_by_state_removal_reports_why
test_watcher_exits_when_its_state_directory_is_removed
test_watcher_exits_when_its_state_directory_is_removed recovery
test_watcher_exits_when_its_home_is_removed
test_attached_arm_exits_when_its_root_is_removed
test_reaper_stops_a_tracked_watcher
test_attached_arm_still_fails_on_a_wake_it_did_not_deliver
test_attached_arm_follows_a_slow_live_holder
test_attached_arm_hands_a_stalled_holder_to_its_replacement
test_rearm_resurfaces_durable_queue_and_remote_open_decision
test_slow_rearm_recovery_is_still_surfaced
test_marker_publish_failure_retains_recovery_evidence empty
test_marker_publish_failure_retains_recovery_evidence queued
test_delivery_gap_wake_is_recovered_once
test_interrupted_handling_is_redrained_on_rearm
test_malformed_marker_is_quarantined_once
test_recovery_consumption_serializes_queue_publication
test_restart_preserves_recovery_across_reused_pid_lock
test_markerless_legacy_queue_is_recovered_on_arm
test_idle_lavish_source_stays_quiet_until_result
test_append_wakes_live_announced_watcher
test_handling_window_close_keeps_the_acknowledgement_valid
test_moved_generation_acknowledgement_is_self_healing
test_downtime_marker_does_not_follow_symlink
test_stop_ends_the_home_watcher_and_publishes_downtime
test_handling_delivered_accepts_already_acked_generation
test_handling_delivered_rejects_a_superseded_generation
test_take_over_attaches_to_a_cycle_the_named_arm_does_not_own
test_take_over_owns_a_fresh_cycle_and_keeps_queued_work_surfacing
test_take_over_preserves_downtime_from_watcher_self_exit
