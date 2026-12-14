#!/usr/bin/env bash
# Native queue transport for fm-claude-stop-autoarm.sh. The Claude helper
# validates transcript provenance and bytes, and fm-wake-lib.sh owns retirement.
# The Stop hook provides PAYLOAD, STATE, NATIVE_SESSION, and MY_GEN.

SESSION_LOCK="$STATE/.lock.acquire"
DELIVERY_RECORD="$STATE/.claude-autoarm-delivery"
RECEIPT_HELPER="$SCRIPT_DIR/fm-claude-wake-ack.py"

claude_delivery_locks() {
  # This order matches session-lock replacement. The queue transition then
  # takes its own lock with the recipient and generation pinned.
  fm_lock_try_acquire "$SESSION_LOCK" || return 1
  session_held=1
  fm_lock_acquire_wait_max "$OWNER_LOCK" 1 || return 1
  epoch_held=1
}

claude_delivery_unlock() {
  if [ "$epoch_held" = 1 ]; then fm_lock_release "$OWNER_LOCK"; epoch_held=0; fi
  if [ "$session_held" = 1 ]; then fm_lock_release "$SESSION_LOCK"; session_held=0; fi
}

claude_delivery_session_owned() {
  local recorded anchor
  [ -n "$NATIVE_SESSION" ] &&
    fm_session_lock_owned_by_self "$STATE" &&
    [ ! -e "$STATE/.afk" ] || return 1
  if recorded=$(fm_session_lock_recorded_session_id "$STATE"); then
    [ "$recorded" = "$NATIVE_SESSION" ]
  else
    # An older running primary may still have just the PID record. Require
    # the exact ancestry-verified anchor until SessionStart adds the sidecar.
    anchor=$(fm_session_lock_anchor_pid) || return 1
    [ -n "$anchor" ] && [ "$anchor" = "$(cat "$STATE/.lock" 2>/dev/null)" ]
  fi
}

claude_delivery_verified() {
  # Called by the queue transition with the session and epoch locks held.
  # The attempt names its own session and generation; the ledger only has to
  # show that generation was claimed, since later Stops advance it before the
  # rewake body reaches the transcript.
  claude_delivery_session_owned &&
    fm_autoarm_ledger_read "$STATE" &&
    [ "$FM_AUTOARM_GEN" -ge "$RECEIPT_GENERATION" ] 2>/dev/null &&
    [ "$(head -n 1 "$DELIVERY_RECORD")" = "$RECEIPT_HEADER" ]
}

claude_reconcile_delivery() (
  [ -s "$DELIVERY_RECORD" ] &&
    declare -F fm_wake_delivery_retire >/dev/null &&
    claude_delivery_session_owned || return 1
  IFS= read -r RECEIPT_HEADER < "$DELIVERY_RECORD" || return 1
  # Only an unconfirmed attempt carries a token; a receipt has nothing to do.
  RECEIPT_GENERATION=$(jq -r --arg session "$NATIVE_SESSION" 'select(type == "object"
    and (.token | type) == "string" and .session == $session) | .generation | strings' \
    <<< "$RECEIPT_HEADER" 2>/dev/null) || return 1
  case "$RECEIPT_GENERATION" in ''|*[!0-9]*) return 1 ;; esac
  local scratch presented session_held=0 epoch_held=0
  scratch=$(mktemp -d "$STATE/.claude-autoarm-receive.XXXXXX") || return 1
  trap 'claude_delivery_unlock; rm -rf -- "$scratch"' EXIT
  python3 -B "$RECEIPT_HELPER" confirm "$NATIVE_SESSION" "$RECEIPT_GENERATION" \
    "$DELIVERY_RECORD" "$scratch/confirmed" --receipt "$scratch/receipt" <<< "$PAYLOAD" || return 1
  presented=$(head -n 1 "$scratch/receipt" | jq -r '.presented_at // empty' 2>/dev/null) || presented=''
  claude_delivery_locks || return 1
  claude_delivery_verified || return 1
  if [ -s "$scratch/confirmed" ]; then
    fm_wake_delivery_retire main "$scratch/confirmed" "$scratch/confirmed" claude_delivery_verified \
      "$presented" claude-transcript || return 1
  fi
  mv -f -- "$scratch/receipt" "$DELIVERY_RECORD"
)

# No attempt of this session awaits its transcript proof. An unconfirmed
# attempt carries a token; an unreadable record counts as unconfirmed.
claude_delivery_settled() {
  local header
  [ -s "$DELIVERY_RECORD" ] || return 0
  IFS= read -r header < "$DELIVERY_RECORD" || return 1
  jq -e --arg session "$NATIVE_SESSION" 'type == "object"
    and ((.token | type) != "string" or .session != $session)' <<< "$header" >/dev/null 2>&1
}

# The receipt for a partial body grants exactly its next part. It remains
# bound to the original delivery generation even if another Stop is already
# waiting on the watcher. The session and epoch locks serialize replacement
# of that receipt without changing ownership of the watcher.
claude_emit_delivery() (  # [continue-part]
  local scratch session_held=0 epoch_held=0 generation=${MY_GEN:-} RECEIPT_HEADER='' RECEIPT_GENERATION
  if [ "${1:-}" = continue-part ]; then
    [ -s "$DELIVERY_RECORD" ] && IFS= read -r RECEIPT_HEADER < "$DELIVERY_RECORD" || return 1
    RECEIPT_GENERATION=$(jq -er --arg session "$NATIVE_SESSION" '
      select(.session == $session and (has("token") | not) and (.progress | type) == "object"
        and (.event | type) == "string" and .progress.event == .event) | .generation | strings
    ' <<< "$RECEIPT_HEADER") || return 1
    case "$RECEIPT_GENERATION" in ''|*[!0-9]*) return 1 ;; esac
    generation=$RECEIPT_GENERATION
  else
    # Reconcile a body that arrived after this Stop began.
    claude_reconcile_delivery >/dev/null 2>&1 || :
    [ ! -s "$DELIVERY_RECORD" ] || IFS= read -r RECEIPT_HEADER < "$DELIVERY_RECORD" || return 1
  fi
  declare -F fm_wake_delivery_snapshot >/dev/null && claude_delivery_session_owned || return 1
  scratch=$(mktemp -d "$STATE/.claude-autoarm-send.XXXXXX") || return 1
  trap 'claude_delivery_unlock; rm -rf -- "$scratch"' EXIT
  fm_wake_delivery_snapshot main > "$scratch/manifest" || return 1
  [ -s "$scratch/manifest" ] || return 2
  python3 -B "$RECEIPT_HELPER" prepare "$NATIVE_SESSION" "$generation" "$scratch/attempt" \
    "$scratch/manifest" --previous "$DELIVERY_RECORD" <<< "$PAYLOAD" > "$scratch/message" || return 1
  if [ "${1:-}" = continue-part ]; then
    # prepare normally starts over after a cursor, row or eligibility change.
    # A continuation cannot issue a different notice or restart the first part.
    head -n 1 "$scratch/attempt" | jq -e --argjson prior "$RECEIPT_HEADER" '
      .progress == $prior.progress and .part[0] == $prior.progress.offset and .part[0] > 0
    ' >/dev/null || return 1
  fi
  claude_delivery_locks || return 1
  if [ "${1:-}" = continue-part ]; then
    claude_delivery_verified || return 1
  else
    # The subshell has its own PID. Verify the parent hook's claim and
    # refuse to overwrite a newer attempt from a racing Stop.
    claude_delivery_session_owned && fm_autoarm_ledger_read "$STATE" &&
      [ "$FM_AUTOARM_GEN" = "$MY_GEN" ] && [ "$FM_AUTOARM_OWNER" = "$$" ] &&
      [ "$FM_AUTOARM_OUTCOME" = arming ] &&
      [ "$(head -n 1 "$DELIVERY_RECORD" 2>/dev/null)" = "$RECEIPT_HEADER" ] || return 1
  fi
  mv -f -- "$scratch/attempt" "$DELIVERY_RECORD" || return 1
  claude_delivery_unlock
  cat "$scratch/message"
)
