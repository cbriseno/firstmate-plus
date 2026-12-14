#!/usr/bin/env bash
# tests/fm-primary-wake-detected.test.sh - rows that keep arriving do not
# restart the delivery grace of a batch the primary has not been woken for.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
STATE=$(fm_test_tmproot fm-primary-wake-detected)
export STATE FM_DIAGNOSTICS=0
# shellcheck source=bin/fm-wake-lib.sh
. "$ROOT/bin/fm-wake-lib.sh"
# shellcheck source=bin/fm-primary-wake-lib.sh
. "$ROOT/bin/fm-primary-wake-lib.sh"
: > "$STATE/.primary-turn"
batch() { cat "$STATE/.primary-wake-batch"; }

fm_primary_wake_record "$STATE/.primary-wake-batch" 100-1 5
fm_primary_wake_detected 101-2
assert_equals $'101-2\t5' "$(batch)" 'a new row restarted the grace of an undelivered batch'
fm_primary_wake_record "$STATE/.primary-wake-attempt" 101-2 id attempted
fm_primary_wake_detected 102-3
[ "$(batch)" != $'102-3\t5' ] || fail 'a delivered batch kept its old detection'
assert_equals 102-3 "$(cut -f1 "$STATE/.primary-wake-batch")" 'the newest row was not recorded'
pass 'an undelivered batch keeps its first detection; a delivered one starts anew'

# Exercise the last delivery boundary without a real agent or an editor.
check_terminal_cue() (
  local kind=$1 expected=$2 before script
  export SCRIPT_DIR="$STATE/fake-bin"
  mkdir -p "$SCRIPT_DIR"
  for script in fm-overseer-primary fm-harness; do
    printf '#!/bin/sh\n' >"$SCRIPT_DIR/$script.sh"
    chmod +x "$SCRIPT_DIR/$script.sh"
  done
  printf 'echo "tmux %%1"\n' >>"$SCRIPT_DIR/fm-overseer-primary.sh"
  printf 'echo "test %s"\n' "$kind" >>"$SCRIPT_DIR/fm-harness.sh"
  fm_afk_contract_away_present() { return 1; }
  fm_primary_continuity_owns() { return 0; }
  fm_primary_wake_claude_claimed() { return 1; }
  main_has_eligible_queued_row() { FM_PRIMARY_WAKE_ROW=102-3; }
  fm_pid_identity() { echo owner-token; }
  fm_backend_busy_state() { echo idle; }
  fm_backend_composer_state() { echo empty; }
  fm_backend_send_text_submit() { printf '%s\n' "$3" >>"$STATE/received-$kind"; }
  printf '102\t3\tcheck\tfixture\tpending\n' >"$FM_WAKE_QUEUE"
  fm_primary_wake_record "$STATE/.primary-wake-batch" 102-3 110
  fm_primary_wake_record "$STATE/.primary-turn" idle 110 "$$" owner-token
  printf '%s\n' "$$" >"$STATE/.lock"
  rm -f "$STATE/.primary-wake-attempt"
  before=$(cat "$FM_WAKE_QUEUE")
  fm_primary_wake_tick
  fm_primary_wake_tick
  assert_equals "$expected" "$(cat "$STATE/received-$kind")" "unexpected $kind terminal cue"
  assert_equals "$before" "$(cat "$FM_WAKE_QUEUE")" 'terminal cue modified the queue'
  [ ! -s "$FM_WAKE_PRESENTED_FILE" ] || fail 'a terminal cue acknowledged delivery'
)
check_terminal_cue codex ': Firstmate wake.' || exit 1
check_terminal_cue claude ': Firstmate wake. Run bin/fm-wake-drain.sh, handle the full batch, then acknowledge it as directed.' || exit 1
pass 'the brief Codex cue leaves notices pending until a drain and does not change Claude delivery'

# A first notice for a healthy durable job can wait for the next check.
# Loss of verification still uses the original deadline.
check_job_notice() (
  local SCRIPT_DIR="$STATE/fake-bin" CONFIG="$STATE/config" obligation_collect=''
  local obligation_now=400 obligation_next_at='' identity='paused [at=100]: [wait-job=check] working'
  local -a obligation_due
  mkdir -p "$CONFIG"
  unset FM_OBLIGATION_SECONDS
  # shellcheck source=bin/fm-obligation-lib.sh
  . "$ROOT/bin/fm-obligation-lib.sh"
  printf '1234\n' >"$STATE/.lock"
  printf '#!/bin/sh\necho "test codex"\n' >"$SCRIPT_DIR/fm-harness.sh"
  fm_obligation_observe wait-test worker-wait "$identity" running '' '' 100 '' once || exit 1
  assert_equals '' "$obligation_collect" 'a healthy job woke the primary at five minutes'
  assert_equals 700 "$obligation_next_at" 'a healthy wait has no bounded review'
  assert_equals 400 "$(sed -n 4p "$STATE/.obligation-wait-test")" 'stored deadline was extended'
  obligation_now=401
  fm_obligation_observe wait-test worker-wait "$identity" unverified '' '' 100 || exit 1
  assert_contains "$obligation_collect" unverified 'loss of verification was delayed'
  obligation_collect=''
  fm_obligation_observe wait-other worker-wait 'paused [at=100]: [wait-task=other]' dependency '' '' 100 '' once || exit 1
  assert_contains "$obligation_collect" dependency 'a dependency wait was incorrectly delayed'
  obligation_collect=''
  FM_OBLIGATION_SECONDS=300 fm_obligation_observe wait-custom worker-wait "$identity" custom '' '' 100 '' once || exit 1
  assert_contains "$obligation_collect" custom 'an explicit reminder interval was ignored'
  obligation_collect=''
  touch "$STATE/.afk"
  fm_obligation_observe wait-away worker-wait "$identity" away '' '' 100 '' once || exit 1
  assert_contains "$obligation_collect" away 'an away supervisor lost its normal deadline'
  rm -f "$STATE/.afk"
  obligation_collect=''
  printf '1235\n' >"$STATE/.lock"
  printf '#!/bin/sh\necho "test claude"\n' >"$SCRIPT_DIR/fm-harness.sh"
  fm_obligation_observe wait-peer worker-wait "$identity" peer '' '' 100 '' once || exit 1
  assert_contains "$obligation_collect" peer 'a different primary lost its normal deadline'
  printf '1236\n' >"$STATE/.lock"
  printf '#!/bin/sh\necho "test codex"\n' >"$SCRIPT_DIR/fm-harness.sh"
  obligation_collect=''
  obligation_now=700
  fm_obligation_observe wait-limited worker-wait "$identity" deadline '' '' 100 '' once || exit 1
  assert_contains "$obligation_collect" deadline 'a verified job never reached its review deadline'
)
check_job_notice || exit 1
pass 'only a verified Codex job wait can defer a routine reminder and the original clock survives'

# A Stop hook killed by its native timeout never records the turn's end, so the
# primary read busy and no wake reached it. The Codex primary's own rollout,
# written after its Stop hooks, shows whether that turn ended.
if ! command -v lsof >/dev/null 2>&1; then
  pass 'skip: the primary turn backstop needs lsof'
  exit 0
fi
FM_HOME="$STATE/home"; SCRIPT_DIR="$ROOT/bin"; CODEX_HOME="$STATE/codex"
mkdir -p "$FM_HOME"
FM_HOME=$(cd "$FM_HOME" && pwd -P)
export FM_HOME SCRIPT_DIR CODEX_HOME
session=11111111-2222-3333-4444-555555555555
rollout="$CODEX_HOME/sessions/2026/12/07/rollout-2026-12-07T00-00-00-$session.jsonl"
mkdir -p "${rollout%/*}"
write_rollout() {  # <event:epoch>...
  python3 - "$rollout" "$session" "$FM_HOME" "$@" <<'PY'
import datetime as dt, json, sys
path, session, cwd, *events = sys.argv[1:]
rows = [{'type': 'session_meta', 'payload': {'id': session, 'cwd': cwd, 'source': 'cli', 'cli_version': '0.172.0'}}]
for item in events:
    kind, epoch = item.split(':')
    stamp = dt.datetime.fromtimestamp(int(epoch), dt.timezone.utc).strftime('%Y-%m-%dT%H:%M:%S.000Z')
    rows.append({'timestamp': stamp, 'type': 'event_msg', 'payload': {'type': kind, 'turn_id': 'turn-' + epoch}})
with open(path, 'w') as handle:
    handle.write(''.join(json.dumps(row) + '\n' for row in rows))
PY
}
rollout_epoch=0
fm_epoch_seconds_to rollout_epoch
write_rollout "task_started:$((rollout_epoch - 110))" "task_complete:$((rollout_epoch - 90))"
python3 -c 'import sys, time; handle = open(sys.argv[1]); time.sleep(120)' "$rollout" >/dev/null 2>&1 &
holder=$!
trap 'kill "$holder" 2>/dev/null || :' EXIT
i=0
until lsof -a -p "$holder" -Fn 2>/dev/null | grep -Fq "$session"; do
  i=$((i + 1)); [ "$i" -lt 50 ] || fail 'the rollout holder did not open its rollout'; sleep 0.1
done
printf '%s\n' "$holder" > "$STATE/.lock"
identity=$(fm_pid_identity "$holder")
printf 'row\n' > "$FM_WAKE_QUEUE"
turn() {  # <active-since> [<probe-not-before>]
  FM_PRIMARY_TURN_BACKSTOP_AFTER=${2:-0}
  fm_primary_wake_record "$STATE/.primary-turn" active "$1" "$holder" "$identity"
  fm_primary_wake_tick
  cut -f1 "$STATE/.primary-turn"
}
assert_equals active "$(turn "$((rollout_epoch - 30))")" 'a turn active for under a minute was read from its rollout'
assert_equals active "$(turn "$((rollout_epoch - 120))" "$((rollout_epoch + 999))")" 'the once-a-minute probe pacing was ignored'
assert_equals active "$(turn "$((rollout_epoch - 80))")" 'a turn that began after the last recorded end was marked ended'
write_rollout "task_started:$((rollout_epoch - 110))" "task_complete:$((rollout_epoch - 90))" "task_started:$((rollout_epoch - 70))"
assert_equals active "$(turn "$((rollout_epoch - 120))")" 'an open turn was marked ended'
write_rollout "task_started:$((rollout_epoch - 110))" "task_complete:$((rollout_epoch - 90))"
assert_equals idle "$(turn "$((rollout_epoch - 120))")" 'a turn its rollout shows ended still reads busy'
pass 'a Codex primary turn its Stop hook did not close is closed from its rollout'
