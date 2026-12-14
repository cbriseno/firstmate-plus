#!/usr/bin/env bash
# Retirement records whose outgoing and successor sessions are both gone are
# removed; a record either live session can still read is kept.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$ROOT/bin/fm-session-lock-lib.sh"

dead_pid() {  # print a pid that no longer runs
  local pid
  sleep 0 & pid=$!
  wait "$pid"
  printf '%s\n' "$pid"
}

test_prune_keeps_only_records_a_live_session_can_read() {
  local dir live dead1 dead2 dead3 dead4
  dir=$(fm_test_tmproot fm-session-lock-retired-prune)
  sleep 300 >/dev/null 2>&1 &
  live=$!
  PRUNE_LIVE=$live
  # Keep the library's exit handler, which removes the case directory.
  trap 'rc=$?; kill "$PRUNE_LIVE" 2>/dev/null; fm_test_exit "$rc"' EXIT
  dead1=$(dead_pid) dead2=$(dead_pid) dead3=$(dead_pid) dead4=$(dead_pid)
  # Both sessions gone, including a shared-runtime record name.
  printf 'linux-starttime=1\n%s\nx\nlinux-starttime=2\n' "$dead2" > "$dir/.lock-retired.$dead1"
  printf 'linux-starttime=1\n%s\nx\nlinux-starttime=2\n' "$dead4" > "$dir/.lock-retired.$dead3.77"
  # Outgoing gone, successor live: the successor still acknowledges through it.
  printf 'linux-starttime=1\n%s\nx\nlinux-starttime=2\n' "$live" > "$dir/.lock-retired.$dead4"
  # Outgoing live: it still has to find its own retirement.
  printf 'linux-starttime=1\n%s\nx\nlinux-starttime=2\n' "$dead1" > "$dir/.lock-retired.$live"
  # An unreadable successor field is kept rather than guessed.
  printf 'linux-starttime=1\nnot-a-pid\n' > "$dir/.lock-retired.$dead2"

  fm_session_lock_retired_prune "$dir"

  [ ! -e "$dir/.lock-retired.$dead1" ] || fail 'a record with both sessions gone was kept'
  [ ! -e "$dir/.lock-retired.$dead3.77" ] || fail 'a shared-runtime record with both sessions gone was kept'
  [ -f "$dir/.lock-retired.$dead4" ] || fail 'a record its live successor reads was removed'
  [ -f "$dir/.lock-retired.$live" ] || fail 'a record its live outgoing session reads was removed'
  [ -f "$dir/.lock-retired.$dead2" ] || fail 'a record with an unreadable successor was removed'
  kill "$live" 2>/dev/null
  wait "$live" 2>/dev/null
  pass 'session lock: retirement records no live session can read are removed'
}

if [ -n "${FM_TEST_ONLY:-}" ]; then
  "$FM_TEST_ONLY"
  exit $?
fi
test_prune_keeps_only_records_a_live_session_can_read
