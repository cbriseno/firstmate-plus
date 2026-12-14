#!/usr/bin/env bash
# shellcheck source=bin/fm-hook-checkout-lib.sh # A conflicted task checkout stands down first.
. "${BASH_SOURCE[0]%/*}/fm-hook-checkout-lib.sh" 2>/dev/null && fm_hook_conflicted_task_checkout && exit 0
# UserPromptSubmit: clear turn state and supply current standing grants.
# --stop-failure: record a failed Claude turn without resetting its grants.
set -u
SCRIPT_DIR=${BASH_SOURCE[0]%/*}
[ "$SCRIPT_DIR" != "${BASH_SOURCE[0]}" ] || SCRIPT_DIR=.
SCRIPT_DIR="$(cd "${SCRIPT_DIR:-/}" && pwd)"
# The resolved script directory already gives us its parent.
FM_ROOT="${FM_ROOT_OVERRIDE:-${SCRIPT_DIR%/*}}"
FM_ROOT=${FM_ROOT:-/}
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"
if fm_primary_scope_matches "$FM_ROOT" "$STATE" && fm_session_lock_owned_by_self "$STATE"; then
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh"
  # shellcheck source=bin/fm-primary-wake-lib.sh
  . "$SCRIPT_DIR/fm-primary-wake-lib.sh"
  if [ "${1:-}" = --stop-failure ]; then
    fm_primary_turn_record failed || :
    exit 0
  fi
  fm_primary_turn_record active || :
  if [ -f "$FM_HOME/config/relay-lite.json" ]; then
    fm_primary_relay_input || :
  fi
  for marker in "$STATE/.captain-hold-turn" "$STATE/.captain-question-block" "$STATE/.captain-decision-block"; do
    if [ -e "$marker" ] || [ -L "$marker" ]; then
      rm -f -- "$STATE/.captain-hold-turn" "$STATE/.captain-question-block" "$STATE/.captain-decision-block"
      break
    fi
  done
  DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
  python3 "$SCRIPT_DIR/fm-standing-grants.py" context "$DATA/standing-grants.json" || :
fi
