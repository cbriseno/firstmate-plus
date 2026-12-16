#!/usr/bin/env bash
# The tracked asynchronous Codex Stop owner relays a primary through the
# context-relay-lite checker, unless a harness hook already does.
# The checker records calls and emits a fixture relay result.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

setup() {  # <name>; prints the case home
  local home
  home=$(fm_test_tmproot "fm-primary-relay-auto-$1")
  mkdir -p "$home/config" "$home/state" "$home/user/codex" "$home/bin"
  printf '{"threshold_tokens": 400000}\n' > "$home/config/relay-lite.json"
  printf '%s\n' "$$" > "$home/state/.lock"
  cat > "$home/bin/relay-check" <<'SH'
#!/bin/bash
{ printf '%s\n' "$*"; cat; printf '\n'; } >> "$RELAY_CALLS"
[ ! -e "$RELAY_HOLD" ] || sleep 2
if [ -f "$RELAY_RESULT" ]; then
  IFS= read -r status < "$RELAY_RESULT"
  tail -n +2 "$RELAY_RESULT" >&2
  exit "$status"
fi
SH
  chmod +x "$home/bin/relay-check"
  : > "$home/calls"
  printf '%s\n' "$home"
}

stop() {  # <home> [script]; runs the default-off Codex Stop owner
  local home=$1 script=${2:-$ROOT/bin/fm-codex-stop-autoarm.sh}
  printf '{"hook_event_name":"Stop","transcript_path":"/fixture.jsonl"}' |
    env HOME="$home/user" CODEX_HOME="$home/user/codex" FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" \
      FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
      FM_RELAY_CHECK="$home/bin/relay-check" RELAY_CALLS="$home/calls" RELAY_HOLD="$home/hold" \
      RELAY_RESULT="$home/result" \
      bash "$script" ${2:+codex}
}

test_stop_owner_queues_the_relay_message() {
  local home
  home=$(setup notice)
  printf '0\nrelay: transferred\n' > "$home/result"
  stop "$home" || fail 'a successful relay failed the Stop'
  [ ! -e "$home/state/.wake-queue" ] || fail 'a successful relay produced a failure notice'
  printf '2\nrelay: successor needs attention\ncontinue with: relay --watch fixture\n' > "$home/result"
  stop "$home" || fail 'a failed relay changed the asynchronous Stop result'
  grep -q 'relay: successor needs attention continue with: relay --watch fixture' "$home/state/.wake-queue" ||
    fail 'the failed relay message did not reach the durable wake queue'
  # Simulate the receiver acknowledging the first row.
  : > "$home/state/.wake-queue"
  stop "$home" || fail 'the Stop after acknowledgment failed'
  [ ! -s "$home/state/.wake-queue" ] || fail 'acknowledgment caused the same relay failure to ring again'
  printf '2\nrelay: another successor needs attention\n' > "$home/result"
  stop "$home" || fail 'the Stop with a new relay message failed'
  grep -q 'relay: another successor needs attention' "$home/state/.wake-queue" ||
    fail 'an earlier failure concealed a new result'
  # A Stop outside the lock owner's process tree cannot publish into its queue.
  sleep 15 & local unrelated=$!
  printf '%s\n' "$unrelated" > "$home/state/.lock"
  printf '2\nrelay: foreign primary\n' > "$home/result"
  stop "$home"
  kill "$unrelated"
  wait "$unrelated" 2>/dev/null || :
  ! grep -q 'relay: foreign primary' "$home/state/.wake-queue" || fail 'a foreign Stop published a relay message'
  pass 'the Codex Stop retains a relay failure for its primary and does not ring it again after acknowledgment'
}

test_primary_relay_respects_the_credit_reserve() {
  local home now
  home=$(setup reserve)
  now=$(date +%s)
  printf '%s low 1 %s %s low\n' "$now" "$now" "$now" > "$home/state/.codex-weekly-quota"
  printf '%s\nkeep_credits=100\n' "$now" > "$home/state/.quota-floor-order"
  printf '%s 100\n' "$now" > "$home/state/.codex-credits"
  stop "$home" || fail 'a protected Stop failed'
  [ ! -s "$home/calls" ] || fail 'a depleted credit reserve still requested an automatic primary relay'
  printf '%s 101\n' "$((now+600))" > "$home/state/.codex-credits"
  stop "$home" || fail 'a future sample failed the Stop'
  [ ! -s "$home/calls" ] || fail 'a future credit reading was trusted'
  printf '%s 101\n' "$now" > "$home/state/.codex-credits"
  stop "$home" || fail 'an authorized Stop failed'
  [ "$(grep -c '^--auto ' "$home/calls")" = 1 ] || fail 'the effective order did not admit exactly one relay'
  pass 'the tracked primary relay checks the same fresh reserve as native wake delivery'
}

test_stop_owner_runs_the_automatic_relay() {
  local home
  home=$(setup runs)
  stop "$home" || fail 'the default-off Stop owner failed'
  [ "$(head -1 "$home/calls")" = "--auto 840 $home" ] || fail "the checker was not asked to relay: $(cat "$home/calls")"
  grep -q '"transcript_path":"/fixture.jsonl"' "$home/calls" || fail 'the checker did not receive the Stop payload'
  [ ! -e "$home/state/.codex-native.json" ] || fail 'the relay enabled native supervision'
  [ ! -e "$home/state/.primary-relay-auto.lock" ] || fail 'the relay lock outlived its Stop'
  pass 'the Codex Stop owner asks the context checker to relay the primary without native supervision'
}

test_harness_relay_hook_keeps_the_relay() {
  local home
  home=$(setup harness)
  jq -n '{hooks:{Stop:[{hooks:[{type:"command",command:"/opt/context-relay-lite/relay-check --auto 840 /home"}]}]}}' \
    > "$home/user/codex/hooks.json"
  stop "$home" || fail 'the Stop owner failed'
  [ ! -s "$home/calls" ] || fail 'a second relay ran beside the harness hook'
  jq -n '{hooks:{Stop:[{hooks:[{type:"command",command:"/opt/context-relay-lite/relay-check /home"}]}]}}' \
    > "$home/user/codex/hooks.json"
  stop "$home" || fail 'the Stop owner failed'
  [ -s "$home/calls" ] || fail 'a harness check that never relays kept the automatic relay away'
  pass 'a harness hook that already relays automatically owns the relay'
}

test_unconfigured_home_stays_inert() {
  local home
  home=$(setup inert)
  rm "$home/config/relay-lite.json"
  stop "$home" || fail 'the Stop owner failed'
  [ ! -s "$home/calls" ] || fail 'a home without relay configuration ran the checker'
  printf '{"threshold_tokens": 400000}\n' > "$home/config/relay-lite.json"
  rm "$home/state/.lock"
  stop "$home" || fail 'the Stop owner failed'
  [ ! -s "$home/calls" ] || fail 'a home without a session lock ran the checker'
  [ -z "$(find "$home/state" -mindepth 1 -print -quit)" ] || fail 'an inert Stop left state'
  pass 'a home without relay configuration or session lock stays inert'
}

test_concurrent_stop_leaves_the_running_relay() {
  local home first
  home=$(setup concurrent)
  : > "$home/hold"
  stop "$home" "$ROOT/bin/fm-primary-relay-auto.sh" & first=$!
  for _ in $(seq 1 50); do [ -s "$home/calls" ] && break; sleep 0.1; done
  stop "$home" "$ROOT/bin/fm-primary-relay-auto.sh" || fail 'the second Stop failed'
  wait "$first" || fail 'the first Stop failed'
  [ "$(grep -c -- '--auto' "$home/calls")" -eq 1 ] || fail "two relays ran at once: $(cat "$home/calls")"
  printf '%s\n' 999999999 > "$home/state/.lock" && mkdir "$home/state/.primary-relay-auto.lock" &&
    printf '%s\n' 999999998 > "$home/state/.primary-relay-auto.lock/pid"
  rm "$home/hold"
  stop "$home" "$ROOT/bin/fm-primary-relay-auto.sh" || fail 'the Stop after a dead holder failed'
  [ "$(grep -c -- '--auto' "$home/calls")" -eq 2 ] || fail 'a dead holder kept the relay away'
  pass 'a Stop during a running relay leaves it, and a dead holder does not'
}

if [ -n "${FM_TEST_ONLY:-}" ]; then
  "$FM_TEST_ONLY"
  exit $?
fi
test_stop_owner_runs_the_automatic_relay
test_primary_relay_respects_the_credit_reserve
test_stop_owner_queues_the_relay_message
test_harness_relay_hook_keeps_the_relay
test_unconfigured_home_stays_inert
test_concurrent_stop_leaves_the_running_relay
