#!/usr/bin/env bash
# The successor's relay acknowledgement owes only rows still in the queue.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-lock-transfer-ack-lib.sh
. "$ROOT/bin/fm-lock-transfer-ack-lib.sh"

test_retired_pending_rows_are_no_longer_owed() {
  local dir queue
  dir=$(fm_test_tmproot fm-lock-transfer-ack)
  queue="$dir/.wake-queue"
  printf 'linux-starttime=1\n42\n%s/relay-start.x\nlinux-starttime=2\npending 7 9\n' "$dir" > "$dir/.lock-retired.41"
  printf '1\t9\tcheck\tobligation:other\tcheck: other\n1\t12\tcheck\tnew\tcheck: new\n' > "$queue"
  FM_TRANSFER_ACK_FILE="$dir/.lock-retired.41" FM_TRANSFER_ACK_PROOF='pending 7 9'
  fm_transfer_ack_settle "$queue" || fail 'settling a partly retired proof failed'
  [ "$(sed -n 5p "$dir/.lock-retired.41")" = 'pending 9' ] || fail "a retired row stayed owed: $(sed -n 5p "$dir/.lock-retired.41")"
  [ "$(sed -n 2p "$dir/.lock-retired.41")" = 42 ] || fail 'settling rewrote the successor identity'
  printf '1\t12\tcheck\tnew\tcheck: new\n' > "$queue"
  fm_transfer_ack_settle "$queue" || fail 'settling the last retired row failed'
  [ "$(sed -n 5p "$dir/.lock-retired.41")" = acknowledged ] || fail 'a proof with no queued row was not acknowledged'
  FM_TRANSFER_ACK_PROOF='staged|a|b|pending 9|acknowledged'
  printf '%s\n' 'linux-starttime=1' 42 x 'linux-starttime=2' "$FM_TRANSFER_ACK_PROOF" > "$dir/.lock-retired.41"
  fm_transfer_ack_settle "$queue" || fail 'a staged proof failed to settle'
  [ "$(sed -n 5p "$dir/.lock-retired.41")" = "$FM_TRANSFER_ACK_PROOF" ] || fail 'settling replaced a staged acknowledgement'
  FM_TRANSFER_ACK_PROOF='pending 12'
  printf '%s\n' 'linux-starttime=1' 42 x 'linux-starttime=2' "$FM_TRANSFER_ACK_PROOF" > "$dir/.lock-retired.41"
  fm_transfer_ack_settle "$queue" || fail 'a queued pending row failed to settle'
  [ "$(sed -n 5p "$dir/.lock-retired.41")" = 'pending 12' ] || fail 'a queued row stopped being owed'
  rm -f "$queue"
  fm_transfer_ack_settle "$queue" || fail 'an absent queue failed to settle'
  [ "$(sed -n 5p "$dir/.lock-retired.41")" = acknowledged ] || fail 'an absent queue kept its rows owed'
  pass 'a pending relay acknowledgement drops rows that left the queue and keeps queued and staged ones'
}

if [ -n "${FM_TEST_ONLY:-}" ]; then
  "$FM_TEST_ONLY"
  exit $?
fi
test_retired_pending_rows_are_no_longer_owed
