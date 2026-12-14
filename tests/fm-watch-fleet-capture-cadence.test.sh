#!/usr/bin/env bash
# The watcher's maintenance stage runs bin/fm-fleet-ledger.sh capture --poll
# when the fleet ledger is on. That pass only has work when a status log,
# spool entry, or liveness file changed since its last complete pass, which it
# records in state/.fleet-ledger-captured. The watcher must start it then, not
# on every poll, and a contended pass must leave the record so the next poll
# retries it.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-watch-fleet-capture-cadence)
trap 'fm_test_remove_tree "$TMP_ROOT"' EXIT

make_home() {
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/state" "$home/config" "$home/data"
  printf '%s\n' "$home"
}

# Ask the watcher whether its maintenance would start the ledger capture.
capture_due() {  # <home>
  FM_HOME="$1" bash -c '. "$1/bin/fm-watch.sh"; watcher_fleet_capture_due' _ "$ROOT"
}

capture_poll() {  # <home>
  FM_HOME="$1" FM_STATE_OVERRIDE="$1/state" FM_CONFIG_OVERRIDE="$1/config" \
    bash "$ROOT/bin/fm-fleet-ledger.sh" capture --poll
}

test_capture_starts_only_after_a_change() {
  local home mark now out
  home=$(make_home cadence)
  mark="$home/state/.fleet-ledger-captured"
  now=$(date +%s)

  capture_due "$home" && fail 'the capture started with the fleet ledger off'
  : > "$home/config/fleet-ledger"
  capture_due "$home" || fail 'the capture did not start before any complete pass'

  out=$(capture_poll "$home" 2>&1) || fail "the capture failed with nothing to record: $out"
  [ -f "$mark" ] || fail 'a complete capture pass left no record of its start'
  capture_due "$home" && fail 'the capture started again with no change since its last pass'

  fm_touch_epoch "$((now - 100))" "$mark"
  printf 'working: started\n' > "$home/state/t1.status"
  fm_touch_epoch "$((now - 200))" "$home/state/t1.status"
  capture_due "$home" && fail 'a status log older than the last pass started the capture'
  fm_touch_epoch "$((now - 100))" "$home/state/t1.status"
  capture_due "$home" || fail 'a status log written in the same second as the last pass did not start the capture'
  printf 'working: more\n' >> "$home/state/t1.status"
  capture_due "$home" || fail 'an appended status log did not start the capture'
  rm -f "$home/state/t1.status"

  capture_due "$home" && fail 'the capture started with no change after the status log went away'
  mkdir -p "$home/state/.fleet-ledger-spool"
  : > "$home/state/.fleet-ledger-spool/entry"
  capture_due "$home" || fail 'a spooled record did not start the capture'
  rm -f "$home/state/.fleet-ledger-spool/entry"
  mkdir -p "$home/state/.fleet-liveness"
  printf '{}\n' > "$home/state/.fleet-liveness/agent.json"
  capture_due "$home" || fail 'a liveness record did not start the capture'
  rm -f "$home/state/.fleet-liveness/agent.json"
  capture_due "$home" && fail 'the capture started with nothing new'
  pass 'watcher: the fleet ledger capture starts only after a change since its last pass'
}

test_contended_capture_keeps_its_record() {
  local home mark lock holder
  home=$(make_home contended)
  mark="$home/state/.fleet-ledger-captured"
  lock="$home/state/.fleet-ledger.lock"
  : > "$home/config/fleet-ledger"
  printf 'old\n' > "$mark"
  fm_touch_epoch "$(( $(date +%s) - 100 ))" "$mark"
  printf 'working: started\n' > "$home/state/t1.status"

  bash -c '. "$1/bin/fm-wake-lib.sh"; fm_lock_try_acquire "$2" || exit 9; : > "$3"
    while [ ! -e "$4" ]; do sleep 0.1; done; fm_lock_release "$2"' \
    _ "$ROOT" "$lock" "$home/held" "$home/release" &
  holder=$!
  until [ -e "$home/held" ]; do
    kill -0 "$holder" 2>/dev/null || fail 'the ledger lock holder did not start'
    sleep 0.05
  done
  capture_poll "$home" >/dev/null 2>&1 || true
  : > "$home/release"
  wait "$holder" || fail 'the ledger lock holder failed'
  assert_equals old "$(cat "$mark")" 'a contended capture replaced the record of the last complete pass'
  [ "$home/state/t1.status" -nt "$mark" ] || fail 'a contended capture moved the record of the last complete pass'
  compgen -G "$mark.*" >/dev/null && fail 'a contended capture left its unfinished record behind'
  capture_due "$home" || fail 'after a contended capture the next poll did not retry it'
  pass 'watcher: a contended fleet ledger capture leaves its record for the next poll'
}

test_capture_starts_only_after_a_change
test_contended_capture_keeps_its_record
