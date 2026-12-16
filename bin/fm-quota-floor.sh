#!/usr/bin/env bash
# fm-quota-floor.sh order [--keep-credits N] | clear | status
# At the Codex weekly floor the home stays quiet: no Codex launch or resume,
# running Codex workers park, and the primary gets only the floor's notice
# (bin/fm-quota-axi-lib.sh fm_quota_floor_quiet). `order` records the captain's
# order to keep working through the current low episode; dispatch, parking,
# resume and wakes then run as above the floor until the quota resets. A later
# low episode is quiet again. `--keep-credits N` spends additional Codex
# credits only down to N: below it, or without a credit reading under an hour
# old, the floor is quiet again. `clear` withdraws the order. Each home keeps
# its own order: run it in every home the captain's order covers.
set -euo pipefail
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
FM_HOME=${FM_HOME:-$(cd "$SCRIPT_DIR/.." && pwd)}
STATE=${FM_STATE_OVERRIDE:-$FM_HOME/state}
# shellcheck source=bin/fm-platform-lib.sh
. "$SCRIPT_DIR/fm-platform-lib.sh"
# shellcheck source=bin/fm-dispatch-wait-lib.sh
. "$SCRIPT_DIR/fm-dispatch-wait-lib.sh"
# shellcheck source=bin/fm-quota-axi-lib.sh
. "$SCRIPT_DIR/fm-quota-axi-lib.sh"

case "${1:-}" in
  order)
    keep=
    if [ "${2:-}" = --keep-credits ]; then
      keep=${3:-}
      [[ "$keep" =~ ^[0-9]{1,12}$ ]] || { echo 'fm-quota-floor: --keep-credits needs a whole number of credits' >&2; exit 2; }
    elif [ -n "${2:-}" ]; then
      sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2
    fi
    # Publish episode and reserve together so readers cannot see an
    # unrestricted order while a reserved order is being written.
    # shellcheck source=bin/fm-wake-lib.sh
    . "$SCRIPT_DIR/fm-wake-lib.sh"
    fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK"
    pending=''
    trap 'if [ -n "$pending" ]; then rm -f -- "$pending"; fi; fm_lock_release "$FM_WAKE_QUEUE_LOCK"' EXIT
    fm_codex_weekly_read "$STATE" && [ "$FM_CODEX_WEEKLY_LAST" = low ] && [ "$FM_CODEX_WEEKLY_EPISODE" != 0 ] || {
      echo 'fm-quota-floor: no Codex weekly floor episode to order work through' >&2
      exit 1
    }
    episode=$FM_CODEX_WEEKLY_EPISODE
    pending=$(mktemp "$STATE/.quota-floor-order.XXXXXX")
    { printf '%s\n' "$episode"; [ -z "$keep" ] || printf 'keep_credits=%s\n' "$keep"; } > "$pending"
    _fm_atomic_replace "$pending" "$STATE/.quota-floor-order"
    fm_quota_floor_rearm_locked "$STATE"
    echo "ordered: work continues through Codex weekly floor episode $episode${keep:+ while more than $keep credits remain}" ;;
  clear)
    rm -f -- "$STATE/.quota-floor-order"
    echo 'cleared: the Codex weekly floor keeps this home quiet again' ;;
  status)
    if fm_quota_floor_quiet "$STATE"; then
      echo "quiet: Codex weekly balance $FM_CODEX_WEEKLY_BALANCE% (episode $FM_CODEX_WEEKLY_EPISODE)"
    elif fm_codex_weekly_read "$STATE" && [ "$FM_CODEX_WEEKLY_LAST" = low ] && fm_quota_floor_ordered "$STATE"; then
      echo "ordered: work continues through Codex weekly floor episode $FM_CODEX_WEEKLY_EPISODE"
    else
      echo 'open: the Codex weekly floor does not hold this home'
    fi ;;
  *) sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2 ;;
esac
