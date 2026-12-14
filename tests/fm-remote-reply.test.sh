#!/usr/bin/env bash
# End-to-end remote reply relay through fm-on and the process-event runner.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
TMP_ROOT=$(fm_test_tmproot fm-remote-reply)
PARENT="$TMP_ROOT/parent"
REMOTE="$TMP_ROOT/remote"
FAKEBIN=$(fm_fakebin "$TMP_ROOT/fake")
CLAIMS="$TMP_ROOT/claims"
mkdir -p "$PARENT/data" "$PARENT/state" "$REMOTE/state" "$REMOTE/data/reply" "$CLAIMS" "$TMP_ROOT/account"
export FM_TEST_LOGIN_HELPER="$ROOT/tests/remote-account-helpers.sh"
# shellcheck source=bin/fm-remote-job-lib.sh
. "$ROOT/bin/fm-remote-job-lib.sh"
# shellcheck source=bin/fm-procevent-lib.sh
. "$ROOT/bin/fm-procevent-lib.sh"
# The recorded worker pid is the serving child, not its restart supervisor, so
# stopping that pid alone leaves the supervisor to respawn - the leak
# tests/fm-remote-job-orphan-reap.test.sh pins. Stop the whole worker tree.
quiet_poll=
cleanup() {
  local worker_pid=''
  FM_HOME="$PARENT" FM_PROCEVENT_CLAIM_ROOT="$CLAIMS" \
    "$ROOT/bin/fm-procevent.sh" sweep-home >/dev/null 2>&1 || true
  if [ -f "$TMP_ROOT/remote-jobs/worker.pid" ]; then
    worker_pid=$(cat "$TMP_ROOT/remote-jobs/worker.pid")
    fm_remote_job_stop_worker_tree "$worker_pid" || true
  fi
  if [ -n "$quiet_poll" ]; then
    kill -TERM "$quiet_poll" 2>/dev/null || true
    wait "$quiet_poll" 2>/dev/null || true
  fi
  fm_test_remove_tree "$TMP_ROOT"
}
trap cleanup EXIT

cat > "$PARENT/data/secondmates.md" <<EOF
- ios - iOS delivery (host: remote-mac; root: $ROOT; home: $REMOTE; scope: iOS work; projects: alpha; added 2026-08-02)
EOF
printf '# Detailed remote answer\n\nThe build is green.\n' > "$REMOTE/data/reply/report.md"
printf '# Mentioned but never offered\n' > "$REMOTE/data/reply/prose-only.md"
: > "$REMOTE/state/parent-replies.status"
SOURCE_BEFORE="$TMP_ROOT/source-before"
cp "$REMOTE/state/parent-replies.status" "$SOURCE_BEFORE"

cat > "$FAKEBIN/fake-ssh" <<'SH'
#!/usr/bin/env bash
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) shift 2 ;;
    --) shift; break ;;
    *) exit 90 ;;
  esac
done
if [ -n "${FM_REMOTE_REPLY_POLL_LOG:-}" ]; then
  # One line per transport attempt, stamped so cases can measure launch spacing.
  perl -MTime::HiRes=time -e 'printf "%.3f\n", time' >> "$FM_REMOTE_REPLY_POLL_LOG"
fi
[ "${FM_REMOTE_REPLY_FAIL_READ:-}" != 1 ] || exit 255
# Any other status stands for the remote reader refusing the read.
[ -z "${FM_REMOTE_REPLY_READ_STATUS:-}" ] || exit "$FM_REMOTE_REPLY_READ_STATUS"
host=$1
entry=$2
shift 2
[ "$host" = remote-mac ] || exit 91
[ "$entry" = fm-remote-entrypoint.sh ] || exit 92
if [ -n "${FM_TEST_REMOTE_REPLY_FAIL_AT_OFFSET:-}" ]; then
  if python3 -c '
import base64, os, sys
args = base64.b64decode(sys.argv[1]).split(b"\0")
sys.exit(not (args[0] == b"fm-remote-delta-read.sh"
              and args[2] == os.fsencode(os.environ["FM_TEST_REMOTE_REPLY_FAIL_AT_OFFSET"])))
' "$4"; then
    exit 255
  fi
fi
if [ -n "${FM_TEST_REMOTE_REPLY_DIRECT_HOME:-}" ]; then
  # This fixture exercises the wire commands without depending on the remote
  # job scheduler. The other parts cover scheduling through the entrypoint.
  exec python3 -c '
import base64, os, sys
from pathlib import Path
_, root, home, wire = sys.argv[1:]
root, home = (Path(os.fsdecode(base64.b64decode(value))) for value in (root, home))
assert home == Path(os.environ["FM_TEST_REMOTE_REPLY_DIRECT_HOME"])
args = [os.fsdecode(value) for value in base64.b64decode(wire).split(b"\0")[:-1]]
assert args[0] in ("fm-remote-delta-read.sh", "fm-remote-file.sh")
os.environ["FM_HOME"] = str(home)
for name in ("FM_STATE_OVERRIDE", "FM_DATA_OVERRIDE", "FM_CONFIG_OVERRIDE"):
    os.environ.pop(name, None)
os.execv(root / "bin" / args[0], args)
' "$@"
fi
. "$FM_TEST_LOGIN_HELPER" || exit 93
fm_test_remote_login "${FM_REMOTE_JOB_STATE_ROOT%/*}/account" || exit 94
exec "$FM_FAKE_REMOTE_ENTRYPOINT" "$@"
SH
chmod +x "$FAKEBIN/fake-ssh"

remote_env() {
  FM_HOME="$PARENT" \
  FM_ROOT_OVERRIDE="$ROOT" \
  FM_PROCEVENT_CLAIM_ROOT="$CLAIMS" \
  FM_SSH_BIN="$FAKEBIN/fake-ssh" \
  FM_FAKE_REMOTE_ENTRYPOINT="$ROOT/bin/fm-remote-entrypoint.sh" \
  FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux \
  FM_REMOTE_JOB_STATE_ROOT="$TMP_ROOT/remote-jobs" \
  FM_REMOTE_REPLY_WAIT_SECONDS="${FM_REMOTE_REPLY_WAIT_SECONDS:-10}" \
  "$@"
}

wait_for() {
  local path=$1 deadline=$((SECONDS + 60))
  while [ "$SECONDS" -lt "$deadline" ]; do
    [ -e "$path" ] && return 0
    sleep 0.05
  done
  return 1
}

reply_owner() {
  remote_env "$ROOT/bin/fm-procevent.sh" list 2>/dev/null \
    | awk -v id="$SID" 'NR > 1 && $1 == id { print $3; exit }'
}

# A stale claim can outlive its runner until the next start reclaims it.
wait_for_new_reply_listener() { # <previous-claim-token>
  local previous=$1 token deadline=$((SECONDS + 120))
  while [ "$SECONDS" -lt "$deadline" ]; do
    token=$(sed -n '3p' "$CLAIMS/$SID.claim" 2>/dev/null || true)
    if [ -n "$token" ] && [ "$token" != "$previous" ] && [ "$(reply_owner)" = live ]; then
      return 0
    fi
    sleep 0.1
  done
  return 1
}

REPLY_START_PID=
stop_reply_listener() {
  local pid _
  pid=$(sed -n '2p' "$CLAIMS/$SID.claim" 2>/dev/null || true)
  case "$pid" in ''|*[!0-9]*) return 0 ;; esac
  kill -TERM -- -"$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
  # The claim remains unavailable until every live member of the runner group exits.
  for _ in $(seq 1 600); do
    if ! fm_procevent_group_alive "$pid"; then
      if [ -n "$REPLY_START_PID" ]; then
        wait "$REPLY_START_PID" 2>/dev/null || true
        REPLY_START_PID=
      fi
      return 0
    fi
    sleep 0.1
  done
  return 1
}

# Block until this generation's capture has been applied. A live listener keeps
# its claim across polls, so start is only launched when nothing owns the source.
await_reply_result() { # <result-path>
  local result=$1 handled=${1%.result}.handled deadline=$((SECONDS + 300)) next_check=0
  while [ "$SECONDS" -lt "$deadline" ]; do
    [ -s "$result" ] && [ -f "$handled" ] && return 0
    if [ "$SECONDS" -ge "$next_check" ]; then
      if [ "$(reply_owner)" != live ] && { [ -z "$REPLY_START_PID" ] || ! kill -0 "$REPLY_START_PID" 2>/dev/null; }; then
        remote_env "$ROOT/bin/fm-procevent.sh" start "$SID" >/dev/null 2>&1 &
        REPLY_START_PID=$!
      fi
      next_check=$((SECONDS + 10))
    fi
    sleep 0.05
  done
  return 1
}

sha256_file() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    sha256sum "$1" | awk '{print $1}'
  fi
}

# Drive the real delta-reader executable across its unchanged-file wait.
# The recording sleep appends a complete line after the initial empty snapshot,
# so the next snapshot must deliver it without consuming or modifying the log.
delta_cadence_case() {
  local label=$1 override=$2 expected=$3 dir log empty_hash
  dir="$TMP_ROOT/delta-$label"
  mkdir -p "$dir/bin" "$dir/home/state"
  log="$dir/home/state/replies.status"
  : > "$log"
  empty_hash=$(sha256_file "$log")
  cat > "$dir/bin/sleep" <<'SH'
#!/bin/bash
printf '%s\n' "$1" >> "$FM_DELTA_SLEEP_LOG"
printf 'cadence-delivered\n' >> "$FM_DELTA_APPEND_LOG"
exec /bin/sleep "$@"
SH
  chmod +x "$dir/bin/sleep"
  FM_HOME="$dir/home" PATH="$dir/bin:$PATH" FM_REMOTE_DELTA_POLL_SECONDS="$override" \
    FM_DELTA_SLEEP_LOG="$dir/sleeps" FM_DELTA_APPEND_LOG="$log" \
    "$BASH" "$ROOT/bin/fm-remote-delta-read.sh" state/replies.status 0 "$empty_hash" 30 \
    > "$dir/result" || fail "$label delta reader failed"
  [ "$(cat "$dir/sleeps")" = "$expected" ] || fail "$label delta reader did not wait $expected seconds"
  assert_grep 'status=delta' "$dir/result" "$label delta reader did not publish a delta"
  assert_grep 'cadence-delivered' "$dir/result" "$label delta reader lost the appended complete line"
  [ "$(cat "$log")" = cadence-delivered ] || fail "$label delta reader changed its source log"
  pass "$label delta reader waits $expected seconds then delivers a non-destructive complete-line delta"
}
case "${FM_TEST_SUITE_PART:-0}" in 0|1|2|3|4|5|6|7|8|9|10|11|12|13|14|15|16|17|18) ;; *) echo "invalid suite part" >&2; exit 2 ;; esac
if [ "${FM_TEST_SUITE_PART:-0}" = 0 ]; then
  delta_cadence_case default '' 0.5
  delta_cadence_case override 0.07 0.07
fi

ADAPTER="$ROOT/bin/fm-procevent-remote-reply.sh"
SID=$(remote_env "$ADAPTER" source-id ios)
out=$(remote_env "$ADAPTER" arm ios)
assert_contains "$out" "armed: $SID offset=0" "remote reply source was not armed at the empty cursor"

if [ "${FM_TEST_SUITE_PART:-0}" = 18 ]; then
# Every read here either fails before the remote entrypoint or is an empty wait
# the direct fixture serves, so this part needs no remote job scheduler.
export FM_TEST_REMOTE_REPLY_DIRECT_HOME="$REMOTE"
# Each relaunch of an unreachable source costs a runner, its guard and a
# transport attempt, so repeated unavailable reads must space out the source's
# restarts (BASE doubling to CAP), while a refusal keeps the ordinary cadence
# and the first successful read restores it. Every `start` below stands for the
# watcher's reconcile relaunching the source after the previous runner ended.
# A gap is measured between transport attempts, so it can fall short of its
# launch spacing by the runner's own start-up jitter; each bound allows 1s.
poll_gap() { # <log> <n>: seconds between attempt n-1 and attempt n
  awk -v n="$2" 'NR == n - 1 { a = $1 } NR == n { printf "%.3f\n", $1 - a }' "$1"
}
gap_at_least() { awk -v g="$1" -v m="$2" 'BEGIN { exit !(g >= m) }'; }
backoff_start() { # <poll-log> [env assignments...]
  local log=$1
  shift
  env "$@" FM_REMOTE_REPLY_POLL_LOG="$log" FM_PROCEVENT_LAUNCH_FLOOR_SECONDS=1 \
    FM_PROCEVENT_UNAVAILABLE_BACKOFF_SECONDS=4 FM_PROCEVENT_UNAVAILABLE_BACKOFF_CAP_SECONDS=10 \
    FM_HOME="$PARENT" FM_ROOT_OVERRIDE="$ROOT" FM_PROCEVENT_CLAIM_ROOT="$CLAIMS" \
    FM_SSH_BIN="$FAKEBIN/fake-ssh" FM_FAKE_REMOTE_ENTRYPOINT="$ROOT/bin/fm-remote-entrypoint.sh" \
    FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux FM_REMOTE_JOB_STATE_ROOT="$TMP_ROOT/remote-jobs" \
    "$ROOT/bin/fm-procevent.sh" start "$SID"
}
BACKOFF_LOG="$TMP_ROOT/backoff-polls"
: > "$BACKOFF_LOG"
for _ in 1 2; do
  backoff_start "$BACKOFF_LOG" FM_REMOTE_REPLY_READ_STATUS=1 >/dev/null 2>&1 \
    || fail "a refused reader did not leave the runner"
done
gap=$(poll_gap "$BACKOFF_LOG" 2)
! gap_at_least "$gap" 3.5 || fail "a refused read delayed the next launch: ${gap}s"
for _ in 1 2 3 4; do
  backoff_start "$BACKOFF_LOG" FM_REMOTE_REPLY_FAIL_READ=1 >/dev/null 2>&1 \
    || fail "an unavailable reader did not leave the runner"
done
gap=$(poll_gap "$BACKOFF_LOG" 3)
! gap_at_least "$gap" 3.5 || fail "a first unavailable read waited after a refusal: ${gap}s"
gap=$(poll_gap "$BACKOFF_LOG" 4)
gap_at_least "$gap" 3 || fail "a second unavailable read relaunched after ${gap}s, not the 4s backoff"
gap=$(poll_gap "$BACKOFF_LOG" 5)
gap_at_least "$gap" 7 || fail "the backoff did not grow to 8s: third unavailable read after ${gap}s"
gap=$(poll_gap "$BACKOFF_LOG" 6)
gap_at_least "$gap" 9 || fail "the backoff did not reach its 10s cap: ${gap}s"
! gap_at_least "$gap" 15 || fail "the backoff exceeded its cap: ${gap}s"
backoff_start "$BACKOFF_LOG" FM_REMOTE_REPLY_WAIT_SECONDS=1 \
  > "$TMP_ROOT/backoff-recovered.out" 2>&1 &
REPLY_START_PID=$!
polls=0
for _ in $(seq 1 1200); do
  polls=$(wc -l < "$BACKOFF_LOG" | tr -d ' ')
  [ "$polls" -ge 8 ] && break
  sleep 0.1
done
[ "$polls" -ge 8 ] || fail "the recovered reply listener did not poll twice"
stop_reply_listener || fail "the recovered reply listener did not stop"
gap=$(poll_gap "$BACKOFF_LOG" 7)
gap_at_least "$gap" 9 || fail "a relaunch skipped the pending backoff: ${gap}s"
gap=$(poll_gap "$BACKOFF_LOG" 8)
! gap_at_least "$gap" 6 || fail "a successful read did not restore the normal cadence: ${gap}s"
if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
  printf 'Backoff gaps (s): refusal=%s unavailable=%s,%s,%s,%s pending=%s recovered=%s\n' \
    "$(poll_gap "$BACKOFF_LOG" 2)" "$(poll_gap "$BACKOFF_LOG" 3)" "$(poll_gap "$BACKOFF_LOG" 4)" \
    "$(poll_gap "$BACKOFF_LOG" 5)" "$(poll_gap "$BACKOFF_LOG" 6)" "$(poll_gap "$BACKOFF_LOG" 7)" \
    "$(poll_gap "$BACKOFF_LOG" 8)"
fi
pass "repeated transport failures space out the source's restarts until a read succeeds"
echo "ALL TESTS PASSED"
exit 0
fi

if [ "${FM_TEST_SUITE_PART:-0}" = 17 ]; then
  # Drive the native producer, delta reader, ingest, and listener separately
  # so a stopped listener can be replaced while all its durable state remains.
  printf 'ios\n' > "$REMOTE/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=remote\n' > "$REMOTE/.fm-secondmate-parent"
  export FM_TEST_REMOTE_REPLY_DIRECT_HOME="$REMOTE"
  mkdir -p "$REMOTE/data/.delegations"
  cursor="$PARENT/state/remote-replies/ios.cursor"
  capture="$TMP_ROOT/native-delta"
  ingest_native_delta() {
    local offset=0 hash
    if [ -f "$cursor" ]; then
      offset=$(sed -n 's/^offset=//p' "$cursor")
      hash=$(sed -n 's/^prefix_sha256=//p' "$cursor")
    else
      hash=$(sha256_file "$SOURCE_BEFORE")
    fi
    FM_HOME="$REMOTE" "$ROOT/bin/fm-remote-delta-read.sh" state/parent-replies.status "$offset" "$hash" 1 \
      > "$capture" || fail "native delta capture failed"
    remote_env "$ADAPTER" ingest ios "$capture" || fail "native delta ingestion failed"
  }
  reconcile_delivery() {
    local rc=0
    FM_REMOTE_REPLY_WAIT_SECONDS=1 remote_env "$ADAPTER" source ios >/dev/null || rc=$?
    [ "$rc" -eq 75 ] || fail "native reply source failed while reconciling outcomes (exit $rc)"
  }
  write_owner() { # <id> <spawn-gen> <harness> <backend> [spawned-at]
    cat > "$PARENT/state/$1.meta" <<EOF
kind=scout
endpoint_task_id=$1
spawn_gen=$2
spawned_at=${5:-2000-01-01T00:00:00Z}
harness=$3
backend=$4
EOF
    printf 'paused: waiting for review [wait-job=review]\n' > "$PARENT/state/$1.status"
  }
  close_remote_piece() { # <child> <owner> [report extension] [terminal state]
    local child=$1 owner=$2 terminal=${4:-done}
    printf '%s\n' "$owner" > "$REMOTE/data/.delegations/$child"
    mkdir -p "$REMOTE/data/$child"
    [ -z "${3:-}" ] || printf '# Report for %s\n' "$child" > "$REMOTE/data/$child/report.$3"
    printf 'kind=scout\nmode=scout\nspawn_gen=child-%s\n' "$child" > "$REMOTE/state/$child.meta"
    printf '%s: review complete\n' "$terminal" > "$REMOTE/state/$child.status"
    FM_HOME="$REMOTE" "$ROOT/bin/fm-inactive-reconcile.sh" report "$child" --try-lock \
      || fail "native child close failed"
  }
  owner_outcomes() { # <owner>
    remote_env "$ROOT/bin/fm-primary-action.sh" outcomes "$1"
  }
  verify_staged() { # <owner> <child> <report extension>
    local result
    assert_absent "$PARENT/state/$1.inbox/001.msg" "a bare remote result entered the worker inbox"
    result=$(owner_outcomes "$1") || fail "the primary could not read delegated evidence"
    assert_contains "$result" "Delegated task: ios:$2" "the result was not staged for the owner"
    assert_contains "$result" "Report: $PARENT/data/remote-secondmates/ios/data/$2/report.$3" \
      "the staged report has no local path"
  }

  write_owner integrator original codex herdr
  printf 'park_phase=parked\nspawn_gen=original\n' > "$PARENT/state/integrator.parked"
  write_owner integrator-other other claude tmux
  close_remote_piece review integrator md
  ingest_native_delta
  assert_grep 'child review done:' "$PARENT/state/ios.status" "native ingest did not mirror the child outcome"
  assert_present "$PARENT/data/remote-secondmates/ios/data/review/report.md" "native ingest did not mirror the report"
  # An older adapter could finish mirroring before staging the delivery.
  journal="$PARENT/state/remote-replies/ios.outcomes"
  if [ -d "$journal" ]; then
    mv "$journal" "$TMP_ROOT/new-version-journal"
  fi
  reconcile_delivery
  verify_staged integrator review md
  assert_grep 'spawn_gen=original' "$PARENT/state/integrator.parked" "a report for an unrelated job resumed the worker"
  [ -z "$(owner_outcomes integrator-other)" ] || fail "the result was staged for a similarly named owner"
  set -- "$journal"/child-outcome-review-done-*.staged
  [ -f "$1" ] || fail "the mirrored outcome has no staging receipt"
  pass "an upgraded listener stages the report for its exact owner without waking an unrelated parked wait"

  cat "$REMOTE/state/parent-replies.status" > "$TMP_ROOT/duplicate"
  cat "$TMP_ROOT/duplicate" >> "$REMOTE/state/parent-replies.status"
  ingest_native_delta
  reconcile_delivery
  [ "$(owner_outcomes integrator | grep -c '^Outcome: ')" -eq 1 ] || fail "the mirror replay duplicated the staged result"
  verify_staged integrator review md
  pass "duplicate outcome leaves one primary record and no worker delivery"

  write_owner legacy-owner legacy claude tmux
  close_remote_piece legacy legacy-owner md
  legacy_key=$(sed -n 's/^done \[key=\(child-outcome-legacy-done-[0-9a-f]*\)\].*/\1/p' "$REMOTE/state/parent-replies.status")
  [ -n "$legacy_key" ] || fail "the legacy fixture has no native outcome key"
  mkdir -p "$PARENT/state/legacy-owner.inbox/handled"
  printf 'Outcome: %s\n' "$legacy_key" > "$PARENT/state/legacy-owner.inbox/handled/001.msg"
  printf 'legacy-owner\nlegacy\n001.msg\n' > "$journal/$legacy_key.deposited"
  ingest_native_delta
  reconcile_delivery
  assert_grep "$legacy_key" "$PARENT/state/legacy-owner.inbox/handled/001.msg" "the upgrade lost an earlier acknowledgement"
  assert_present "$journal/$legacy_key.deposited" "the upgrade lost an earlier transport receipt"
  assert_present "$PARENT/data/remote-secondmates/ios/data/legacy/report.md" "the upgrade lost the mirrored legacy report"
  assert_absent "$PARENT/state/legacy-owner.inbox/002.msg" "an already delivered outcome replayed"
  pass "an existing mirror, deposit receipt and worker acknowledgement survive an upgrade"

  write_owner late-owner waiting claude tmux
  close_remote_piece late late-owner
  ingest_native_delta
  reconcile_delivery
  assert_absent "$PARENT/state/late-owner.inbox/001.msg" "a reportless outcome was deposited"
  assert_contains "$(owner_outcomes late-owner)" "Delegated task: ios:late" "a late report hid the child outcome"
  write_owner late-owner resumed claude tmux
  printf 'scope_authority_gen=waiting\n' >> "$PARENT/state/late-owner.meta"
  printf '# Late HTML report\n' > "$REMOTE/data/late/report.html"
  reconcile_delivery
  verify_staged late-owner late html
  pass "a late report joins the same result after a verified resume without a second status"

  cat > "$FAKEBIN/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  display-message) printf '%%1\n' ;;
  capture-pane) printf 'idle\n> \n' ;;
esac
SH
  chmod +x "$FAKEBIN/tmux"
  printf 'window=firstmate:fm-late-owner\n' >> "$PARENT/state/late-owner.meta"
  late_key=$(owner_outcomes late-owner | sed -n 's/^Outcome: //p')
  instruction='Keep the delivery ready and leave activation gated.'
  disposition() {
    env -u FM_TASK_ID PATH="$FAKEBIN:$PATH" FM_SEND_NO_GUARD=1 FM_SEND_SETTLE=0 FM_HOME="$PARENT" \
      bash "$ROOT/bin/fm-primary-action.sh" "$@"
  }
  disposition open late-owner inventory 'Decide how to use the remote inventory' >/dev/null || fail "could not open the remote action"
  deliver_remote_disposition() {
    disposition deliver-outcome late-owner inventory ios:late "$late_key" disposition "$instruction"
  }
  receipt=$(deliver_remote_disposition) || fail "could not send the disposition with the remote result"
  assert_equals "$receipt" late-owner.inbox/001.msg "the remote result and disposition have no common receipt"
  assert_grep "$instruction" "$PARENT/state/$receipt" "the combined message omitted the disposition"
  assert_grep "$late_key" "$PARENT/state/$receipt" "the combined message omitted the remote outcome key"
  assert_grep "Report: $PARENT/data/remote-secondmates/ios/data/late/report.html" "$PARENT/state/$receipt" \
    "the combined message omitted the mirrored report"
  mv "$PARENT/state/$receipt" "$PARENT/state/late-owner.inbox/handled/"
  assert_equals "$(deliver_remote_disposition)" "$receipt" "a remote disposition retry lost the existing receipt"
  assert_absent "$PARENT/state/late-owner.inbox/002.msg" "the remote disposition was sent twice"
  pass "the primary's disposition and remote report arrive as one actionable message"

  close_remote_piece missing absent-owner md
  write_owner replaced-owner previous codex cmux
  close_remote_piece replaced replaced-owner
  ingest_native_delta
  reconcile_delivery
  assert_absent "$PARENT/state/absent-owner.inbox/001.msg" "an absent owner was given a new inbox record"
  set -- "$journal"/child-outcome-missing-done-*.pending
  [ ! -e "$1" ] || fail "a result for a closed owner stays pending and is retried on every listener iteration"
  set -- "$journal"/child-outcome-missing-done-*.unrouted
  [ -f "$1" ] || fail "a result for a closed owner left no unrouted record"
  write_owner absent-owner later-respawn claude tmux 2099-01-01T00:00:00Z
  write_owner replaced-owner replacement codex cmux
  printf '# Report after reassignment\n' > "$REMOTE/data/replaced/report.md"
  reconcile_delivery
  assert_absent "$PARENT/state/replaced-owner.inbox/001.msg" "a replacement worker received the previous worker's outcome"
  assert_absent "$PARENT/state/absent-owner.inbox/001.msg" "a worker created after the result was treated as its absent owner"
  assert_grep 'child missing done:' "$PARENT/state/ios.status" "absence discarded the mirrored result"
  assert_grep 'child replaced done:' "$PARENT/state/ios.status" "reassignment discarded the mirrored result"
  pass "absent and reassigned owners leave the remote results retained"

  write_owner resumed-owner same-session pi cmux
  printf 'scope_authority_gen=first-session\n' >> "$PARENT/state/resumed-owner.meta"
  mkdir -p "$PARENT/state/primary-actions"
  printf 'blocked stage creation\n' > "$PARENT/state/primary-actions/resumed-owner"
  close_remote_piece resumed resumed-owner md
  ingest_native_delta
  reconcile_delivery
  assert_grep 'child resumed done:' "$PARENT/state/ios.status" "failed staging lost the accepted result"
  set -- "$journal"/child-outcome-resumed-done-*.pending
  [ -f "$1" ] || fail "interrupted staging lost the pending binding"
  # The pre-upgrade journal pinned the current generation in its last field.
  sed -n '1,4p' "$1" > "$TMP_ROOT/legacy-pending"
  printf 'same-session\n' >> "$TMP_ROOT/legacy-pending"
  mv "$TMP_ROOT/legacy-pending" "$1"
  rm -f -- "$PARENT/state/primary-actions/resumed-owner"
  reconcile_delivery
  verify_staged resumed-owner resumed md
  assert_grep 'first-session' "${1%.pending}.staged" "the upgraded listener lost the pending owner's verified lineage"
  pass "an upgraded listener recovers a staging interruption after native receipt"

  write_owner intermediate-owner intermediate-launch pi cmux
  printf 'scope_authority_gen=initial-launch\n' >> "$PARENT/state/intermediate-owner.meta"
  printf 'blocked stage creation\n' > "$PARENT/state/primary-actions/intermediate-owner"
  close_remote_piece intermediate intermediate-owner
  ingest_native_delta
  reconcile_delivery
  set -- "$journal"/child-outcome-intermediate-done-*.pending
  assert_present "$1" "the intermediate fixture did not retain the accepted outcome"
  sed -n '1,4p' "$1" > "$TMP_ROOT/legacy-pending"
  printf 'intermediate-launch\n' >> "$TMP_ROOT/legacy-pending"
  mv "$TMP_ROOT/legacy-pending" "$1"
  rm -f -- "$PARENT/state/primary-actions/intermediate-owner"
  sessions="$TMP_ROOT/intermediate-sessions.jsonl"
  cat > "$sessions" <<'JSON'
{"launch":"initial-launch","started_at":"1999-01-01T00:00:00Z","status":"archived"}
{"launch":"intermediate-launch","started_at":"2000-01-01T00:00:00Z","status":"archived"}
JSON
  cp "$sessions" "$TMP_ROOT/verified-launches"
  cat >> "$sessions" <<'JSON'
{"launch":"replacement-root","started_at":"2098-01-01T00:00:00Z","status":"archived"}
{"launch":"replacement-resume","started_at":"2099-01-01T00:00:00Z","status":"active"}
JSON
  write_owner intermediate-owner replacement-resume pi cmux 2099-01-01T00:00:00Z
  printf 'scope_authority_gen=replacement-root\nsessions_file=%s\n' "$sessions" >> "$PARENT/state/intermediate-owner.meta"
  printf '# Late report for an intermediate launch\n' > "$REMOTE/data/intermediate/report.md"
  reconcile_delivery
  [ -z "$(owner_outcomes intermediate-owner)" ] || fail "an unrelated lineage adopted an older pending result"
  assert_present "$1" "a replacement retired the original pending result"

  mv "$TMP_ROOT/verified-launches" "$sessions"
  printf '%s\n' '{"launch":"later-resume","started_at":"2099-01-01T00:00:00Z","status":"active"}' >> "$sessions"
  write_owner intermediate-owner later-resume pi cmux 2099-01-01T00:00:00Z
  printf 'scope_authority_gen=initial-launch\nsessions_file=%s\n' "$sessions" >> "$PARENT/state/intermediate-owner.meta"
  reconcile_delivery
  verify_staged intermediate-owner intermediate md
  assert_grep 'initial-launch' "${1%.pending}.staged" "the intermediate pin did not carry its original lineage"
  pass "a legacy intermediate pin survives another verified resume and refuses another incarnation"

  write_owner historical-owner historical-launch claude tmux
  close_remote_piece historical historical-owner md failed
  ingest_native_delta
  historical_key=$(sed -n 's/^failed \[key=\(child-outcome-historical-failed-[0-9a-f]*\)\].*/\1/p' "$REMOTE/state/parent-replies.status")
  [ -n "$historical_key" ] || fail "the historical fixture has no native failure key"
  # The old listener mirrored the failure and committed the cursor, but its
  # completed index covered successes only. Keep both old receipts in place.
  printf 'remote-mac\t%s\t%s\n' "$ROOT" "$REMOTE" > "$journal/.indexed"
  rm -f -- "$journal/.indexed-v2" "$journal/.indexed-v3" "$journal/.indexed-v4" "$journal/$historical_key.pending"
  cp "$cursor" "$TMP_ROOT/legacy-cursor"
  cp "$journal/$legacy_key.deposited" "$TMP_ROOT/legacy-deposit"
  reconcile_delivery
  verify_staged historical-owner historical md
  assert_contains "$(owner_outcomes historical-owner)" 'child historical failed:' "the historical failure lost its terminal state"
  reconcile_delivery
  [ "$(owner_outcomes historical-owner | grep -c '^Outcome: ')" -eq 1 ] || fail "a backfilled outcome was staged twice"
  cmp -s "$cursor" "$TMP_ROOT/legacy-cursor" || fail "index upgrade rewrote the committed cursor"
  cmp -s "$journal/$legacy_key.deposited" "$TMP_ROOT/legacy-deposit" || fail "index upgrade rewrote a legacy receipt"
  assert_grep "$legacy_key" "$PARENT/state/legacy-owner.inbox/handled/001.msg" "index upgrade changed an acknowledged delivery"
  pass "a continuous older index recovers a historical failure and preserves prior delivery receipts"

  write_owner prior-owner prior-launch claude tmux
  close_remote_piece prior-only prior-owner md failed
  ingest_native_delta
  prior_key=$(sed -n 's/^failed \[key=\(child-outcome-prior-only-failed-[0-9a-f]*\)\].*/\1/p' "$REMOTE/state/parent-replies.status")
  [ -n "$prior_key" ] || fail "the prior route has no native failure key"
  cp "$journal/$prior_key.pending" "$TMP_ROOT/prior-pending"
  write_owner prior-legacy-owner prior-legacy-launch claude tmux
  close_remote_piece prior-legacy prior-legacy-owner md failed
  ingest_native_delta
  prior_legacy_key=$(sed -n 's/^failed \[key=\(child-outcome-prior-legacy-failed-[0-9a-f]*\)\].*/\1/p' "$REMOTE/state/parent-replies.status")
  [ -n "$prior_legacy_key" ] || fail "the prior route has no legacy control key"
  sed -n '1,6p' "$journal/$prior_legacy_key.pending" > "$TMP_ROOT/prior-legacy-pending"
  cp "$TMP_ROOT/prior-legacy-pending" "$journal/$prior_legacy_key.pending"
  remote_env "$ADAPTER" retire ios >/dev/null || fail "the fixture could not retire its prior route"
  # Rearm after the source changed, while the parent retains the old mirror.
  # Put the failure beyond one reader page to exercise a full-prefix recovery.
  LC_ALL=C awk 'BEGIN { for (i = 0; i < 2000; i++) printf "working: rearmed source progress %04d\n", i }' \
    > "$REMOTE/state/parent-replies.status"
  write_owner rearmed-owner rearmed-launch claude tmux
  close_remote_piece rearmed rearmed-owner md failed
  write_owner rearmed-legacy-owner rearmed-legacy-launch claude tmux
  close_remote_piece rearmed-legacy rearmed-legacy-owner md failed
  remote_env "$ADAPTER" arm ios >/dev/null || fail "the fixture could not rearm its route"
  ingest_native_delta
  ingest_native_delta
  assert_grep "$prior_key" "$PARENT/state/.remote-reply-mirrored-ios" "the fixture lost its prior-route negative control"
  assert_present "$REMOTE/data/.delegations/prior-only" "the fixture lost its prior-route delegation"
  rearmed_key=$(sed -n 's/^failed \[key=\(child-outcome-rearmed-failed-[0-9a-f]*\)\].*/\1/p' "$REMOTE/state/parent-replies.status")
  [ -n "$rearmed_key" ] || fail "the rearmed route has no native failure key"
  assert_grep "$rearmed_key" "$PARENT/state/.remote-reply-mirrored-ios" "the rearmed failure never entered the mirror"
  # Keep the older pending format from this source alongside the pending
  # negatives from the retired source. Both generations share the endpoint.
  rearmed_legacy_key=$(sed -n 's/^failed \[key=\(child-outcome-rearmed-legacy-failed-[0-9a-f]*\)\].*/\1/p' "$REMOTE/state/parent-replies.status")
  [ -n "$rearmed_legacy_key" ] || fail "the rearmed route has no legacy control key"
  sed -n '1,6p' "$journal/$rearmed_legacy_key.pending" > "$TMP_ROOT/rearmed-legacy-pending"
  mv "$TMP_ROOT/rearmed-legacy-pending" "$journal/$rearmed_legacy_key.pending"
  # Model an older index that had no source proofs in its pending records.
  cp "$journal/.indexed" "$journal/.indexed-v2"
  cp "$journal/.indexed" "$journal/.indexed-v3"
  rm -f -- "$journal/.indexed-v4" "$journal/$rearmed_key.pending"

  # Use the real entrypoint and worker. A same-home poll keeps the lane busy
  # longer than the old history timeout, within the default queue budget.
  unset FM_TEST_REMOTE_REPLY_DIRECT_HOME
  # Match the transport-lane fixture: start the worker under a private account
  # before the SSH entrypoint resolves the system account in this local test.
  mkdir -p "$TMP_ROOT/account"
  (
    export FM_REMOTE_JOB_STATE_ROOT="$TMP_ROOT/remote-jobs" FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux
    fm_remote_job_ensure_worker "$ROOT" "$TMP_ROOT/account"
  ) || fail "the isolated remote worker did not become ready"
  : > "$REMOTE/state/quiet.status"
  remote_env "$ROOT/bin/fm-on.sh" ios fm-remote-delta-read.sh state/quiet.status 0 "$(sha256_file "$SOURCE_BEFORE")" 16 &
  quiet_poll=$!
  deadline=$((SECONDS + 30))
  while [ "$SECONDS" -lt "$deadline" ]; do
    for job_state in "$TMP_ROOT/remote-jobs"/jobs/*/state; do
      [ -f "$job_state" ] && [ "$(cat "$job_state")" = running ] && break 2
    done
    sleep 0.1
  done
  [ "$SECONDS" -lt "$deadline" ] || fail "the scheduler did not start the same-home job"

  poll_live_suffix() {
    cp "$cursor" "$TMP_ROOT/rearmed-cursor"
    cp "$PARENT/state/.remote-reply-mirrored-ios" "$TMP_ROOT/rearmed-mirror"
    printf 'working: the rearmed source has new traffic (%s)\n' "$1" >> "$REMOTE/state/parent-replies.status"
    FM_REMOTE_REPLY_WAIT_SECONDS=1 remote_env "$ADAPTER" source ios > "$capture" \
      || fail "the rearmed source did not return its new traffic"
    assert_equals "$(remote_env "$ADAPTER" classify "$capture")" delta "the active source did not return its ordinary delta"
    cmp -s "$cursor" "$TMP_ROOT/rearmed-cursor" || fail "backfill rewrote the rearmed cursor"
    cmp -s "$PARENT/state/.remote-reply-mirrored-ios" "$TMP_ROOT/rearmed-mirror" || fail "backfill rewrote the previous mirror"
    remote_env "$ADAPTER" ingest ios "$capture" || fail "the rearmed source did not ingest its new traffic"
  }

  poll_live_suffix queued
  quiet_rc=0
  wait "$quiet_poll" || quiet_rc=$?
  quiet_poll=
  assert_equals "$quiet_rc" 75 "the earlier same-home poll did not finish its wait"
  [ -z "$(owner_outcomes prior-owner)" ] || fail "retry staged a pending failure from the retired route"
  [ -z "$(owner_outcomes prior-legacy-owner)" ] || fail "retry staged a legacy pending failure from the retired route"
  [ -z "$(owner_outcomes rearmed-legacy-owner)" ] || fail "retry staged a legacy outcome before proving its source"
  history="$journal/.history/checkpoint"
  assert_present "$history" "the history page did not checkpoint after the ordinary queue wait"
  resume_at=$(sed -n '5p' "$history")
  [ "$resume_at" -gt 0 ] || fail "the history page made no progress"
  assert_absent "$journal/.indexed-v4" "the index finished without reading the second page"
  [ -z "$(owner_outcomes rearmed-owner)" ] || fail "the owner saw an unverified prefix"
  cp "$history" "$TMP_ROOT/rearmed-checkpoint"
  printf 'incomplete checkpoint write\n' > "$journal/.history/.outcome.fixture"

  FM_TEST_REMOTE_REPLY_FAIL_AT_OFFSET="$resume_at" poll_live_suffix interrupted
  cmp -s "$history" "$TMP_ROOT/rearmed-checkpoint" || fail "a failed read lost the committed history checkpoint"
  assert_absent "$journal/.indexed-v4" "a failed read finalized the history index"
  poll_live_suffix retried
  assert_present "$journal/.indexed-v4" "the retried history page did not finalize the index"
  assert_absent "$journal/.history" "completed history left the interrupted checkpoint writer's scratch"
  # The retry budget can leave journaled results for a later poll on a slow
  # host. Allow one more pass per pending row while keeping the queue and
  # checkpoint assertions on their original polls.
  for _ in "$journal"/*.pending; do
    if [ -f "$journal/$rearmed_key.staged" ] && [ -f "$journal/$rearmed_legacy_key.staged" ]; then break; fi
    reconcile_delivery
  done
  result=$(owner_outcomes rearmed-owner)
  assert_contains "$result" "$rearmed_key" "the rearmed route did not backfill its committed failure"
  verify_staged rearmed-owner rearmed md
  verify_staged rearmed-legacy-owner rearmed-legacy md
  [ -z "$(owner_outcomes prior-owner)" ] || fail "backfill staged a failure from the previous route"
  [ -z "$(owner_outcomes prior-legacy-owner)" ] || fail "backfill staged a legacy failure from the previous route"
  cmp -s "$journal/$prior_key.pending" "$TMP_ROOT/prior-pending" || fail "backfill rewrote a pending outcome from the previous route"
  cmp -s "$journal/$prior_legacy_key.pending" "$TMP_ROOT/prior-legacy-pending" || fail "backfill rewrote an unproven legacy outcome"
  assert_grep 'working: the rearmed source has new traffic (queued)' "$PARENT/state/ios.status" "live traffic did not pass the queued scan"
  assert_grep 'working: the rearmed source has new traffic (interrupted)' "$PARENT/state/ios.status" "live traffic did not pass the failed read"
  reconcile_delivery
  [ "$(owner_outcomes rearmed-owner | grep -c '^Outcome: ')" -eq 1 ] || fail "the rearmed result replayed"
  cmp -s "$journal/$legacy_key.deposited" "$TMP_ROOT/legacy-deposit" || fail "rearmed backfill rewrote a legacy receipt"
  assert_grep "$legacy_key" "$PARENT/state/legacy-owner.inbox/handled/001.msg" "rearmed backfill changed an acknowledged delivery"
  pass "a rearmed route recovers its committed failure without replaying the previous route"
  exit 0
fi

# The focused case uses the real cursor-anchored reader, with its complete
# output supplied locally to the runner to isolate acknowledgement from transport.
register_reply_delta_from_cursor() {
  local cursor=$1 offset hash delta="$TMP_ROOT/reply-cursor-delta"
  offset=$(sed -n 's/^offset=//p' "$cursor")
  hash=$(sed -n 's/^prefix_sha256=//p' "$cursor")
  FM_HOME="$REMOTE" "$ROOT/bin/fm-remote-delta-read.sh" state/parent-replies.status "$offset" "$hash" 1 > "$delta" \
    || return 1
  remote_env "$ROOT/bin/fm-procevent.sh" register remote-reply "$SID" -- cat "$delta" >/dev/null
}

test_reply_cursor_ack_recovery() (
  # Interrupt handling after its durable ingestion receipt, before the cursor
  # can be committed. A wake-queue ack alone leaves that capture pending.
  stop_reply_listener || fail "the reply listener did not stop before the cursor-write failure"
  real_mktemp=$(command -v mktemp)
  CURSOR_FAIL_BIN="$TMP_ROOT/cursor-fail-bin"
  mkdir -p "$CURSOR_FAIL_BIN"
  {
    cat <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  */state/remote-replies/.cursor.XXXXXX) exit 73 ;;
esac
SH
    printf 'exec %q "$@"\n' "$real_mktemp"
  } > "$CURSOR_FAIL_BIN/mktemp"
  chmod +x "$CURSOR_FAIL_BIN/mktemp"
  GEN=$(($1 + 1))
  CURSOR_RESULT="$PARENT/state/procevent-inbox/$SID.$GEN.result"
  cursor="$PARENT/state/remote-replies/ios.cursor"
  if [ ! -f "$cursor" ]; then
    mkdir -p "${cursor%/*}"
    printf 'schema=fm-remote-reply-cursor.v1\noffset=0\nprefix_sha256=%s\n' \
      "$(sha256_file "$SOURCE_BEFORE")" > "$cursor"
  fi
  cursor_before=$(cat "$cursor")
  printf 'working: recover the cursor write\n' >> "$REMOTE/state/parent-replies.status"
  register_reply_delta_from_cursor "$cursor" || fail "could not register the faulted reader"
  PATH="$CURSOR_FAIL_BIN:$PATH" remote_env "$ROOT/bin/fm-procevent.sh" start "$SID" \
    > "$TMP_ROOT/cursor-write-fail.out" 2>&1 || true
  assert_present "$CURSOR_RESULT" "the interrupted cursor commit lost its capture"
  assert_present "$PARENT/state/remote-replies/ios.$GEN.ingested" "cursor failure occurred before ingestion"
  assert_absent "${CURSOR_RESULT%.result}.handled" "cursor failure acknowledged the capture"
  [ "$(cat "$PARENT/state/remote-replies/ios.cursor")" = "$cursor_before" ] \
    || fail "the cursor-write fault did not leave the original cursor"

  DRAIN="$ROOT/bin/fm-wake-drain.sh"
  remote_env "$DRAIN" > "$TMP_ROOT/drain.out" 2> "$TMP_ROOT/drain.err" \
    || fail "the pending reply could not be presented"
  wake_seq=$(fm_test_wake_sequence_for_key "$TMP_ROOT/drain.out" "procevent:$SID:$GEN")
  recovery=$(fm_test_wake_generation "$TMP_ROOT/drain.err")
  [ -n "$wake_seq" ] && [ -n "$recovery" ] || fail "drain did not offer the pending reply acknowledgement"
  remote_env "$DRAIN" --ack "$wake_seq" --recovery-generation "$recovery" >/dev/null 2>&1 \
    || fail "wake-queue acknowledgement failed"
  assert_no_grep "procevent:$SID:$GEN" "$PARENT/state/.wake-queue" "the queue acknowledgement did not remove its row"
  assert_absent "${CURSOR_RESULT%.result}.handled" "queue acknowledgement marked the reply handled"
  reconcile_out=$(remote_env "$ROOT/bin/fm-procevent.sh" reconcile)
  assert_contains "$reconcile_out" 'published=1' "the pending capture did not survive a new reconcile process"
  assert_grep "procevent:$SID:$GEN" "$PARENT/state/.wake-queue" "the pending capture did not return to the queue"

  printf '%s\n' "$cursor_before" | sed "s/^prefix_sha256=.*/prefix_sha256=$(printf '%064d' 0)/" > "$cursor"
  if remote_env "$ADAPTER" handle ios "$GEN" "$CURSOR_RESULT" > "$TMP_ROOT/mismatched-cursor.out" 2>&1; then
    fail "a matching receipt advanced a different cursor prefix"
  fi
  assert_absent "${CURSOR_RESULT%.result}.handled" "a cursor conflict acknowledged the pending capture"
  printf '%s\n' "$cursor_before" > "$cursor"
  expected_offset=$(LC_ALL=C wc -c < "$REMOTE/state/parent-replies.status" | tr -d ' ')
  remote_env "$ADAPTER" handle ios "$GEN" "$CURSOR_RESULT" > "$TMP_ROOT/recovered-cursor.out" \
    || fail "handling could not resume the interrupted commit"
  assert_present "${CURSOR_RESULT%.result}.handled" "recovered commit did not acknowledge the capture"
  assert_grep "offset=$expected_offset" "$PARENT/state/remote-replies/ios.cursor" \
    "retry marked the capture handled while leaving the cursor behind"

  # The re-armed source must read only the new suffix. Keep that next capture
  # genuinely pending while repeating the first handling call.
  cursor_after=$(cat "$PARENT/state/remote-replies/ios.cursor")
  mv "$PARENT/state/ios.status" "$TMP_ROOT/ios-status-before-next"
  mkdir "$PARENT/state/ios.status"
  printf 'done: next reply after cursor recovery\n' >> "$REMOTE/state/parent-replies.status"
  register_reply_delta_from_cursor "$cursor" || fail "could not register the restarted reader"
  next_gen=$((GEN + 1))
  NEXT_RESULT="$PARENT/state/procevent-inbox/$SID.$next_gen.result"
  remote_env "$ROOT/bin/fm-procevent.sh" start "$SID" > "$TMP_ROOT/pending-next.out" 2>&1 || true
  assert_present "$NEXT_RESULT" "the re-armed source did not capture the next reply"
  assert_grep "from_offset=$expected_offset" "$NEXT_RESULT" "the re-armed source recaptured the preceding reply"
  assert_absent "${NEXT_RESULT%.result}.handled" "the reply with unavailable status was acknowledged"
  rmdir "$PARENT/state/ios.status"
  mv "$TMP_ROOT/ios-status-before-next" "$PARENT/state/ios.status"
  out=$(remote_env "$ADAPTER" handle ios "$GEN" "$CURSOR_RESULT")
  assert_contains "$out" "already-handled: $SID $GEN" "the repeated acknowledgement did not converge"
  [ "$(cat "$PARENT/state/remote-replies/ios.cursor")" = "$cursor_after" ] \
    || fail "the repeated acknowledgement advanced past the pending reply"
  assert_absent "${NEXT_RESULT%.result}.handled" "the repeated acknowledgement handled another capture"
  remote_env "$ADAPTER" handle ios "$next_gen" "$NEXT_RESULT" >/dev/null \
    || fail "the next pending reply could not be handled"
  for line in 'working: recover the cursor write' 'done: next reply after cursor recovery'; do
    [ "$(grep -Fxc "$line" "$PARENT/state/ios.status")" -eq 1 ] || fail "reply was omitted or mirrored twice: $line"
  done
  pass "a queue acknowledgement survives restart as pending, and adapter handling commits the cursor before acknowledging"
)

if [ "${FM_TEST_ONLY:-}" = test_reply_cursor_ack_recovery ]; then
  test_reply_cursor_ack_recovery 0
  exit $?
fi

if [ "${FM_TEST_SUITE_PART:-0}" = 0 ]; then
remote_env "$ROOT/bin/fm-procevent.sh" start "$SID" > "$TMP_ROOT/start-one.out" 2>&1 &
wait_for "$CLAIMS/$SID.claim" || fail "process-event runner never claimed the remote reply source"
printf 'done [corr=0123456789abcdef] [at=1700000000]: build verified report=data/reply/report.md\n' \
  >> "$REMOTE/state/parent-replies.status"
RESULT="$PARENT/state/procevent-inbox/$SID.1.result"
deadline=$((SECONDS + 300))
while [ "$SECONDS" -lt "$deadline" ]; do
  [ -s "$RESULT" ] && [ -f "${RESULT%.result}.handled" ] && break
  sleep 0.05
done
if [ ! -s "$RESULT" ] || [ ! -f "${RESULT%.result}.handled" ]; then
  printf 'runner output:\n%s\n' "$(cat "$TMP_ROOT/start-one.out")" >&2
  fail "the remote reply delta was not durably captured"
fi
assert_grep 'done [corr=0123456789abcdef]' "$RESULT" "captured delta lost the correlated status line"
# One remote note, one announcement: the adapter declares self-announcing, so a
# fully autohandled capture publishes NO check wake - the mirrored status bytes
# are the single announcement, observed here through the same signature-vs-seen
# gate the watcher's signal scan and the drain's annotation check consume.
if [ -e "$PARENT/state/.wake-queue" ] && grep -q "procevent remote-reply $SID 1" "$PARENT/state/.wake-queue"; then
  fail "an autohandled remote-reply capture still published a duplicate check wake"
fi
FM_STATE_OVERRIDE="$PARENT/state" bash -c '
  . "$1/bin/fm-wake-lib.sh"
  fm_wake_signal_seen_current "$2/state" "$2/state/ios.status"
' _ "$ROOT" "$PARENT" && fail "the mirrored reply bytes are not visible to the watcher signal scan"
cmp -s "$SOURCE_BEFORE" "$REMOTE/state/parent-replies.status" \
  && fail "fixture did not append the expected source line"
SOURCE_AFTER="$TMP_ROOT/source-after"
cp "$REMOTE/state/parent-replies.status" "$SOURCE_AFTER"
pass "a blocking non-destructive remote delta reaches durable process-event capture"

# The runner applies a captured result through this adapter itself, so the reply
# is already mirrored, acknowledged, and the next source re-armed before any
# handler runs. That is the primary guarantee; assert it before exercising the
# handler's own path below.
assert_grep 'done [corr=0123456789abcdef]' "$PARENT/state/ios.status" \
  "the captured reply was not applied to the parent status stream at capture"
assert_present "$PARENT/state/procevent-inbox/$SID.1.handled" \
  "the applied capture was left unacknowledged"
assert_present "$PARENT/state/procevent/$SID.source" \
  "applying the capture left the relay unarmed for the next delta"
pass "a captured delta is applied, acknowledged, and re-armed without a handler"

# Now the handler's own retry path, from the state a crash between applying and
# acknowledging leaves behind: the acknowledgement is gone and re-arming fails.
rm -f "$PARENT/state/procevent-inbox/$SID.1.handled"
rm -rf "$PARENT/state/procevent"
: > "$PARENT/state/procevent"
set +e
remote_env "$ADAPTER" handle ios 1 "$RESULT" > "$TMP_ROOT/handle-arm-fail.out" 2>&1
handle_arm_rc=$?
set -e
[ "$handle_arm_rc" -ne 0 ] || fail "reply handling acknowledged a result whose re-arm failed"
assert_grep 'done [corr=0123456789abcdef]' "$PARENT/state/ios.status" "failed re-arm lost the ingested reply"
assert_grep 'ingested: ios appended=0' "$TMP_ROOT/handle-arm-fail.out" "failed re-arm did not replay the committed reply"
rm -f "$PARENT/state/procevent"
mkdir "$PARENT/state/procevent"
reconcile_out=$(remote_env "$ROOT/bin/fm-procevent.sh" reconcile)
assert_contains "$reconcile_out" 'published=1' "failed re-arm did not leave the result eligible for retry"
out=$(remote_env "$ADAPTER" handle ios 1 "$RESULT")
assert_contains "$out" 'ingested: ios appended=0' "retried reply ingest was not idempotent"
assert_contains "$out" 'handled: remote-reply-ios 1' "captured generation was not acknowledged"
assert_grep 'done [corr=0123456789abcdef]' "$PARENT/state/ios.status" "parent status did not receive the correlated reply"
assert_grep 'data/remote-secondmates/ios/data/reply/report.md' "$PARENT/state/ios.status" "remote document pointer was not rewritten locally"
cmp -s "$REMOTE/data/reply/report.md" "$PARENT/data/remote-secondmates/ios/data/reply/report.md" \
  || fail "the path-confined remote document copy is not byte-identical"
cmp -s "$SOURCE_AFTER" "$REMOTE/state/parent-replies.status" \
  || fail "handling consumed or rewrote the remote append-only log"
expected_offset=$(LC_ALL=C wc -c < "$REMOTE/state/parent-replies.status" | tr -d ' ')
assert_grep "offset=$expected_offset" "$PARENT/state/remote-replies/ios.cursor" "reply cursor did not advance to the committed delta"
assert_grep 'done [corr=0123456789abcdef] [at=1700000000]: build verified' "$PARENT/state/ios.status" \
  "relay replaced the source event time with observation time"
pass "ingest appends one validated line, fetches its document, and advances the cursor"

out=$(remote_env "$ADAPTER" handle ios 1 "$RESULT")
assert_contains "$out" 'ingested: ios appended=0' "replayed result was not deduplicated"
assert_contains "$out" 'already-handled: remote-reply-ios 1' "replayed generation was not acknowledged idempotently"
[ "$(grep -cF 'done [corr=0123456789abcdef]' "$PARENT/state/ios.status")" -eq 1 ] \
  || fail "replayed ingest duplicated the parent status line"
pass "replayed capture has one deduplicated append and one durable handling identity"

printf 'working [corr=1111111111111111]: second generation\n' \
  >> "$REMOTE/state/parent-replies.status"
await_reply_result "$PARENT/state/procevent-inbox/$SID.2.result" \
  || fail "second reply generation was not captured"
RESULT_TWO="$PARENT/state/procevent-inbox/$SID.2.result"
# The runner already applied and acknowledged this capture. Drop that genuine
# acknowledgement and put an unsafe one in its place, so the handler's refusal
# to trust a non-regular marker stays under test.
rm -f "$PARENT/state/procevent-inbox/$SID.2.handled"
ln -s "$TMP_ROOT/missing-handled-marker" "$PARENT/state/procevent-inbox/$SID.2.handled"
set +e
remote_env "$ADAPTER" handle ios 2 "$RESULT_TWO" > "$TMP_ROOT/handle-two-unacked.out" 2>&1
handle_two_rc=$?
set -e
[ "$handle_two_rc" -ne 0 ] || fail "second generation acknowledged through an unsafe handled marker"
assert_grep 'working [corr=1111111111111111]' "$PARENT/state/ios.status" "unacknowledged generation was not ingested"
printf 'done [corr=2222222222222222]: third generation\n' \
  >> "$REMOTE/state/parent-replies.status"
await_reply_result "$PARENT/state/procevent-inbox/$SID.3.result" \
  || fail "third reply generation was not captured"
RESULT_THREE="$PARENT/state/procevent-inbox/$SID.3.result"
remote_env "$ADAPTER" handle ios 3 "$RESULT_THREE" >/dev/null \
  || fail "third reply generation was not handled"
rm -f "$PARENT/state/procevent-inbox/$SID.2.handled"
out=$(remote_env "$ADAPTER" handle ios 2 "$RESULT_TWO")
assert_contains "$out" 'ingested: ios appended=0' "earlier generation did not replay from its durable ingestion receipt"
assert_contains "$out" 'handled: remote-reply-ios 2' "earlier generation remained unacknowledged after later cursor advancement"
[ "$(grep -cF 'working [corr=1111111111111111]' "$PARENT/state/ios.status")" -eq 1 ] \
  || fail "earlier generation replay duplicated its parent status"
grep -Fxq 'working [corr=1111111111111111]: second generation' "$PARENT/state/ios.status" \
  || fail "relay invented an emission time for a legacy source event"
pass "later generations cannot invalidate an unacknowledged ingested result"

echo "ALL TESTS PASSED"
exit 0
fi

if [ "${FM_TEST_SUITE_PART:-0}" = 11 ]; then
# The channel mirrors the remote mate's content-bearing status lines at most once
# while omitting blank separators. A remote mate's own progress line and a NEWLY
# raised needs-decision carry no corr= by charter contract, and a delta carrying
# them alongside a correlated answer must ingest whole: every content-bearing
# line reaches the parent stream, the new decision reaches the parent's
# open-decision fold, the correlated line still settles its pending-reply record,
# and the cursor advances so the channel cannot wedge on a line it once refused.
# shellcheck source=bin/fm-pending-reply-lib.sh
. "$ROOT/bin/fm-pending-reply-lib.sh"
PENDING_CORR=$(fm_pending_reply_create "$PARENT" "$PARENT/state" ios 'audit the release chain')
[ -n "$PENDING_CORR" ] || fail "could not create the parent pending-reply record"
fm_pending_reply_mark_delivered "$PARENT/state" "$PENDING_CORR" \
  || fail "could not mark the pending-reply request delivered"
{
  printf 'working [key=version-audit]: family --version audit complete (data/reply/prose-only.md)\n'
  printf 'needs-decision [key=rough-cut-version]: implement --version or retire the tool\n'
  printf 'needs-decision [at=1700000000]: which base branch?\n'
  printf 'needs-decision [at=1700086400]: which base branch?\n'
  printf 'done [corr=%s]: release chain audited\n' "$PENDING_CORR"
} >> "$REMOTE/state/parent-replies.status"
await_reply_result "$PARENT/state/procevent-inbox/$SID.1.result" \
  || fail "the mirrored status stream was not captured"
RESULT_FOUR="$PARENT/state/procevent-inbox/$SID.1.result"
remote_env "$ADAPTER" handle ios 1 "$RESULT_FOUR" > "$TMP_ROOT/handle-mirror.out" 2>&1 \
  || fail "an uncorrelated status line stopped the delta: $(cat "$TMP_ROOT/handle-mirror.out")"
assert_grep 'working [key=version-audit]' "$PARENT/state/ios.status" "an uncorrelated progress line never reached the parent stream"
assert_grep 'needs-decision [key=rough-cut-version]' "$PARENT/state/ios.status" "a newly raised remote decision never reached the parent stream"
assert_grep "done [corr=$PENDING_CORR]" "$PARENT/state/ios.status" "the correlated answer sharing the delta was lost"
for epoch in 1700000000 1700086400; do
  grep -Fxq "needs-decision [at=$epoch]: which base branch?" "$PARENT/state/ios.status" \
    || fail "relay discarded a distinct event with identical text and a different time"
done
mirror_offset=$(LC_ALL=C wc -c < "$REMOTE/state/parent-replies.status" | tr -d ' ')
assert_grep "offset=$mirror_offset" "$PARENT/state/remote-replies/ios.cursor" \
  "the cursor did not advance past an uncorrelated line"
# The prose line NAMES a path that really does exist on the remote, so only the
# structured-pointer trigger can explain the parent never fetching it.
assert_absent "$PARENT/data/remote-secondmates/ios/data/reply/prose-only.md" \
  "a bare path mentioned in prose was fetched as though the line offered it"
assert_grep 'audit complete (data/reply/prose-only.md)' "$PARENT/state/ios.status" \
  "the prose mention was rewritten as though its document had been fetched"
assert_no_grep 'blocked [key=remote-reply-document-ios]' "$PARENT/state/ios.status" \
  "a bare path mentioned in prose raised a document transfer obligation"
pass "the remote status and decision model mirrors and the cursor advances"

# The newly raised decision must be indistinguishable from a local mate's, so the
# shared fold - not this adapter - decides it is open.
# shellcheck source=bin/fm-classify-lib.sh
. "$ROOT/bin/fm-classify-lib.sh"
OPEN=$(status_open_decisions "$PARENT/state/ios.status")
printf '%s' "$OPEN" | grep -q '^rough-cut-version	needs-decision	' \
  || fail "the remote mate's new decision did not surface as open to the parent: $OPEN"
[ "$(fm_pending_reply_get "$PARENT/state/pending-replies/$PENDING_CORR" phase)" = resolved ] \
  || fail "the correlated answer in the same delta did not settle its pending-reply record"
pass "a remote mate's new decision folds open exactly as a local mate's does"

# Ingesting the same generation again is idempotent: no duplicated lines and no
# cursor movement, so a replay can never wedge or double-count the stream.
remote_env "$ADAPTER" handle ios 1 "$RESULT_FOUR" >/dev/null 2>&1 || true
[ "$(grep -cF 'needs-decision [key=rough-cut-version]' "$PARENT/state/ios.status")" -eq 1 ] \
  || fail "replaying the mirrored delta duplicated the new decision"
assert_grep "offset=$mirror_offset" "$PARENT/state/remote-replies/ios.cursor" \
  "replaying the mirrored delta moved the cursor"
pass "a replayed mirrored delta is idempotent in both the stream and the cursor"
[ "$(grep -Fc ': which base branch?' "$PARENT/state/ios.status")" -eq 2 ] \
  || fail "replaying a delta duplicated distinct timed requests"
if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
  printf 'Remote source status records:\n'
  cat "$REMOTE/state/parent-replies.status"
  printf '\nParent status after handling and replaying generation 1:\n'
  cat "$PARENT/state/ios.status"
  printf '\nCommitted remote cursor:\n'
  cat "$PARENT/state/remote-replies/ios.cursor"
fi

echo "ALL TESTS PASSED"
exit 0
fi

if [ "${FM_TEST_SUITE_PART:-0}" = 12 ]; then
# Bytes crossing a machine boundary are normalized, never dropped: a control
# character cannot make the parent's status file unsafe and cannot stop the
# stream either.
printf 'blocked [key=ctl]: escape \033[31mhere\033[0m bell \007 caf\xc3\xa9 end\n' \
  >> "$REMOTE/state/parent-replies.status"
await_reply_result "$PARENT/state/procevent-inbox/$SID.1.result" \
  || fail "the control-character line was not captured"
RESULT_FIVE="$PARENT/state/procevent-inbox/$SID.1.result"
remote_env "$ADAPTER" handle ios 1 "$RESULT_FIVE" >/dev/null 2>&1 \
  || fail "a control character stopped the stream"
assert_grep 'blocked [key=ctl]: escape ?[31mhere' "$PARENT/state/ios.status" \
  "the control-character line was not mirrored in normalized form"
[ -z "$(LC_ALL=C tr -d '\11\12\40-\176\200-\377' < "$PARENT/state/ios.status")" ] \
  || fail "a control byte reached the parent status file"
assert_grep "$(printf 'caf\xc3\xa9 end')" "$PARENT/state/ios.status" \
  "normalization mangled a UTF-8 note a local secondmate could have written"
ctl_offset=$(LC_ALL=C wc -c < "$REMOTE/state/parent-replies.status" | tr -d ' ')
assert_grep "offset=$ctl_offset" "$PARENT/state/remote-replies/ios.cursor" \
  "the cursor did not advance past a control-character line"
pass "transported control bytes are normalized in place and never stop the stream"

printf 'status=delta\n' >> "$REMOTE/state/parent-replies.status"
await_reply_result "$PARENT/state/procevent-inbox/$SID.2.result" \
  || fail "the header-collision line was not captured"
RESULT_SIX="$PARENT/state/procevent-inbox/$SID.2.result"
remote_env "$ADAPTER" handle ios 2 "$RESULT_SIX" >/dev/null 2>&1 \
  || fail "a payload protocol-field name stopped the stream"
assert_grep 'status=delta' "$PARENT/state/ios.status" \
  "the payload protocol-field line did not reach the parent stream"
collision_offset=$(LC_ALL=C wc -c < "$REMOTE/state/parent-replies.status" | tr -d ' ')
assert_grep "offset=$collision_offset" "$PARENT/state/remote-replies/ios.cursor" \
  "the cursor did not advance past a payload protocol-field line"
pass "payload protocol-field names cannot collide with transport metadata"

printf 'working [key=nul-byte]: before\000after\n' >> "$REMOTE/state/parent-replies.status"
await_reply_result "$PARENT/state/procevent-inbox/$SID.3.result" \
  || fail "the NUL-bearing line was not captured"
RESULT_SEVEN="$PARENT/state/procevent-inbox/$SID.3.result"
remote_env "$ADAPTER" handle ios 3 "$RESULT_SEVEN" >/dev/null 2>&1 \
  || fail "a NUL byte stopped the stream"
assert_grep 'working [key=nul-byte]: before?after' "$PARENT/state/ios.status" \
  "the NUL byte was not normalized in place"
nul_offset=$(LC_ALL=C wc -c < "$REMOTE/state/parent-replies.status" | tr -d ' ')
assert_grep "offset=$nul_offset" "$PARENT/state/remote-replies/ios.cursor" \
  "the cursor did not advance past a NUL-bearing line"
pass "NUL bytes are normalized in place before shell line processing"

echo "ALL TESTS PASSED"
exit 0
fi

if [ "${FM_TEST_SUITE_PART:-0}" = 14 ]; then
# Commit a starting cursor through the real relay before testing retry.
printf 'working: initial cursor\n' >> "$REMOTE/state/parent-replies.status"
await_reply_result "$PARENT/state/procevent-inbox/$SID.1.result" || fail "initial cursor was not captured"
stop_reply_listener || fail "the reply listener did not stop before the obstructed document capture"
printf '# Retryable remote answer\n' > "$REMOTE/data/reply/retry.md"
printf 'done [key=retry-document]: retry local storage report=data/reply/retry.md\n' \
  >> "$REMOTE/state/parent-replies.status"
# Obstruct local document storage BEFORE the capture, so the runner's own
# automatic application fails for real. That is the documented fallback: a
# capture whose application does not complete stays unacknowledged and
# uncommitted, and the handler finishes it once storage recovers.
retry_destination="$PARENT/data/remote-secondmates/ios/data/reply/retry.md"
mkdir -p "$(dirname "$retry_destination")"
retry_decoy="$TMP_ROOT/retry-decoy.md"
printf 'local decoy\n' > "$retry_decoy"
ln -s "$retry_decoy" "$retry_destination"
remote_env "$ROOT/bin/fm-procevent.sh" start "$SID" >/dev/null 2>&1 \
  || fail "the retryable document line was not captured"
RESULT_EIGHT="$PARENT/state/procevent-inbox/$SID.2.result"
assert_absent "$PARENT/state/procevent-inbox/$SID.2.handled" \
  "a capture whose automatic application failed was acknowledged anyway"
# The self-announcing declaration never silences a capture the adapter could
# NOT fully apply: this one must still publish its check wake for the handler.
assert_grep "procevent remote-reply $SID 2" "$PARENT/state/.wake-queue" \
  "a not-fully-applied capture lost its check-wake announcement"
assert_no_grep 'retry local storage' "$PARENT/state/.wake-queue" \
  "reply payload leaked into the event queue"
retry_cursor_before=$(cat "$PARENT/state/remote-replies/ios.cursor")
set +e
remote_env "$ADAPTER" handle ios 2 "$RESULT_EIGHT" > "$TMP_ROOT/handle-local-document-failure.out" 2>&1
local_document_rc=$?
set -e
[ "$local_document_rc" -ne 0 ] || fail "local document storage failure committed the delta"
assert_grep 'could not store referenced remote document' "$TMP_ROOT/handle-local-document-failure.out" \
  "local document storage failure was misclassified as remote refusal"
[ "$(cat "$PARENT/state/remote-replies/ios.cursor")" = "$retry_cursor_before" ] \
  || fail "local document storage failure advanced the cursor"
assert_no_grep 'done [key=retry-document]' "$PARENT/state/ios.status" \
  "local document storage failure mirrored an undelivered line"
assert_no_grep 'blocked [key=remote-reply-document-ios]' "$PARENT/state/ios.status" \
  "local document storage failure raised a permanent remote refusal"
rm -f "$retry_destination"
remote_env "$ADAPTER" handle ios 2 "$RESULT_EIGHT" >/dev/null \
  || fail "the document delta did not succeed after local storage recovered"
assert_grep 'data/remote-secondmates/ios/data/reply/retry.md' "$PARENT/state/ios.status" \
  "the retried document pointer was not rewritten locally"
cmp -s "$REMOTE/data/reply/retry.md" "$retry_destination" \
  || fail "the retried remote document was not copied byte-identically"
retry_offset=$(LC_ALL=C wc -c < "$REMOTE/state/parent-replies.status" | tr -d ' ')
assert_grep "offset=$retry_offset" "$PARENT/state/remote-replies/ios.cursor" \
  "the recovered document delta did not advance the cursor"
pass "local document storage failures remain retryable until delivery succeeds"
echo "ALL TESTS PASSED"
exit 0
fi

# The independent document parts start from a fresh armed source.
if [ "${FM_TEST_SUITE_PART:-0}" != 0 ]; then
  # shellcheck source=bin/fm-pending-reply-lib.sh
  . "$ROOT/bin/fm-pending-reply-lib.sh"
  # shellcheck source=bin/fm-classify-lib.sh
  . "$ROOT/bin/fm-classify-lib.sh"
fi

# ---------------------------------------------------------------------------
# A document a line OFFERS is fetched; one the reader cannot deliver fails open.
# The reader cannot tell a report still being written from one that will never
# exist, so a refusal never becomes a decision on the parent's board: the line
# keeps its own pointer, the cursor advances, and an unkeyed note says why.
if [ "${FM_TEST_SUITE_PART:-0}" = 0 ]; then GEN=8; else GEN=0; fi
mirror_lines() { # <line>...
  GEN=$((GEN + 1))
  printf '%s\n' "$@" >> "$REMOTE/state/parent-replies.status"
  await_reply_result "$PARENT/state/procevent-inbox/$SID.$GEN.result" \
    || fail "generation $GEN was not captured"
  assert_present "$PARENT/state/procevent-inbox/$SID.$GEN.handled" \
    "generation $GEN was captured but never applied"
}
mirrored_cursor_is_current() { # <label>
  local offset
  offset=$(LC_ALL=C wc -c < "$REMOTE/state/parent-replies.status" | tr -d ' ')
  assert_grep "offset=$offset" "$PARENT/state/remote-replies/ios.cursor" "$1"
}
assert_no_document_decision() { # <label>
  if status_open_decisions "$PARENT/state/ios.status" | grep -q '^remote-reply-document-'; then
    fail "$1"
  fi
  assert_no_grep '[key=remote-reply-document-' "$PARENT/state/ios.status" "$1"
}

if [ "${FM_TEST_SUITE_PART:-0}" = 1 ]; then
printf '# valid report behind a malformed pointer\n' > "$REMOTE/data/reply/result.md"
mirror_lines 'working [key=malformed-report]: malformed offer report=data/reply/result.md.bak'
assert_absent "$PARENT/data/remote-secondmates/ios/data/reply/result.md" \
  "a valid prefix of a malformed report pointer was fetched"
assert_grep 'report=data/reply/result.md.bak' "$PARENT/state/ios.status" \
  "a valid prefix of a malformed report pointer was rewritten"
assert_no_document_decision "a malformed report pointer raised a document decision"
mirrored_cursor_is_current "a malformed report pointer prevented the cursor from advancing"
pass "a structured pointer must end at its token boundary"
fi

if [ "${FM_TEST_SUITE_PART:-0}" = 2 ]; then
printf '# valid report behind a malformed pointer\n' > "$REMOTE/data/reply/result.md"
printf '# first adjacent report\n' > "$REMOTE/data/reply/adjacent-a.md"
printf '# second adjacent report\n' > "$REMOTE/data/reply/adjacent-b.md"
mirror_lines 'done [key=adjacent-reports]: report=data/reply/adjacent-a.md,report=data/reply/adjacent-b.md report=data/reply/result.md alongside report=data/reply/result.md.bak'
cmp -s "$REMOTE/data/reply/adjacent-a.md" "$PARENT/data/remote-secondmates/ios/data/reply/adjacent-a.md" \
  || fail "the first comma-separated structured pointer was not fetched"
cmp -s "$REMOTE/data/reply/adjacent-b.md" "$PARENT/data/remote-secondmates/ios/data/reply/adjacent-b.md" \
  || fail "the second comma-separated structured pointer was not fetched"
cmp -s "$REMOTE/data/reply/result.md" "$PARENT/data/remote-secondmates/ios/data/reply/result.md" \
  || fail "the whitespace-separated structured pointer was not fetched"
assert_grep 'report=data/remote-secondmates/ios/data/reply/adjacent-a.md,report=data/remote-secondmates/ios/data/reply/adjacent-b.md report=data/remote-secondmates/ios/data/reply/result.md alongside report=data/reply/result.md.bak' "$PARENT/state/ios.status" \
  "structured pointer rewriting skipped an adjacent pointer or changed a malformed token"
mirrored_cursor_is_current "adjacent structured pointers prevented the cursor from advancing"
pass "adjacent pointers are fetched while malformed tokens remain unchanged"
fi

# A rejected candidate must not make the text right after it look like the start
# of a line: the second `report=` here has no boundary of its own.
if [ "${FM_TEST_SUITE_PART:-0}" = 3 ]; then
printf '# glued report\n' > "$REMOTE/data/reply/glued.md"
mirror_lines 'working [key=glued-pointers]: glued report=data/reply/glued-prefix.mdreport=data/reply/glued.md'
assert_absent "$PARENT/data/remote-secondmates/ios/data/reply/glued.md" \
  "a pointer with no preceding boundary was fetched after a rejected candidate"
assert_grep 'glued report=data/reply/glued-prefix.mdreport=data/reply/glued.md' "$PARENT/state/ios.status" \
  "a pointer with no preceding boundary was rewritten after a rejected candidate"
pass "a rejected candidate never gives the following text a false leading boundary"
fi

# A `report=` under a remote-secondmates mirror tree is fetched like any other
# structured offer. When this mate genuinely holds it, it is a nested remote
# report worth relaying; when it does not, the fetch fails open and harmlessly.
if [ "${FM_TEST_SUITE_PART:-0}" = 4 ]; then
mkdir -p "$REMOTE/data/remote-secondmates/nested/data/reply"
printf '# nested grandchild report\n' > "$REMOTE/data/remote-secondmates/nested/data/reply/report.md"
mirror_lines 'done [key=nested-remote]: nested report=data/remote-secondmates/nested/data/reply/report.md foreign report=data/remote-secondmates/other/data/reply/report.md'
cmp -s "$REMOTE/data/remote-secondmates/nested/data/reply/report.md" \
  "$PARENT/data/remote-secondmates/ios/data/remote-secondmates/nested/data/reply/report.md" \
  || fail "a nested remote report this mate holds was not relayed"
assert_grep 'nested report=data/remote-secondmates/ios/data/remote-secondmates/nested/data/reply/report.md foreign report=data/remote-secondmates/other/data/reply/report.md' "$PARENT/state/ios.status" \
  "the nested pointer was not rewritten or the undeliverable foreign pointer was changed"
assert_grep 'note: remote document did not transfer for ios: data/remote-secondmates/other/data/reply/report.md - ' <(sed -E 's/ \[at=[0-9]+\]//' "$PARENT/state/ios.status") \
  "an undeliverable foreign pointer left no note"
assert_no_document_decision "an undeliverable foreign pointer raised a document decision"
mirrored_cursor_is_current "an undeliverable foreign pointer prevented the cursor from advancing"
pass "nested remote reports relay while an undeliverable foreign pointer fails open"
fi
# The reported incident, end to end. The mate announces a scout and names in
# prose the path its report WILL be written to, then explains the resulting
# false alarm in two more lines of the same delta. None of that is an offer, so
# nothing is fetched, nothing is noted, and no decision ever opens. The report
# arrives through the ledger publisher's structured offer once it exists.
if [ "${FM_TEST_SUITE_PART:-0}" = 5 ]; then
INCIDENT_DOC=data/reply/voice-scout-report.md
rm -f "$REMOTE/$INCIDENT_DOC"
mirror_lines "reply [corr=3333333333333333]: dispatched the voice scout, report path $INCIDENT_DOC, will relay on completion"
mirror_lines \
  "reply [corr=3333333333333333]: No report to transfer YET - $INCIDENT_DOC is NOT yet written; nothing is lost" \
  "reply [corr=3333333333333333]: same - the report does not exist yet (scout still working, $INCIDENT_DOC not written)"
assert_no_document_decision "a report path mentioned in prose raised a document decision"
assert_no_grep "note: remote document did not transfer for ios: $INCIDENT_DOC" "$PARENT/state/ios.status" \
  "a report path mentioned in prose was treated as an undeliverable offer"
assert_grep "report path $INCIDENT_DOC, will relay" "$PARENT/state/ios.status" \
  "the prose announcement was not mirrored verbatim"
mirrored_cursor_is_current "the prose announcement delta did not advance the cursor"
printf '# voice scout report\n\nfindings\n' > "$REMOTE/$INCIDENT_DOC"
# The exact shape bin/fm-inactive-reconcile.sh publishes for a finished child.
mirror_lines "done [key=child-outcome-voice-scout-done-ab12cd34]: child voice-scout done: report ready mode=scout report=$INCIDENT_DOC"
cmp -s "$REMOTE/$INCIDENT_DOC" "$PARENT/data/remote-secondmates/ios/$INCIDENT_DOC" \
  || fail "the structured ledger offer did not deliver the finished report"
assert_grep "report ready mode=scout report=data/remote-secondmates/ios/$INCIDENT_DOC" "$PARENT/state/ios.status" \
  "the structured ledger offer was not rewritten to its local copy"
assert_no_document_decision "the reported incident left a document decision standing"
pass "the reported incident raises no standing decision and still delivers the report"
fi

# A structured offer the reader cannot deliver fails open with its own reason.
# Offered again twice in one delta, the unchanged note is not repeated.
if [ "${FM_TEST_SUITE_PART:-0}" = 6 ]; then
mirror_lines 'reply [corr=4444444444444444]: dispatched a scout report=data/reply/never-written.md'
assert_grep 'note: remote document did not transfer for ios: data/reply/never-written.md - file is not a non-symlink regular file' <(sed -E 's/ \[at=[0-9]+\]//' "$PARENT/state/ios.status") \
  "an undeliverable structured offer left no note carrying the reader's reason"
status_line_at_epoch "$(grep -E '^note( \[at=[0-9]+\])?: remote document did not transfer for ios: data/reply/never-written\.md' "$PARENT/state/ios.status")" >/dev/null \
  || fail "new remote document note has unknown emission time"
assert_grep 'dispatched a scout report=data/reply/never-written.md' "$PARENT/state/ios.status" \
  "an undeliverable offer's line was not mirrored with its own pointer intact"
assert_no_document_decision "an undeliverable structured offer raised a document decision"
mirrored_cursor_is_current "an undeliverable structured offer held the cursor back"
mirror_lines \
  'reply [corr=4444444444444444]: still writing report=data/reply/never-written.md' \
  'reply [corr=4444444444444444]: same, report=data/reply/never-written.md'
[ "$(sed -E 's/ \[at=[0-9]+\]//' "$PARENT/state/ios.status" | grep -cF 'note: remote document did not transfer for ios: data/reply/never-written.md')" -eq 1 ] \
  || fail "re-offering the same undeliverable document repeated its note"
assert_no_document_decision "re-offering an undeliverable document raised a document decision"
pass "an undeliverable structured offer fails open with one note and never a decision"
fi

# The positive remote-refusal case with a genuinely non-transient cause: the
# reader bounds document size, and that refusal is visible by its own reason.
if [ "${FM_TEST_SUITE_PART:-0}" = 7 ]; then
head -c 300000 /dev/zero | tr '\0' 'x' > "$REMOTE/data/reply/big.md"
mirror_lines 'done [key=big-report]: oversize deliverable report=data/reply/big.md'
assert_grep 'note: remote document did not transfer for ios: data/reply/big.md - file exceeds max-bytes' <(sed -E 's/ \[at=[0-9]+\]//' "$PARENT/state/ios.status") \
  "an oversize document's refusal did not surface with its reason"
assert_absent "$PARENT/data/remote-secondmates/ios/data/reply/big.md" \
  "a refused oversize document was stored locally anyway"
assert_no_document_decision "an oversize document raised a document decision"
mirrored_cursor_is_current "an oversize document held the cursor back"
pass "a remote refusal surfaces its own reason without opening a decision"
fi
case "${FM_TEST_SUITE_PART:-0}" in
  1|2|3|4|5|6|7) exit 0 ;;
  0) echo "ALL TESTS PASSED"; exit 0 ;;
esac
# Seed each independent sequence through the actual relay, including a document
# whose rewritten pointer and a long status line are exercised on recapture.
mirror_lines 'working: initial status for independent continuity and listener coverage report=data/reply/report.md'

# The whole-log recapture re-fetches every document the log offers, one remote
# job at a time, so it needs far more than one await_reply_result budget on a
# loaded runner. Each attempt is a full wait that re-checks ownership of the
# source, so the recapture is bounded by RECAPTURE_WAIT_ATTEMPTS of them.
RECAPTURE_WAIT_ATTEMPTS=3
await_recapture_result() { # <result-path>
  local attempt
  for attempt in $(seq 1 "$RECAPTURE_WAIT_ATTEMPTS"); do
    await_reply_result "$1" && return 0
  done
  return 1
}

if [ "$FM_TEST_SUITE_PART" = 8 ]; then
# A failed extraction pass must leave the delta wholly uncommitted. Once the
# parser works again, the same captured delta applies in full.
printf '# extraction-failure probe\n' > "$REMOTE/data/reply/extractfail.md"
GEN=$((GEN + 1))
stop_reply_listener || fail "the reply listener did not stop before the extraction-failure capture"
printf 'done [key=extraction-failure]: probe report=data/reply/extractfail.md\n' \
  >> "$REMOTE/state/parent-replies.status"
extractfail_cursor_before=$(cat "$PARENT/state/remote-replies/ios.cursor")
cp "$PARENT/state/ios.status" "$TMP_ROOT/ios-status-before-extractfail"
EXTRACT_FAIL_BIN="$TMP_ROOT/extract-fail-bin"
mkdir -p "$EXTRACT_FAIL_BIN"
REAL_AWK=$(command -v awk)
# The stand-in awk refuses only the extraction pass, so every other awk the
# relay depends on keeps working.
{
  cat <<'SH'
#!/usr/bin/env bash
for argument in "$@"; do
  [ "$argument" != mode=extract ] || exit 97
done
SH
  printf 'exec %q "$@"\n' "$REAL_AWK"
} > "$EXTRACT_FAIL_BIN/awk"
chmod +x "$EXTRACT_FAIL_BIN/awk"
PATH="$EXTRACT_FAIL_BIN:$PATH" remote_env "$ROOT/bin/fm-procevent.sh" start "$SID" \
  >/dev/null 2>&1 || true
RESULT_EXTRACTFAIL="$PARENT/state/procevent-inbox/$SID.$GEN.result"
assert_present "$RESULT_EXTRACTFAIL" "the extraction-failure delta was not captured"
assert_absent "$PARENT/state/procevent-inbox/$SID.$GEN.handled" \
  "a capture whose pointer extraction failed was acknowledged anyway"
extractfail_rc=0
PATH="$EXTRACT_FAIL_BIN:$PATH" remote_env "$ADAPTER" handle ios "$GEN" "$RESULT_EXTRACTFAIL" \
  > "$TMP_ROOT/extract-fail.out" 2>&1 || extractfail_rc=$?
[ "$extractfail_rc" -ne 0 ] || fail "the failed extraction pass reported success"
assert_grep 'cannot extract remote document pointers' "$TMP_ROOT/extract-fail.out" \
  "the failed extraction pass did not report its failure"
[ "$(cat "$PARENT/state/remote-replies/ios.cursor")" = "$extractfail_cursor_before" ] \
  || fail "a failed extraction pass advanced the cursor past dropped status content"
cmp -s "$TMP_ROOT/ios-status-before-extractfail" "$PARENT/state/ios.status" \
  || fail "a failed extraction pass appended partial or blank status content"
remote_env "$ADAPTER" handle ios "$GEN" "$RESULT_EXTRACTFAIL" >/dev/null \
  || fail "the delta did not apply once pointer extraction worked again"
assert_grep 'report=data/remote-secondmates/ios/data/reply/extractfail.md' "$PARENT/state/ios.status" \
  "the recovered delta did not mirror its rewritten pointer"
cmp -s "$REMOTE/data/reply/extractfail.md" "$PARENT/data/remote-secondmates/ios/data/reply/extractfail.md" \
  || fail "the recovered delta did not fetch its offered document"
mirrored_cursor_is_current "the recovered extraction-failure delta did not advance the cursor"
pass "a failed pointer extraction never commits a partial delta"

# A mirror write that cannot complete must fail loudly rather than leave blank
# or partial content behind and advance the cursor past status bytes nobody
# ever received. The delta stays uncommitted and applies in full once the
# stream is writable again.
printf '# write-failure probe\n' > "$REMOTE/data/reply/writefail.md"
GEN=$((GEN + 1))
stop_reply_listener || fail "the reply listener did not stop before the unwritable-stream capture"
printf 'done [key=write-failure]: probe report=data/reply/writefail.md\n' \
  >> "$REMOTE/state/parent-replies.status"
writefail_cursor_before=$(cat "$PARENT/state/remote-replies/ios.cursor")
cp "$PARENT/state/ios.status" "$TMP_ROOT/ios-status-before-writefail"
chmod 444 "$PARENT/state/ios.status"
remote_env "$ROOT/bin/fm-procevent.sh" start "$SID" >/dev/null 2>&1 || true
RESULT_WRITEFAIL="$PARENT/state/procevent-inbox/$SID.$GEN.result"
assert_present "$RESULT_WRITEFAIL" "the unwritable-stream delta was not captured"
assert_absent "$PARENT/state/procevent-inbox/$SID.$GEN.handled" \
  "a capture whose mirror write failed was acknowledged anyway"
[ "$(cat "$PARENT/state/remote-replies/ios.cursor")" = "$writefail_cursor_before" ] \
  || fail "a failed mirror write advanced the cursor past dropped status content"
chmod 644 "$PARENT/state/ios.status"
cmp -s "$TMP_ROOT/ios-status-before-writefail" "$PARENT/state/ios.status" \
  || fail "a failed mirror write left partial or blank content on the parent stream"
remote_env "$ADAPTER" handle ios "$GEN" "$RESULT_WRITEFAIL" >/dev/null \
  || fail "the delta did not apply once the parent stream was writable again"
assert_grep 'report=data/remote-secondmates/ios/data/reply/writefail.md' "$PARENT/state/ios.status" \
  "the recovered delta did not mirror its rewritten pointer"
mirrored_cursor_is_current "the recovered delta did not advance the cursor"
pass "a failed mirror write never drops status content or advances the cursor"

echo "ALL TESTS PASSED"
exit 0
fi

if [ "$FM_TEST_SUITE_PART" = 13 ]; then
# A source line remains the replay identity even when document availability
# changes between a successful mirror append and a failed ingestion commit.
REPLAY_LINE='needs-decision [key=replay-decision]: pick report=data/reply/replay.md'
rm -f "$REMOTE/data/reply/replay.md"
GEN=$((GEN + 1))
stop_reply_listener || fail "the reply listener did not stop before the receipt-failure capture"
printf '%s\n' "$REPLAY_LINE" >> "$REMOTE/state/parent-replies.status"
replay_commit_cursor_before=$(cat "$PARENT/state/remote-replies/ios.cursor")
RECEIPT_FAIL_BIN="$TMP_ROOT/receipt-fail-bin"
mkdir -p "$RECEIPT_FAIL_BIN"
REAL_MKTEMP=$(command -v mktemp)
{
  cat <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  */state/remote-replies/.ingested.XXXXXX) exit 73 ;;
esac
SH
  printf 'exec %q "$@"\n' "$REAL_MKTEMP"
} > "$RECEIPT_FAIL_BIN/mktemp"
chmod +x "$RECEIPT_FAIL_BIN/mktemp"
PATH="$RECEIPT_FAIL_BIN:$PATH" remote_env "$ROOT/bin/fm-procevent.sh" start "$SID" \
  >/dev/null 2>&1 || true
RESULT_REPLAY_COMMIT="$PARENT/state/procevent-inbox/$SID.$GEN.result"
assert_present "$RESULT_REPLAY_COMMIT" "the replay-identity delta was not captured"
assert_absent "$PARENT/state/procevent-inbox/$SID.$GEN.handled" \
  "the generation whose ingestion receipt failed was acknowledged"
[ "$(cat "$PARENT/state/remote-replies/ios.cursor")" = "$replay_commit_cursor_before" ] \
  || fail "an ingestion receipt failure advanced the remote reply cursor"
[ "$(grep -cF "$REPLAY_LINE" "$PARENT/state/ios.status")" -eq 1 ] \
  || fail "the pre-rewrite decision line was not mirrored exactly once before commit failure"
printf '# replay decision report\n' > "$REMOTE/data/reply/replay.md"
remote_env "$ADAPTER" handle ios "$GEN" "$RESULT_REPLAY_COMMIT" >/dev/null \
  || fail "the uncommitted generation did not retry after its document arrived"
[ "$(grep -cF "$REPLAY_LINE" "$PARENT/state/ios.status")" -eq 1 ] \
  || fail "retrying after document arrival duplicated the source decision line"
assert_no_grep 'needs-decision [key=replay-decision]: pick report=data/remote-secondmates/ios/data/reply/replay.md' \
  "$PARENT/state/ios.status" "retrying after document arrival appended a rewritten duplicate"
assert_present "$PARENT/data/remote-secondmates/ios/data/reply/replay.md" \
  "the retry did not fetch the document that had since arrived"
printf 'resolved [key=replay-decision]: selection complete\n' >> "$PARENT/state/ios.status"
assert_not_contains "$(status_open_decisions "$PARENT/state/ios.status")" $'replay-decision\t' \
  "the replay decision fixture did not close before cursor-loss recapture"
stop_reply_listener || fail "the reply listener did not stop before the cursor-loss recapture"
rm -f "$PARENT/state/remote-replies/ios.cursor"
GEN=$((GEN + 1))
await_recapture_result "$PARENT/state/procevent-inbox/$SID.$GEN.result" \
  || fail "the replay-identity whole-log recapture was not captured"
assert_present "$PARENT/state/procevent-inbox/$SID.$GEN.handled" \
  "the replay-identity whole-log recapture was not applied"
[ "$(grep -cF "$REPLAY_LINE" "$PARENT/state/ios.status")" -eq 1 ] \
  || fail "cursor-loss recapture duplicated the resolved decision"
assert_no_grep 'needs-decision [key=replay-decision]: pick report=data/remote-secondmates/ios/data/reply/replay.md' \
  "$PARENT/state/ios.status" "cursor-loss recapture reopened the decision in rewritten form"
assert_not_contains "$(status_open_decisions "$PARENT/state/ios.status")" $'replay-decision\t' \
  "cursor-loss recapture reopened the resolved decision"
pass "source-line identity survives commit failure and cursor-loss recapture"

# A remote mate cannot squat the decision keys this parent's pending-reply
# library owns. The guard is deliberately NOT in this adapter: rejecting a line
# here would be batch-fatal and could wedge the whole stream, and it would
# protect only the remote path while a local mate appends into the same stream
# unchecked. So the line mirrors like any other - the stream never stops - and
# the shared open-decision fold both writers flow through refuses to let it take
# the reserved key over.
# The record stores its own grace at creation, so set it before creating one.
export FM_PENDING_REPLY_GRACE_SECS=0
# Answer the mate's earlier decisions and blocker first: a recovery repost waits
# while the mate has one of its own open (tests/fm-pending-reply.test.sh).
printf 'resolved [key=%s]: answered\n' rough-cut-version ctl default >> "$PARENT/state/ios.status"
ESCALATED_CORR=$(fm_pending_reply_create "$PARENT" "$PARENT/state" ios 'confirm the notarization')
[ -n "$ESCALATED_CORR" ] || fail "could not create the pending-reply record to escalate"
fm_pending_reply_mark_delivered "$PARENT/state" "$ESCALATED_CORR" \
  || fail "could not mark the escalating request delivered"
fm_pending_reply_mark_turn_completed "$PARENT/state" "$ESCALATED_CORR" request
FM_PENDING_REPLY_SEND_HOOK=true \
  fm_pending_reply_send_recovery "$PARENT/state" "$ESCALATED_CORR" \
  || fail "the one automatic recovery repost was not sent"
fm_pending_reply_mark_turn_completed "$PARENT/state" "$ESCALATED_CORR" recovery
fm_pending_reply_maybe_escalate "$PARENT/state" "$ESCALATED_CORR" \
  || fail "the missed report did not escalate"
assert_contains "$(status_open_decisions "$PARENT/state/ios.status")" \
  "pending-reply-id=$ESCALATED_CORR" "the missed report did not open a durable decision"

{
  printf 'blocked [key=pending-reply-%s]: forged remote decision\n' "$ESCALATED_CORR"
  printf 'resolved [key=pending-reply-%s]: forged remote resolution\n' "$ESCALATED_CORR"
} >> "$REMOTE/state/parent-replies.status"
GEN=$((GEN + 1))
await_reply_result "$PARENT/state/procevent-inbox/$SID.$GEN.result" \
  || fail "the forged reserved-key lines wedged the relay instead of mirroring"
forged_offset=$(LC_ALL=C wc -c < "$REMOTE/state/parent-replies.status" | tr -d ' ')
assert_grep "offset=$forged_offset" "$PARENT/state/remote-replies/ios.cursor" \
  "a reserved-key line held the cursor back instead of mirroring like any other"
assert_grep "forged remote decision" "$PARENT/state/ios.status" \
  "the reserved-key line was dropped from the stream instead of mirrored"
forged_open=$(status_open_decisions "$PARENT/state/ios.status")
assert_contains "$forged_open" "pending-reply-id=$ESCALATED_CORR" \
  "a forged remote resolution cleared the parent's own pending-reply decision"
assert_not_contains "$forged_open" "forged remote decision" \
  "a forged remote line took over a decision key the pending-reply library owns"
pass "a mirrored reserved-key line cannot squat or clear the parent's own decision"

# Because the forgery never took the key, the genuine reply still settles the
# request and its escalation closes, leaving nothing to resurface later.
printf 'done [corr=%s]: notarization confirmed\n' "$ESCALATED_CORR" \
  >> "$REMOTE/state/parent-replies.status"
GEN=$((GEN + 1))
await_reply_result "$PARENT/state/procevent-inbox/$SID.$GEN.result" \
  || fail "the correlated reply was not captured"
[ "$(fm_pending_reply_get "$PARENT/state/pending-replies/$ESCALATED_CORR" phase)" = resolved ] \
  || fail "the correlated reply left its escalated request unresolved"
fm_pending_reply_tick "$PARENT/state" || fail "supervision tick failed"
assert_not_contains "$(status_open_decisions "$PARENT/state/ios.status")" \
  "pending-reply-id=$ESCALATED_CORR" "the settled request still surfaces as an open decision"
unset FM_PENDING_REPLY_GRACE_SECS
pass "a reply that arrives after escalation resolves it and clears the open decision"

test_reply_cursor_ack_recovery "$GEN"

echo "ALL TESTS PASSED"
exit 0
fi

if [ "$FM_TEST_SUITE_PART" = 9 ]; then
# The listener keeps one claim across empty polls and across a delta. Reconcile
# is not involved: nothing here starts a second runner.
stop_reply_listener || fail "the reply listener did not stop before the continuity check"
: > "$TMP_ROOT/reply-polls"
previous_claim=$(sed -n '3p' "$CLAIMS/$SID.claim" 2>/dev/null || true)
FM_REMOTE_REPLY_WAIT_SECONDS=1 \
FM_REMOTE_REPLY_POLL_LOG="$TMP_ROOT/reply-polls" \
  remote_env "$ROOT/bin/fm-procevent.sh" start "$SID" > "$TMP_ROOT/continuous-listener.out" 2>&1 &
wait_for_new_reply_listener "$previous_claim" || fail "continuous reply listener never claimed the source"
HELD_PID=$(sed -n '2p' "$CLAIMS/$SID.claim")
polls=0
for _ in $(seq 1 1200); do
  polls=$(wc -l < "$TMP_ROOT/reply-polls" | tr -d ' ')
  [ "$polls" -ge 2 ] && break
  sleep 0.25
done
[ "$polls" -ge 2 ] || fail "the reply listener did not poll twice while still owned"
[ "$(reply_owner)" = live ] || fail "the reply listener dropped its claim between empty waits"
[ "$(sed -n '2p' "$CLAIMS/$SID.claim")" = "$HELD_PID" ] \
  || fail "an empty wait replaced the reply listener"
printf 'working [corr=abcdefabcdefabcd]: held across an empty wait\n' \
  >> "$REMOTE/state/parent-replies.status"
for _ in $(seq 1 800); do
  grep -q 'held across an empty wait' "$PARENT/state/ios.status" && break
  sleep 0.1
done
grep -q 'held across an empty wait' "$PARENT/state/ios.status" \
  || fail "a delta appended while the listener was owned was not mirrored"
GEN=$((GEN + 1))
[ "$(sed -n '2p' "$CLAIMS/$SID.claim")" = "$HELD_PID" ] \
  || fail "a delta replaced the reply listener"
polls_after_delta=$(wc -l < "$TMP_ROOT/reply-polls" | tr -d ' ')
for _ in $(seq 1 1200); do
  polls=$(wc -l < "$TMP_ROOT/reply-polls" | tr -d ' ')
  [ "$polls" -gt "$polls_after_delta" ] && break
  fm_procevent_group_alive "$HELD_PID" || break
  sleep 0.25
done
if [ "$polls" -le "$polls_after_delta" ]; then
  cat "$TMP_ROOT/continuous-listener.out" >&2
  fail "the reply listener did not poll again after a delta"
fi
[ "$(reply_owner)" = live ] || fail "the reply listener dropped its claim after a delta"
[ "$(sed -n '2p' "$CLAIMS/$SID.claim")" = "$HELD_PID" ] \
  || fail "the post-delta poll was a new listener"
if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
  printf 'Continuous listener: owner=%s pid=%s polls=%s; mirrored status: ' \
    "$(reply_owner)" "$HELD_PID" "$polls"
  grep -F 'held across an empty wait' "$PARENT/state/ios.status" | tail -1
fi
stop_reply_listener || fail "the continuity listener did not stop"
pass "a remote reply listener stays owned across empty waits and a delta"

# A failed transport is not an empty wait: do not launch a second read under
# the same owner, even when the launch floor is short.
: > "$TMP_ROOT/failed-polls"
FM_REMOTE_REPLY_FAIL_READ=1 FM_REMOTE_REPLY_POLL_LOG="$TMP_ROOT/failed-polls" \
  FM_PROCEVENT_LAUNCH_FLOOR_SECONDS=1 \
  remote_env "$ROOT/bin/fm-procevent.sh" start "$SID" >/dev/null 2>&1 &
failed_reader=$!
wait "$failed_reader" || fail "failed reader did not leave the runner"
sleep 2
[ "$(wc -l < "$TMP_ROOT/failed-polls" | tr -d ' ')" -eq 1 ] \
  || fail "failed reader relaunched within the launch floor"
pass "a failed remote read exits instead of relistening"

# Make local ingestion persistently fail after the delta has been captured.
# Its durable generation must remain the only copy until reconciliation.
mv "$PARENT/state/ios.status" "$TMP_ROOT/ios-status-before-failure"
mkdir "$PARENT/state/ios.status"
printf 'working: cannot ingest yet\n' >> "$REMOTE/state/parent-replies.status"
failed_gen=$((GEN + 1))
# The failed reader above left one unavailable read pending; keep its backoff
# short here (the part 18 case owns the backoff itself).
FM_PROCEVENT_LAUNCH_FLOOR_SECONDS=1 FM_REMOTE_REPLY_WAIT_SECONDS=1 FM_PROCEVENT_UNAVAILABLE_BACKOFF_SECONDS=1 \
  remote_env "$ROOT/bin/fm-procevent.sh" start "$SID" >/dev/null 2>&1 &
failed_ingest=$!
wait "$failed_ingest" || fail "failed ingestion did not leave the runner"
sleep 2
[ -f "$PARENT/state/procevent-inbox/$SID.$failed_gen.result" ] \
  || fail "failed ingestion lost its durable capture"
[ ! -e "$PARENT/state/procevent-inbox/$SID.$((failed_gen + 1)).result" ] \
  || fail "failed ingestion recaptured the same delta"
rmdir "$PARENT/state/ios.status"
mv "$TMP_ROOT/ios-status-before-failure" "$PARENT/state/ios.status"
# The next sections assume the cursor has advanced; apply the one saved result.
remote_env "$ADAPTER" handle ios "$failed_gen" \
  "$PARENT/state/procevent-inbox/$SID.$failed_gen.result" >/dev/null \
  || fail "saved capture could not be retried"
GEN=$failed_gen
pass "persistent ingestion failure leaves exactly one durable capture"
echo "ALL TESTS PASSED"
exit 0
fi

if [ "$FM_TEST_SUITE_PART" = 15 ]; then
# The receiver can still be finishing the seed listener's short read.
# Require the long read that this case is about to interrupt.
wait_for_long_reply_poll() {
  local attempt job command field window phase
  for attempt in $(seq 1 1200); do
    for job in "$TMP_ROOT"/remote-jobs/jobs/job-*; do
      [ -f "$job/argv" ] || continue
      {
        IFS= read -r -d '' command && [ "$command" = fm-remote-delta-read.sh ] &&
          IFS= read -r -d '' field && [ "$field" = state/parent-replies.status ] &&
          IFS= read -r -d '' field && IFS= read -r -d '' field &&
          IFS= read -r -d '' window && [ "$window" = 120 ]
      } 2>/dev/null < "$job/argv" || continue
      fm_remote_job_read_state "$job" phase 2>/dev/null || continue
      [ "$phase" != running ] || return 0
    done
    sleep 0.05
  done
  return 1
}
stop_reply_listener || fail "the seeded listener did not stop before preemption"
rm -f -- "$PARENT/state/remote-replies/ios.caught-up"
FM_REMOTE_REPLY_WAIT_SECONDS=120 remote_env "$ADAPTER" source ios > "$TMP_ROOT/preempted-source.out" 2>&1 &
PREEMPTED_SOURCE=$!
wait_for_long_reply_poll || fail "the reply poll did not begin running before preemption"
remote_env "$ROOT/bin/fm-on.sh" ios fm-remote-file.sh get data/reply/report.md 262144 >/dev/null
set +e
wait "$PREEMPTED_SOURCE"
preempted_rc=$?
set -e
[ "$preempted_rc" -eq 75 ] \
  || fail "a preempted reply poll did not report a closed window: $preempted_rc"
assert_absent "$PARENT/state/remote-replies/ios.caught-up" \
  "a preempted reply poll published a caught-up watermark"
pass "a preempted reply poll reports a closed window without publishing channel freshness"

# The per-cycle liveness probe is a non-preemptible job for the same remote home,
# so the job worker preempts the listener's long-poll on every watcher cycle.
# That must not cost the listener: it keeps its claim and polls again, and the
# watcher's reconcile has nothing to relaunch.
: > "$TMP_ROOT/preempted-polls"
previous_claim=$(sed -n '3p' "$CLAIMS/$SID.claim" 2>/dev/null || true)
FM_REMOTE_REPLY_POLL_LOG="$TMP_ROOT/preempted-polls" FM_PROCEVENT_LAUNCH_FLOOR_SECONDS=1 FM_REMOTE_REPLY_WAIT_SECONDS=120 \
  remote_env "$ROOT/bin/fm-procevent.sh" start "$SID" >/dev/null 2>&1 &
PREEMPTED_RUNNER=$!
wait_for_new_reply_listener "$previous_claim" || fail "the preempted-listener case never claimed the source"
HELD_PID=$(sed -n '2p' "$CLAIMS/$SID.claim")
wait_for_long_reply_poll || fail "the listener's poll did not begin running before preemption"
remote_env "$ROOT/bin/fm-on.sh" ios fm-remote-file.sh get data/reply/report.md 262144 >/dev/null
polls=0
for _ in $(seq 1 1200); do
  polls=$(wc -l < "$TMP_ROOT/preempted-polls" | tr -d ' ')
  [ "$polls" -ge 2 ] && break
  sleep 0.25
done
[ "$polls" -ge 2 ] || fail "the preempted listener did not poll again"
case "$(ps -p "$PREEMPTED_RUNNER" -o stat= 2>/dev/null)" in
  ''|Z*) fail "a preempted poll ended the reply listener" ;;
esac
[ "$(reply_owner)" = live ] || fail "a preempted poll released the listener's claim"
[ "$(sed -n '2p' "$CLAIMS/$SID.claim")" = "$HELD_PID" ] \
  || fail "a preempted poll replaced the reply listener"
reconcile_out=$(remote_env "$ROOT/bin/fm-procevent.sh" reconcile)
assert_contains "$reconcile_out" 'started=0' \
  "reconcile relaunched a listener after a preempted poll"
[ "$(sed -n '2p' "$CLAIMS/$SID.claim")" = "$HELD_PID" ] \
  || fail "reconcile replaced the preempted listener"
stop_reply_listener || fail "the preempted listener did not stop"
wait "$PREEMPTED_RUNNER" 2>/dev/null || true
pass "a preempted reply poll keeps its listener and reconcile launches nothing"

fi

stop_reply_listener || fail "the seeded listener did not stop before the quiet window"
# A quiet window is the one moment this channel can prove it is NOT behind, and
# the parent's pending-reply guard needs that proof: a remote report that exists
# but has not been mirrored yet must never be mistaken for a report the mate
# never wrote. The window opened with the log matching the committed cursor, so
# the published watermark is the window's start.
watermark_before=$(date +%s)
set +e
FM_REMOTE_REPLY_WAIT_SECONDS=1 remote_env "$ADAPTER" source ios >/dev/null 2>&1
quiet_rc=$?
set -e
[ "$quiet_rc" -eq 75 ] || fail "a quiet reply window exited with an unexpected status: $quiet_rc"
watermark_after=$(date +%s)
caught_up=$(FM_STATE_OVERRIDE="$PARENT/state" bash -c '
  . "$1/bin/fm-pending-reply-lib.sh"
  fm_pending_reply_remote_channel_epoch "$2/state" ios
' _ "$ROOT" "$PARENT")
[ -n "$caught_up" ] || fail "a quiet reply window published no caught-up watermark"
[ "$caught_up" -ge "$watermark_before" ] && [ "$caught_up" -le "$watermark_after" ] \
  || fail "the caught-up watermark ($caught_up) is outside the quiet window"
pass "a quiet reply window publishes the caught-up watermark the reply guard reads"

if [ "$FM_TEST_SUITE_PART" = 15 ]; then
  echo "ALL TESTS PASSED"
  exit 0
fi

if [ "$FM_TEST_SUITE_PART" = 10 ]; then
# The observed already-handled replay class: a lost cursor (an update or
# convergence retire) makes the next armed source recapture the WHOLE remote
# log from offset 0. Every line is already mirrored, so the at-most-once
# append adds no bytes, the adapter acknowledges the generation, and the
# self-announcing runner publishes nothing - the replay stays completely
# quiet, observed through the same seen-signature gate the watcher consumes.
FM_STATE_OVERRIDE="$PARENT/state" bash -c '
  . "$1/bin/fm-wake-lib.sh"
  fm_wake_status_mark_current "$2/state" "$2/state/ios.status"
' _ "$ROOT" "$PARENT" || fail "could not prime the seen marker for the replay leg"
cp "$PARENT/state/ios.status" "$TMP_ROOT/ios-status-before-replay"
mv "$PARENT/state/.wake-queue" "$TMP_ROOT/wake-queue-before-replay" 2>/dev/null || true
stop_reply_listener || fail "the reply listener did not stop before the whole-log recapture"
rm -f "$PARENT/state/remote-replies/ios.cursor"
GEN=$((GEN + 1))
await_recapture_result "$PARENT/state/procevent-inbox/$SID.$GEN.result" \
  || fail "the cursor-loss recapture was not captured"
assert_present "$PARENT/state/procevent-inbox/$SID.$GEN.handled" \
  "the whole-log recapture was not acknowledged by the adapter"
# Documents that were undelivered when their lines first mirrored have since
# arrived, so this replay also pins that a line mirrors once whichever pointer
# form it was first written under.
cmp -s "$TMP_ROOT/ios-status-before-replay" "$PARENT/state/ios.status" \
  || fail "the whole-log recapture duplicated already-mirrored lines"
if [ -e "$PARENT/state/.wake-queue" ] && grep -q "procevent remote-reply $SID $GEN" "$PARENT/state/.wake-queue"; then
  fail "an already-mirrored recapture still published a check wake"
fi
FM_STATE_OVERRIDE="$PARENT/state" bash -c '
  . "$1/bin/fm-wake-lib.sh"
  fm_wake_signal_seen_current "$2/state" "$2/state/ios.status"
' _ "$ROOT" "$PARENT" || fail "a byte-identical recapture left unannounced status bytes behind"
replay_offset=$(LC_ALL=C wc -c < "$REMOTE/state/parent-replies.status" | tr -d ' ')
assert_grep "offset=$replay_offset" "$PARENT/state/remote-replies/ios.cursor" \
  "the recapture did not rebuild the lost cursor"
pass "a cursor-loss whole-log recapture is acknowledged quietly with no duplicate wake"

# The adapter re-armed at the committed cursor. Truncation is detected from the
# next blocking source and escalated once; it is never silently treated as a new
# log or re-armed past the break.
stop_reply_listener || fail "the reply listener did not stop before the continuity break"
printf 'failed [corr=fedcba9876543210]: source was replaced\n' > "$REMOTE/state/parent-replies.status"
GEN=$((GEN + 1))
remote_env "$ROOT/bin/fm-procevent.sh" start "$SID" > "$TMP_ROOT/start-two.out" 2>&1 &
RUNNER=$!
wait "$RUNNER" || fail "continuity break was not captured as a structured result"
RESULT_TWELVE=$(find "$PARENT/state/procevent-inbox" -name "$SID.$GEN.result" -print -quit)
[ -n "$RESULT_TWELVE" ] || fail "continuity break produced no durable result"
[ "$(remote_env "$ADAPTER" classify "$RESULT_TWELVE")" = continuity-broken ] \
  || fail "truncated source was not classified as a continuity break"
set +e
remote_env "$ADAPTER" handle ios "$GEN" "$RESULT_TWELVE" > "$TMP_ROOT/handle-nine.out" 2>&1
handle_rc=$?
set -e
[ "$handle_rc" -eq 3 ] || fail "continuity handling returned an unexpected status: $handle_rc"
assert_grep 'blocked [key=remote-reply-continuity-ios]' "$PARENT/state/ios.status" "continuity break did not escalate"
assert_absent "$PARENT/state/procevent/$SID.source" "continuity break was re-armed without an operator rebase"
remote_env "$ADAPTER" ingest ios "$RESULT_TWELVE" >/dev/null 2>&1 || true
[ "$(grep -cF 'blocked [key=remote-reply-continuity-ios]' "$PARENT/state/ios.status")" -eq 1 ] \
  || fail "continuity replay duplicated the escalation"
first_offset=$(sed -n 's/^offset=//p' "$PARENT/state/remote-replies/ios.cursor")
first_hash=$(sed -n 's/^prefix_sha256=//p' "$PARENT/state/remote-replies/ios.cursor" | tr 'A-F' 'a-f')
first_prefix=$(printf '%.12s' "$first_hash")
assert_grep "at offset ${first_offset} prefix ${first_prefix} retirements 0" "$PARENT/state/ios.status" \
  "continuity break did not record the reader position"
assert_no_grep "prefix ${first_hash}" "$PARENT/state/ios.status" \
  "continuity break recorded the full prefix hash"
assert_absent "$PARENT/state/remote-replies/ios.retirements" \
  "a route that has never been retired gained a retirement count"
status_line_at_epoch "$(grep -F 'blocked [key=remote-reply-continuity-ios]' "$PARENT/state/ios.status")" >/dev/null \
  || fail "new continuity escalation has unknown emission time"
if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
  printf '\nNew continuity escalation after ingest retry:\n'
  grep -F 'blocked [key=remote-reply-continuity-ios]' "$PARENT/state/ios.status"
fi
pass "truncation is detected, escalated once, and not silently rebased"

# The break does not advance the cursor, so a later read of the unchanged
# remote log reports the same break. An operator resolve in between must not
# make that repeat look like a new break.
printf '%s\n' 'resolved [key=remote-reply-continuity-ios]: operator accepted the break' \
  >> "$PARENT/state/ios.status"
[ -z "$(status_open_decisions "$PARENT/state/ios.status")" ] \
  || fail "operator resolve left the continuity decision open"
rm -f "$PARENT/state/procevent-inbox/$SID.$GEN.handled"
set +e
remote_env "$ADAPTER" handle ios "$GEN" "$RESULT_TWELVE" > "$TMP_ROOT/handle-resolved.out" 2>&1
handle_rc=$?
set -e
[ "$handle_rc" -eq 3 ] || fail "repeated continuity handling returned an unexpected status: $handle_rc"
remote_env "$ADAPTER" ingest ios "$RESULT_TWELVE" >/dev/null 2>&1 || true
[ "$(grep -cF 'blocked [key=remote-reply-continuity-ios]' "$PARENT/state/ios.status")" -eq 1 ] \
  || fail "a repeated continuity break appended again after the operator resolve"
[ -z "$(status_open_decisions "$PARENT/state/ios.status")" ] \
  || fail "a repeated continuity break reopened the decision the operator resolved"
pass "a repeated continuity break after an operator resolve appends nothing"

rm -f "$PARENT/state/procevent-inbox/$SID.$GEN.handled"
if remote_env "$ADAPTER" retire ios > "$TMP_ROOT/retire-pending.out" 2>&1; then
  fail "remote reply retirement accepted an unhandled captured result"
fi
assert_grep 'unhandled captured result' "$TMP_ROOT/retire-pending.out" \
  "remote reply retirement did not explain its pending-result refusal"
assert_absent "$PARENT/state/procevent/$SID.source" \
  "refused retirement left the reply source running past its pending-result check"
remote_env "$ADAPTER" handle ios "$GEN" "$RESULT_TWELVE" >/dev/null 2>&1 || [ "$?" -eq 3 ] \
  || fail "pending continuity result could not be acknowledged after retirement refusal"
remote_env "$ADAPTER" retire ios >/dev/null
assert_absent "$PARENT/state/remote-replies/ios.cursor" "adapter retirement left its cursor"
recorded_retirements=$(cat "$PARENT/state/remote-replies/ios.retirements" 2>/dev/null || true)
[ "$recorded_retirements" = count=1 ] \
  || fail "adapter retirement did not record its count (got: ${recorded_retirements:-absent})"
assert_absent "$PARENT/state/remote-replies/ios.caught-up" \
  "adapter retirement left a caught-up watermark a later route could inherit"
pass "remote reply retirement quiesces and refuses unhandled captured results"
echo "ALL TESTS PASSED"
exit 0
fi

# Recreate the retired route through the real relay for the later break cases.
stop_reply_listener || fail "the seeded listener did not stop before continuity setup"
: > "$REMOTE/state/parent-replies.status"
GEN=$((GEN + 1))
remote_env "$ROOT/bin/fm-procevent.sh" start "$SID" > "$TMP_ROOT/start-setup.out" 2>&1 \
  || fail "continuity setup was not captured"
RESULT_SETUP="$PARENT/state/procevent-inbox/$SID.$GEN.result"
assert_present "$RESULT_SETUP" "continuity setup produced no durable result"
[ "$(remote_env "$ADAPTER" classify "$RESULT_SETUP")" = continuity-broken ] \
  || fail "continuity setup did not detect the break"
remote_env "$ADAPTER" handle ios "$GEN" "$RESULT_SETUP" >/dev/null 2>&1 || [ "$?" -eq 3 ] \
  || fail "continuity setup was not handled"
printf '%s\n' 'resolved [key=remote-reply-continuity-ios]: operator accepted the break' \
  >> "$PARENT/state/ios.status"
remote_env "$ADAPTER" retire ios >/dev/null || fail "continuity setup could not retire the route"
[ "$(cat "$PARENT/state/remote-replies/ios.retirements")" = count=1 ] \
  || fail "continuity setup did not record retirement"

# Empty the remote log under the committed cursor and handle the break the
# next blocking source reports. Sets RESULT_BREAK.
break_repaired_route() { # <label> [expected-handle-status]
  local label=$1 expected=${2:-3} runner handle_rc
  stop_reply_listener || fail "the reply listener did not stop before the $label continuity break"
  : > "$REMOTE/state/parent-replies.status"
  GEN=$((GEN + 1))
  remote_env "$ROOT/bin/fm-procevent.sh" start "$SID" > "$TMP_ROOT/start-$label-break.out" 2>&1 &
  runner=$!
  wait "$runner" || fail "the $label continuity break was not captured"
  RESULT_BREAK=$(find "$PARENT/state/procevent-inbox" -name "$SID.$GEN.result" -print -quit)
  [ -n "$RESULT_BREAK" ] || fail "the $label continuity break produced no durable result"
  [ "$(remote_env "$ADAPTER" classify "$RESULT_BREAK")" = continuity-broken ] \
    || fail "the $label truncation was not classified as a continuity break"
  set +e
  remote_env "$ADAPTER" handle ios "$GEN" "$RESULT_BREAK" > "$TMP_ROOT/handle-$label-break.out" 2>&1
  handle_rc=$?
  set -e
  [ "$handle_rc" -eq "$expected" ] || fail "the $label continuity break returned an unexpected status: $handle_rc"
}

# Close the open continuity decision, put back the log the cursor was committed
# against with one more line, and let the reader advance over that line. The
# route is not retired, so the cursor moves only because new bytes were read.
resolve_and_extend_route() { # <label> <log-content>
  local label=$1 content=$2 bytes blocked_before
  blocked_before=$(grep -cF 'blocked [key=remote-reply-continuity-ios]' "$PARENT/state/ios.status")
  printf '%s\n' 'resolved [key=remote-reply-continuity-ios]: operator accepted the break' \
    >> "$PARENT/state/ios.status"
  printf '%s' "$content" > "$REMOTE/state/parent-replies.status"
  bytes=$(wc -c < "$REMOTE/state/parent-replies.status" | tr -d ' ')
  remote_env "$ADAPTER" arm ios >/dev/null
  GEN=$((GEN + 1))
  await_reply_result "$PARENT/state/procevent-inbox/$SID.$GEN.result" \
    || fail "the route extended after the $label break was not read"
  assert_grep "offset=$bytes" "$PARENT/state/remote-replies/ios.cursor" \
    "the route extended after the $label break did not advance the cursor"
  [ "$(grep -cF 'blocked [key=remote-reply-continuity-ios]' "$PARENT/state/ios.status")" -eq "$blocked_before" ] \
    || fail "extending the route after the $label break appended a continuity break"
  [ -z "$(status_open_decisions "$PARENT/state/ios.status")" ] \
    || fail "extending the route after the $label break reopened the continuity decision"
}

# The resolved break above stays closed through an unchanged re-read. Repair
# the log, let the reader advance, and truncate again. The later break is at
# another reader position, so its line is new and the decision opens again.
printf 'working: route restored and readable again\n' > "$REMOTE/state/parent-replies.status"
restored_bytes=$(wc -c < "$REMOTE/state/parent-replies.status" | tr -d ' ')
remote_env "$ADAPTER" arm ios >/dev/null
GEN=$((GEN + 1))
await_reply_result "$PARENT/state/procevent-inbox/$SID.$GEN.result" \
  || fail "the repaired route was not read"
assert_grep "offset=$restored_bytes" "$PARENT/state/remote-replies/ios.cursor" \
  "the repaired route did not advance the cursor"
[ "$(grep -cF 'blocked [key=remote-reply-continuity-ios]' "$PARENT/state/ios.status")" -eq 1 ] \
  || fail "repairing the route appended a continuity break"
[ -z "$(status_open_decisions "$PARENT/state/ios.status")" ] \
  || fail "repairing the route reopened the continuity decision"
break_repaired_route "second" 3
RESULT_SECOND=$RESULT_BREAK
[ "$(grep -cF 'blocked [key=remote-reply-continuity-ios]' "$PARENT/state/ios.status")" -eq 2 ] \
  || fail "a later continuity break after repair appended nothing"
second_offset=$(sed -n 's/^offset=//p' "$PARENT/state/remote-replies/ios.cursor")
second_hash=$(sed -n 's/^prefix_sha256=//p' "$PARENT/state/remote-replies/ios.cursor" | tr 'A-F' 'a-f')
second_prefix=$(printf '%.12s' "$second_hash")
assert_grep "at offset ${second_offset} prefix ${second_prefix} retirements 1" "$PARENT/state/ios.status" \
  "a later continuity break after repair did not record its reader position"
assert_contains "$(status_open_decisions "$PARENT/state/ios.status")" \
  $'remote-reply-continuity-ios\t' \
  "a later continuity break after repair did not reopen the decision"
remote_env "$ADAPTER" ingest ios "$RESULT_SECOND" >/dev/null 2>&1 || true
[ "$(grep -cF 'blocked [key=remote-reply-continuity-ios]' "$PARENT/state/ios.status")" -eq 2 ] \
  || fail "a repeated read of the later continuity break appended again"
assert_contains "$(status_open_decisions "$PARENT/state/ios.status")" \
  $'remote-reply-continuity-ios\t' \
  "a repeated read of the later continuity break closed the decision"
pass "a later continuity break after repair and re-advance opens the decision again"

# A line from before the reader position was recorded names the route and the
# reason only. It does not match the new line, so this same break appends once.
awk '
  /blocked \[key=remote-reply-continuity-ios\]/ {
    sub(/ at offset [0-9]+ prefix [0-9a-f]+( retirements [0-9]+)?$/, "")
  }
  { print }
' "$PARENT/state/ios.status" > "$TMP_ROOT/ios-status-old-format"
mv "$TMP_ROOT/ios-status-old-format" "$PARENT/state/ios.status"
printf '%s\n' 'resolved [key=remote-reply-continuity-ios]: operator accepted the break' \
  >> "$PARENT/state/ios.status"
[ -z "$(status_open_decisions "$PARENT/state/ios.status")" ] \
  || fail "operator resolve left the old-format continuity decision open"
set +e
remote_env "$ADAPTER" handle ios "$GEN" "$RESULT_SECOND" > "$TMP_ROOT/handle-old-format.out" 2>&1
handle_rc=$?
set -e
[ "$handle_rc" -eq 3 ] || fail "a continuity break after an old-format line returned an unexpected status: $handle_rc"
[ "$(grep -cF 'blocked [key=remote-reply-continuity-ios]' "$PARENT/state/ios.status")" -eq 3 ] \
  || fail "a continuity break after an old-format line appended nothing"
assert_grep "at offset ${second_offset} prefix ${second_prefix} retirements 1" "$PARENT/state/ios.status" \
  "a continuity break after an old-format line did not record the reader position"
assert_contains "$(status_open_decisions "$PARENT/state/ios.status")" \
  $'remote-reply-continuity-ios\t' \
  "a continuity break after an old-format line did not reopen the decision"
remote_env "$ADAPTER" ingest ios "$RESULT_SECOND" >/dev/null 2>&1 || true
[ "$(grep -cF 'blocked [key=remote-reply-continuity-ios]' "$PARENT/state/ios.status")" -eq 3 ] \
  || fail "a repeated read after the old-format upgrade appended again"
assert_contains "$(status_open_decisions "$PARENT/state/ios.status")" \
  $'remote-reply-continuity-ios\t' \
  "a repeated read after the old-format upgrade closed the decision"
pass "an old-format continuity line does not swallow the next break"

# No retirement this time. The cursor leaves the escalated offset only because
# the reader consumed new bytes, and that alone makes the next break new.
LOG_RESTORED=$'working: route restored and readable again\n'
LOG_EXTENDED=$LOG_RESTORED$'working: route extended without retirement\n'
resolve_and_extend_route "second" "$LOG_EXTENDED"
break_repaired_route "third" 3
[ "$(grep -cF 'blocked [key=remote-reply-continuity-ios]' "$PARENT/state/ios.status")" -eq 4 ] \
  || fail "a later continuity break after the cursor moved without retirement appended nothing"
moved_offset=$(sed -n 's/^offset=//p' "$PARENT/state/remote-replies/ios.cursor")
moved_hash=$(sed -n 's/^prefix_sha256=//p' "$PARENT/state/remote-replies/ios.cursor" | tr 'A-F' 'a-f')
moved_prefix=$(printf '%.12s' "$moved_hash")
assert_grep "at offset ${moved_offset} prefix ${moved_prefix} retirements 1" "$PARENT/state/ios.status" \
  "a later continuity break after the cursor moved did not record its reader position"
assert_contains "$(status_open_decisions "$PARENT/state/ios.status")" \
  $'remote-reply-continuity-ios\t' \
  "a later continuity break after the cursor moved without retirement did not reopen the decision"
pass "a later continuity break after the cursor moves without retirement opens the decision again"

# Retire, put the same bytes back, and break at the same offset. The retirement
# count makes that line new, so the decision opens once. The repeat stays silent.
printf '%s\n' 'resolved [key=remote-reply-continuity-ios]: operator accepted the break' \
  >> "$PARENT/state/ios.status"
[ -z "$(status_open_decisions "$PARENT/state/ios.status")" ] \
  || fail "operator resolve left the extended continuity decision open"
remote_env "$ADAPTER" retire ios >/dev/null
recorded_retirements=$(cat "$PARENT/state/remote-replies/ios.retirements" 2>/dev/null || true)
[ "$recorded_retirements" = count=2 ] \
  || fail "the second retirement did not advance the count (got: ${recorded_retirements:-absent})"
printf '%s' "$LOG_EXTENDED" > "$REMOTE/state/parent-replies.status"
remote_env "$ADAPTER" arm ios >/dev/null
GEN=$((GEN + 1))
await_reply_result "$PARENT/state/procevent-inbox/$SID.$GEN.result" \
  || fail "the restored route was not read"
assert_grep "offset=${moved_offset}" "$PARENT/state/remote-replies/ios.cursor" \
  "restoring the same bytes did not reach the same offset"
restored_hash=$(sed -n 's/^prefix_sha256=//p' "$PARENT/state/remote-replies/ios.cursor" | tr 'A-F' 'a-f')
[ "$restored_hash" = "$moved_hash" ] || fail "restoring the same bytes changed the prefix hash"
[ "$(grep -cF 'blocked [key=remote-reply-continuity-ios]' "$PARENT/state/ios.status")" -eq 4 ] \
  || fail "restoring the same bytes appended a continuity break"
[ -z "$(status_open_decisions "$PARENT/state/ios.status")" ] \
  || fail "restoring the same bytes reopened the continuity decision"
break_repaired_route "retired-same" 3
RESULT_RETIRED=$RESULT_BREAK
[ "$(grep -cF 'blocked [key=remote-reply-continuity-ios]' "$PARENT/state/ios.status")" -eq 5 ] \
  || fail "a continuity break after an identical restore appended nothing"
assert_grep "at offset ${moved_offset} prefix ${moved_prefix} retirements 2" "$PARENT/state/ios.status" \
  "a continuity break after an identical restore did not record the new retirement count"
assert_contains "$(status_open_decisions "$PARENT/state/ios.status")" \
  $'remote-reply-continuity-ios\t' \
  "a continuity break after an identical restore did not reopen the decision"
remote_env "$ADAPTER" ingest ios "$RESULT_RETIRED" >/dev/null 2>&1 || true
[ "$(grep -cF 'blocked [key=remote-reply-continuity-ios]' "$PARENT/state/ios.status")" -eq 5 ] \
  || fail "a repeated read of the break after an identical restore appended again"
assert_contains "$(status_open_decisions "$PARENT/state/ios.status")" \
  $'remote-reply-continuity-ios\t' \
  "a repeated read of the break after an identical restore closed the decision"
pass "a continuity break after retirement and an identical restore opens the decision once"

# A directory cannot be removed by rm without -r, for any user. Retirement must
# fail and leave the count where it was.
count_before=$(cat "$PARENT/state/remote-replies/ios.retirements")
rm -f "$PARENT/state/remote-replies/ios.cursor"
mkdir "$PARENT/state/remote-replies/ios.cursor"
set +e
remote_env "$ADAPTER" retire ios > "$TMP_ROOT/retire-cursor-stuck.out" 2>&1
retire_rc=$?
set -e
[ "$retire_rc" -ne 0 ] || fail "retirement reported success when the cursor could not be removed"
assert_grep 'cannot remove remote reply cursor' "$TMP_ROOT/retire-cursor-stuck.out" \
  "retirement did not report the failed cursor removal"
[ "$(cat "$PARENT/state/remote-replies/ios.retirements")" = "$count_before" ] \
  || fail "a failed cursor removal increased the retirement count"
[ -d "$PARENT/state/remote-replies/ios.cursor" ] \
  || fail "a failed cursor removal removed the cursor"
pass "a failed cursor removal does not increase the retirement count"

# The count write is the step after removal. Stopping there leaves the old count.
rm -rf "$PARENT/state/remote-replies/ios.cursor"
printf 'schema=fm-remote-reply-cursor.v1\noffset=1\nprefix_sha256=%064d\n' 0 \
  > "$PARENT/state/remote-replies/ios.cursor"
RETIRE_COUNT_FAIL_BIN="$TMP_ROOT/retire-count-fail-bin"
mkdir -p "$RETIRE_COUNT_FAIL_BIN"
REAL_MKTEMP=$(command -v mktemp)
{
  cat <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  */.retirements.XXXXXX) exit 73 ;;
esac
SH
  printf 'exec %q "$@"\n' "$REAL_MKTEMP"
} > "$RETIRE_COUNT_FAIL_BIN/mktemp"
chmod +x "$RETIRE_COUNT_FAIL_BIN/mktemp"
set +e
PATH="$RETIRE_COUNT_FAIL_BIN:$PATH" remote_env "$ADAPTER" retire ios \
  > "$TMP_ROOT/retire-count-stopped.out" 2>&1
retire_rc=$?
set -e
[ "$retire_rc" -ne 0 ] || fail "retirement reported success when the count could not be recorded"
assert_grep 'cannot record remote reply retirement' "$TMP_ROOT/retire-count-stopped.out" \
  "retirement did not report the failed count write"
assert_absent "$PARENT/state/remote-replies/ios.cursor" \
  "a retirement that stopped after removal left the cursor"
[ "$(cat "$PARENT/state/remote-replies/ios.retirements")" = "$count_before" ] \
  || fail "a retirement that stopped after removal changed the count"
pass "a retirement that stops after removing the cursor leaves the old count"

echo "ALL TESTS PASSED"
