#!/usr/bin/env bash
# shellcheck source=bin/fm-hook-checkout-lib.sh # A conflicted task checkout stands down first.
case "${1:-}" in ""|--guard) . "${BASH_SOURCE[0]%/*}/fm-hook-checkout-lib.sh" 2>/dev/null && fm_hook_conflicted_task_checkout && exit 0 ;; esac
# Codex Stop owner for the authenticated local app-server.
# Usage: fm-codex-stop-autoarm.sh [--capable|--guard|--handling]
# Hook modes consume the native Stop JSON on stdin; not a manual arm command.
# --capable and --handling are read-only; neither invokes Codex.
#
# A verified binding is required (docs/configuration.md). The async Stop owns one tracked
# fm-watch-arm child, bounded by a one-hour lease and the existing Perl owner-
# death watchdog. The native hook's two-hour timeout is an outer failure bound.
# The receipt records the claim before sending and readiness after admission.
# A quiet weekly floor retains ordinary pending input. A native receipt can
# still deliver the exempt floor notice by itself.
# If the admission response is missing, bounded reads reconcile the same
# client ID in the queue or receiving turn before Stop reports readiness.
# The connected receiver must correlate
# the client ID, turn and complete typed input before the queue owner can retire
# the attempted entries. For a multipart notice, the atomic parts receipt joins
# each verified contiguous prefix to the same binding and pinned manifest.
# Only the final verified part can retire the row. The next correlated Stop cooperatively
# takes over. Only that turn's positive capacity failure permits two fresh
# recovery instructions, with a durable claim before each dispatch. Neither
# retries nor handoff extend the current callback's one-hour lease. The watcher
# reserves its last minute for delivery/outcome observation. All other terminal
# or unproved outcomes latch foreground and append an existing durable wake.
#
# The singleton and atomic receipt bind thread, session, Stop turn, binding hash,
# lock PID/identity, callback PID/identity and generation. Replay of the current
# queued Stop never resubmits, even after the handling grace expires. A changed binding or dead/replaced session goes
# silent and reaps only its own child. A failed delivery latches foreground for
# this binding; the latch is written before dispatch so an interrupted sender
# cannot automatically retry an ambiguously accepted input.
# Removing the opt-in stops the owner on its next poll. The latch is
# state/.codex-native-fallback; inspect the receipt before explicitly retiring
# that latch as part of an approved retry. No hook/trust store is modified.
# A guard readiness timeout refuses the final without writing that latch:
# delayed async admission may still complete, and no input was dispatched.
# A selected root that owns the lock cannot finish on foreground proof
# alone, including repeated Stop attempts. The legacy guard delegates here too.
# A schema-1 owner can surface the upgrade instruction but cannot present or
# acknowledge durable notices. The qualified launcher leaves that queue intact.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
MODE=${1:-stop}
case "$MODE" in
  -h|--help)
    echo 'Usage: fm-codex-stop-autoarm.sh [--capable|--guard|--handling]'
    exit 0 ;;
  --guard) [ "$#" -eq 1 ] || exit 2; exec "$SCRIPT_DIR/fm-turnend-guard.sh" ;;
  stop|--capable|--native-guard|--handling) [ "$#" -le 1 ] || exit 2 ;;
  *) exit 2 ;;
esac

PAYLOAD=
if [ "$MODE" = stop ]; then
  PAYLOAD=$(cat)
  # The primary's context relay does not depend on native supervision: this
  # asynchronous Stop owner is the tracked hook that runs in the primary's own
  # process tree for as long as a relay takes (fm-primary-relay-auto.sh).
  printf '%s' "$PAYLOAD" | "$SCRIPT_DIR/fm-primary-relay-auto.sh" codex || :
fi
# Default-off native supervision must not create state, inspect processes or
# invoke a CLI.
if [ -z "${FM_CODEX_NATIVE_ENDPOINT:-}" ] && [ ! -f "$CONFIG/codex-native-supervision.json" ]; then
  case "$MODE" in
    --native-guard) exit 2 ;;
    stop) exit 0 ;;
    *) exit 1 ;;
  esac
fi
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-codex-native-lib.sh
. "$SCRIPT_DIR/fm-codex-native-lib.sh"
# shellcheck source=bin/fm-supervision-lib.sh
. "$SCRIPT_DIR/fm-supervision-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-operational-input.sh
. "$SCRIPT_DIR/fm-operational-input.sh"
# shellcheck source=bin/fm-platform-lib.sh
. "$SCRIPT_DIR/fm-platform-lib.sh"
# shellcheck source=bin/fm-quota-axi-lib.sh
. "$SCRIPT_DIR/fm-quota-axi-lib.sh"

LOCK="$STATE/.codex-native.lock"
RECORD="$STATE/.codex-native.json"
FALLBACK="$STATE/.codex-native-fallback"
HANDOFF="$STATE/.codex-native-handoff.json"
ATTEMPT="$STATE/.codex-native-attempt.jsonl"
PARTS="$STATE/.codex-native-parts.json"
PARTS_ATTEMPT="$STATE/.codex-native-parts-attempt.jsonl"
RPC="$SCRIPT_DIR/fm-codex-native-rpc.py"
GRACE=${FM_GUARD_GRACE:-300}
case "$MODE" in --native-guard) PAYLOAD=$(cat) ;; esac
needs_watcher() {
  fm_supervision_poll_needed "$STATE" "$FM_WAKE_QUEUE"
}
NATIVE_REQUIRED=0
legacy_message='Firstmate retained the pending notices for native receipt. Upgrade to Codex CLI 0.172.0 and reopen this primary with bash bin/fm-primary-launch.sh codex. To continue the same thread, pass resume and its session ID. Leave the Firstmate queue in place.'
if [ "$MODE" = --native-guard ]; then
  fm_harness_cache_ancestry
  # A successor can reach Stop while the outgoing primary still owns the
  # queue. Native continuation is an obligation of the lock owner alone.
  fm_session_lock_owned_by_self "$STATE" || exit 0
  fm_quota_floor_quiet "$STATE" && exit 0
  if fm_codex_native_required "$FM_ROOT" "$STATE" "$CONFIG" "$PAYLOAD" && needs_watcher; then
    NATIVE_REQUIRED=1
  fi
fi
block_native_stop() {
  # The release can commit while this hook waits for an async receipt.
  fm_session_lock_owned_by_self "$STATE" || exit 0
  fm_quota_floor_quiet "$STATE" && exit 0
  if ! fm_codex_native_required "$FM_ROOT" "$STATE" "$CONFIG" "$PAYLOAD" || ! needs_watcher; then
    echo 'Native supervision ownership changed during the shared Stop check; retry the current owner.' >&2
    exit 2
  fi
  if [ -z "${FM_CODEX_NATIVE_ENDPOINT:-}" ]; then
    printf '%s\n' "$legacy_message" >&2
  else
    echo 'Codex native handoff is unproved; keep this turn open, continue foreground supervision and progress updates, and repair the bound native owner before finishing. A live foreground checkpoint does not prove native continuation.' >&2
  fi
  exit 2
}
binding() {
  case "$MODE" in
    --native-guard|stop) fm_codex_native_binding "$FM_ROOT" "$FM_HOME" "$STATE" "$CONFIG" "$PAYLOAD" ;;
    *) fm_codex_native_binding "$FM_ROOT" "$FM_HOME" "$STATE" "$CONFIG" ;;
  esac
}
if [ "$MODE" = stop ] && [ -n "${FM_CODEX_NATIVE_ENDPOINT:-}" ] && ! binding; then
  session=$(jq -er 'select(.hook_event_name == "Stop") | .session_id | strings' <<< "$PAYLOAD") || exit 0
  fm_codex_native_attach "$FM_ROOT" "$STATE" "$CONFIG" "$session" || exit 0
fi
if ! binding; then
  case "$MODE" in
    --native-guard)
      [ "$NATIVE_REQUIRED" -eq 0 ] || block_native_stop
      echo 'Native supervision identity changed before its handoff check.' >&2; exit 2 ;;
    stop) exit 0 ;;
    *) exit 1 ;;
  esac
fi
BINDING=$FM_CN_BINDING
rpc_owner=()
if [ -n "$FM_CN_PROOF" ]; then
  rpc_owner=(--home "$FM_ROOT" --owner-pid "$FM_CN_ANCHOR" --socket-owner "$FM_CN_PROOF")
fi
case "$MODE" in
  --capable) [ ! -e "$STATE/.afk" ] && [ "$(cat "$FALLBACK" 2>/dev/null)" != "$BINDING" ]; exit $? ;;
esac

context() {
  if [ -n "$FM_CN_PROOF" ]; then
    local current
    # The authenticated Stop already proved its parent. Check the immutable
    # binding and original process birth while its callback stays alive.
    [ ! -e "$STATE/.afk" ] && [ -S "${FM_CN_REMOTE#unix://}" ] || return 1
    IFS= read -r current < "$STATE/.lock" || return 1
    [ "$current" = "$FM_CN_ANCHOR" ] && [ "$(fm_pid_identity "$current")" = "$FM_CN_ANCHOR_ID" ] \
      && [ "$(fm_custom_check_sha256 "$STATE/.codex-native-binding.json")" = "$BINDING" ] || return 1
    ! fm_supervision_host_enabled "$CONFIG" codex
    return $?
  fi
  binding \
    && [ "$FM_CN_BINDING" = "$BINDING" ] && [ ! -e "$STATE/.afk" ]
}

receipt() { # <phase>; rejects another thread, binding, process or session
  jq -e --arg phase "$1" --arg binding "$BINDING" --arg thread "$FM_CN_THREAD" \
    --arg session "$FM_CN_SESSION" --arg anchor "$FM_CN_ANCHOR" --arg identity "$FM_CN_ANCHOR_ID" '
    .phase == $phase and .binding == $binding and .thread == $thread and .session == $session
    and .anchor == $anchor and .anchor_identity == $identity and (.generation | type) == "string"
  ' "$RECORD" >/dev/null 2>&1
}

queued_fresh() {
  receipt queued || return 1
  callback_alive || return 1
  jq -e --argjson now "$(date +%s)" --argjson grace "$1" \
    '(.at | type) == "number" and .at <= $now and ($now - .at) < $grace' "$RECORD" >/dev/null 2>&1
}

callback_alive() {
  local pid identity
  pid=$(jq -r '.pid' "$RECORD")
  [ "$pid" = "$(cat "$LOCK/pid" 2>/dev/null)" ] || return 1
  fm_pid_alive "$pid" || return 1
  identity=$(fm_pid_identity "$pid") || return 1
  jq -e --arg identity "$identity" --argjson now "$(date +%s)" \
    '.identity == $identity and .deadline > $now' "$RECORD" >/dev/null 2>&1
}

ready() {
  if receipt queued && jq -e --arg turn "$FM_CN_TURN" '.turn == $turn' "$RECORD" >/dev/null 2>&1; then callback_alive; return $?; fi
  receipt watching && callback_alive || return 1
  fm_watcher_healthy "$STATE" "$SCRIPT_DIR/fm-watch.sh" "$GRACE" "$FM_HOME"
}

guard_native_delivery() {
  local client body result
  [ -n "$FM_CN_PROOF" ] || return 1
  receipt queued || receipt delivering || receipt outcome-unproved || receipt handed-off || return 1
  client=$(jq -er '.client_id | strings | select(length > 0)' "$RECORD") || return 1
  [ "$client" != "$guard_seen" ] || return 1
  guard_seen=$client
  body=$(jq -er '.body_sha256 | strings | select(length == 64)' "$RECORD") || return 1
  local args=(--executable "$FM_CN_BIN" --remote "$FM_CN_REMOTE" --thread "$FM_CN_THREAD"
              --client-id "$client" "${rpc_owner[@]}")
  # A native input waiting behind this unrelated turn needs the turn to close.
  # If this is the receiving turn, require its complete typed input instead.
  result=$(fm_run_timed 5 python3 -B "$RPC" queue-status "${args[@]}") || result=
  if jq -e --arg client "$client" '.queue_state == "queued" and .client_id == $client' <<< "$result" >/dev/null; then
    context
    return $?
  fi
  result=$(fm_run_timed 5 python3 -B "$RPC" outcome "${args[@]}" --turn-id "$FM_CN_TURN" --expect-sha256 "$body") || return 1
  jq -e '.body_verified == true and (.status == "inProgress" or .status == "completed")' <<< "$result" >/dev/null && context
}

if [ "$MODE" = --handling ]; then
  context && queued_fresh "$GRACE"
  exit $?
fi

if [ "$MODE" = --native-guard ]; then
  if [ "$NATIVE_REQUIRED" -eq 1 ]; then
    guard_seen=
    guard_native_delivery && exit 0
    if [ "$(cat "$FALLBACK" 2>/dev/null)" != "$BINDING" ]; then
      # Give the concurrently fired async hook time to publish a real watcher.
      guard_deadline=$(($(date +%s) + 10))
      while [ "$(date +%s)" -lt "$guard_deadline" ]; do
        ready && exit 0
        guard_native_delivery && exit 0
        context || break
        sleep 0.1
      done
    fi
    block_native_stop
  fi
  echo 'Native supervision is no longer bound to the current primary.' >&2
  exit 2
fi

context || exit 0
# A correlated Stop may close the last remaining row even when the delivery
# turn resolved the last supervision obligation.
needs_watcher || receipt queued || exit 0
if [ -z "$FM_CN_PROOF" ]; then
  [ "$(cat "$FALLBACK" 2>/dev/null)" != "$BINDING" ] || exit 0
else
  # A fast receiving turn can reach Stop before queue/add's response reached
  # the sender. Give that exact in-flight claim time to publish its client.
  admission_deadline=$(($(date +%s) + 7))
  while receipt delivering && callback_alive && [ "$(date +%s)" -lt "$admission_deadline" ]; do
    context || exit 0
    sleep 0.1
  done
fi
ready && exit 0
umask 077
# A normal Stop of our handling turn transfers ownership before its guard
# deadline. An unrelated/replayed Stop cannot retire an observer. The request
# is scoped to the old generation and its explicitly joined client/turn IDs.
if receipt queued && callback_alive; then
  previous_generation=$(jq -r '.generation' "$RECORD")
  previous_client=$(jq -r '.client_id' "$RECORD")
  previous_turn=$(jq -r '.observed_turn // empty' "$RECORD")
  if [ -z "$previous_turn" ]; then
    previous_turn=$(CODEX_HOME="$FM_CN_HOME" fm_run_timed 6 python3 -B "$RPC" outcome \
      --executable "$FM_CN_BIN" --remote "$FM_CN_REMOTE" --thread "$FM_CN_THREAD" \
      --client-id "$previous_client" "${rpc_owner[@]}" 2>/dev/null | jq -r '.turn_id // empty')
  fi
  if [ "$previous_turn" = "$FM_CN_TURN" ] && context && receipt queued && callback_alive \
    && jq -e --arg generation "$previous_generation" '.generation == $generation' "$RECORD" >/dev/null; then
    jq -n --arg generation "$previous_generation" --arg binding "$BINDING" \
      --arg turn "$previous_turn" --arg client "$previous_client" \
      '{generation:$generation,binding:$binding,turn:$turn,client_id:$client}' > "$HANDOFF.tmp.$$" \
      && mv -f "$HANDOFF.tmp.$$" "$HANDOFF"
    # The old observer may still be finishing its bounded outcome request
    # and cleanup. This asynchronous wait leaves the guard deadline intact.
    takeover_seconds=30
    if [ -n "$FM_CN_PROOF" ]; then
      # Receipt validation and the queue transaction can outlive the
      # synchronous guard. The receiving async Stop remains the successor.
      takeover_seconds=60
    fi
    takeover_deadline=$(($(date +%s) + takeover_seconds))
    while callback_alive && [ "$(date +%s)" -lt "$takeover_deadline" ]; do context || exit 0; sleep 0.1; done
  fi
fi
fm_lock_try_acquire "$LOCK" || exit 0
CHILD=
OUT=
SNAPSHOT=
MESSAGE=
DEADLINE=$(($(date +%s) + 3600))
ATTEMPTS=0
CLIENT_ID=
SUBMISSION=
OBSERVED_TURN=
FAILED_TURN=
BODY_SHA256=
ATTEMPT_SHA256=
PRESENTED_AT=
PART=null
IDENTITY=$(fm_pid_identity "$$") || { fm_lock_release "$LOCK"; exit 1; }
GENERATION="$FM_CN_TURN:$$:$IDENTITY"
owned() {
  context && [ "$(cat "$LOCK/pid" 2>/dev/null)" = "$$" ]
}
publish() {
  local tmp="$RECORD.tmp.$$"
  owned || return 1
  jq -n --arg phase "$1" --arg binding "$BINDING" --arg thread "$FM_CN_THREAD" \
    --arg session "$FM_CN_SESSION" --arg turn "$FM_CN_TURN" --arg anchor "$FM_CN_ANCHOR" \
    --arg anchor_identity "$FM_CN_ANCHOR_ID" --arg identity "$IDENTITY" --arg generation "$GENERATION" \
    --arg client_id "$CLIENT_ID" --arg submission "$SUBMISSION" --arg observed_turn "$OBSERVED_TURN" \
    --arg failed_turn "$FAILED_TURN" --arg body_sha256 "$BODY_SHA256" --arg attempt_sha256 "$ATTEMPT_SHA256" \
    --arg presented_at "$PRESENTED_AT" --argjson part "$PART" \
    --argjson attempts "$ATTEMPTS" --argjson deadline "$DEADLINE" \
    --argjson pid "$$" --argjson at "$(date +%s)" \
    '{phase:$phase,binding:$binding,thread:$thread,session:$session,turn:$turn,anchor:$anchor,
      anchor_identity:$anchor_identity,pid:$pid,identity:$identity,generation:$generation,at:$at,
      client_id:$client_id,submission:$submission,observed_turn:$observed_turn,failed_turn:$failed_turn,
      body_sha256:$body_sha256,attempt_sha256:$attempt_sha256,part:$part,presented_at:($presented_at | tonumber? // null),
      attempts:$attempts,deadline:$deadline}' > "$tmp" \
    && owned && mv -f "$tmp" "$RECORD"
}
# shellcheck disable=SC2329 # EXIT trap owns the tracked child and private files.
cleanup() {
  if [ -n "$CHILD" ]; then
    kill -TERM "$CHILD" 2>/dev/null || true
    wait "$CHILD" 2>/dev/null || true
  fi
  [ -z "$OUT" ] || rm -f "$OUT"
  [ -z "$SNAPSHOT" ] || rm -f "$SNAPSHOT"
  [ -z "$MESSAGE" ] || rm -f "$MESSAGE"
  rm -f "$ATTEMPT.tmp.$$"
  rm -f "$PARTS.tmp.$$" "$PARTS_ATTEMPT.tmp.$$"
  rm -f "$RECORD.tmp.$$" "$HANDOFF.tmp.$$"
  fm_lock_release "$LOCK"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
owned || exit 0
# Recheck after acquisition: a duplicate Stop can race the first publication.
if [ -z "$FM_CN_PROOF" ]; then
  [ "$(cat "$FALLBACK" 2>/dev/null)" != "$BINDING" ] || exit 0
  if receipt queued && jq -e --arg turn "$FM_CN_TURN" '.turn == $turn' "$RECORD" >/dev/null 2>&1; then exit 0; fi
fi
OUT=$(mktemp "$STATE/.codex-native-output.XXXXXX") || exit 1
protocol() { # <queue|queue-status|outcome> [options]; transport dies with this owner
  local rc=0 mode=$1
  shift
  owned || return 1
  # shellcheck disable=SC2030 # This child deliberately receives the callback PID.
  (export FM_EXEC_TIMED_OWNER_PID=$$ CODEX_HOME="$FM_CN_HOME"; fm_exec_timed 6 1 \
    python3 -B "$RPC" "$mode" --executable "$FM_CN_BIN" \
      --remote "$FM_CN_REMOTE" --thread "$FM_CN_THREAD" --client-id "$CLIENT_ID" "${rpc_owner[@]}" "$@") \
    > "$OUT" 2>/dev/null <&0 &
  CHILD=$!
  wait "$CHILD" || rc=$?
  CHILD=
  owned || return 1
  return "$rc"
}
terminal() { # metadata only, through the existing durable escalation path
  owned || return 1
  printf '%s\n' "$BINDING" > "$FALLBACK"
  publish "$1" || return 1
  fm_wake_append check codex-native "Native supervision requires foreground recovery: $1; inspect state/.codex-native.json. No automatic retry of an unproved delivery." >/dev/null
}
publish_admission() {
  publish queued || return 1
  if [ "$KEEP_FALLBACK" -eq 0 ] && [ -n "$FM_CN_PROOF" ] &&
    [ "$(cat "$FALLBACK" 2>/dev/null)" = "$BINDING" ]; then
    owned && rm -f "$FALLBACK" || return 1
  fi
}
handoff_requested() {
  [ -n "$OBSERVED_TURN" ] || return 1
  jq -e --arg generation "$GENERATION" --arg binding "$BINDING" --arg client "$CLIENT_ID" --arg turn "$OBSERVED_TURN" \
    '.generation == $generation and .binding == $binding and .client_id == $client and .turn == $turn' "$HANDOFF" >/dev/null 2>&1
}
verified_input() {
  owned && receipt "$CONFIRM_PHASE" || return 1
  [ "$(fm_custom_check_sha256 "$ATTEMPT")" = "$ATTEMPT_SHA256" ] || return 1
  jq -e --arg generation "$CONFIRM_GENERATION" --arg client "$CLIENT_ID" \
    --arg body "$BODY_SHA256" --arg attempt "$ATTEMPT_SHA256" --argjson part "$PART" '
    .generation == $generation and .client_id == $client
    and .body_sha256 == $body and .attempt_sha256 == $attempt and .part == $part
  ' "$RECORD" >/dev/null && jq -e --arg turn "$OBSERVED_TURN" '
    .turn_id == $turn and .body_verified == true
  ' "$OUT" >/dev/null
}
record_part() {
  local previous='null' next
  if [ -e "$PARTS" ]; then previous=$(cat "$PARTS") || return 1; fi
  next=$(jq -cen --argjson part "$PART" --argjson previous "$previous" --arg binding "$BINDING" \
    --arg attempt "$ATTEMPT_SHA256" --arg client "$CLIENT_ID" --arg turn "$OBSERVED_TURN" '
    select(0 <= $part.start and $part.start < $part.end and $part.end <= $part.total) |
    {binding:$binding,attempt_sha256:$attempt,next_byte:$part.end,total:$part.total,client_id:$client,turn_id:$turn} as $next |
    if $previous == $next then $next
    elif $previous.binding == $binding and $previous.attempt_sha256 == $attempt then
      select($previous.total == $part.total and $previous.next_byte == $part.start) | $next
    else select($part.start == 0) | $next end
  ') || return 1
  printf '%s\n' "$next" > "$PARTS.tmp.$$" && owned && mv -f "$PARTS.tmp.$$" "$PARTS"
}
verify_receipt() { # Invoked with the queue lock held, while this callback owns its generation.
  [ "$1" = main ] && [ "$2" = "$ATTEMPT" ] && [ "$3" = "$ATTEMPT" ] || return 1
  verified_input || return 1
  [ "$PART" = null ] || jq -e --arg binding "$BINDING" --arg attempt "$ATTEMPT_SHA256" \
    --arg client "$CLIENT_ID" --arg turn "$OBSERVED_TURN" --argjson part "$PART" '
    .binding == $binding and .attempt_sha256 == $attempt and .client_id == $client and .turn_id == $turn
    and .next_byte == .total and .total == $part.total and $part.end == $part.total
  ' "$PARTS" >/dev/null
}
confirm_receipt() {
  local CONFIRM_PHASE=$1 CONFIRM_GENERATION=$2 mode=${3:-}
  [ -n "$ATTEMPT_SHA256" ] || return 0
  if [ "$PART" != null ]; then
    verified_input && record_part || return 1
    jq -e '.end == .total' <<< "$PART" >/dev/null || return 0
  fi
  fm_wake_delivery_retire main "$ATTEMPT" "$ATTEMPT" verify_receipt "$PRESENTED_AT" codex-rpc "$mode"
}
recover_receipt() {
  local phase generation status
  phase=$(jq -r '.phase // empty' "$RECORD" 2>/dev/null)
  case "$phase" in
    queued|delivering|outcome-unproved|receipt-unproved|body-unproved|successor-unproved|lease-ended) ;;
    *) [ "$(cat "$FALLBACK" 2>/dev/null)" != "$BINDING" ]; return $? ;;
  esac
  if ! receipt "$phase"; then
    [ "$(cat "$FALLBACK" 2>/dev/null)" != "$BINDING" ]
    return $?
  fi
  generation=$(jq -r '.generation' "$RECORD")
  BODY_SHA256=$(jq -r '.body_sha256 // empty' "$RECORD")
  ATTEMPT_SHA256=$(jq -r '.attempt_sha256 // empty' "$RECORD")
  PART=$(jq -c '.part' "$RECORD")
  CLIENT_ID=$(jq -r '.client_id' "$RECORD")
  [ -n "$BODY_SHA256" ] && protocol outcome --expect-sha256 "$BODY_SHA256" || return 1
  PRESENTED_AT=$(jq -r '.presented_at | numbers' "$RECORD") || PRESENTED_AT=''
  OBSERVED_TURN=$(jq -er '.turn_id | strings' "$OUT") || return 1
  status=$(jq -r '.status' "$OUT")
  if [ "$status" != completed ] && { [ "$status" != inProgress ] || [ "$FM_CN_TURN" != "$OBSERVED_TURN" ]; }; then
    return 1
  fi
  jq -e '.body_verified == true' "$OUT" >/dev/null || return 1
  if [ "${FM_DIAGNOSTICS:-1}" != 0 ] && [ -z "$PRESENTED_AT" ]; then
    PRESENTED_AT=$(date +%s) || PRESENTED_AT=''
  fi
  confirm_receipt "$phase" "$generation"
}
hold_at_floor() {
  # The queue, part cursor and previous receipts stay untouched. No
  # delivery was attempted, so no ambiguous-input latch is needed.
  publish quota-held || exit 1
  exit 0
}
progress=null
if [ -n "$FM_CN_PROOF" ]; then
  if ! recover_receipt; then
    # An orphaned attempt can be reconciled by a later authentic Stop.
    # Its pre-dispatch claim remains pinned to the original client ID.
    owned && printf '%s\n' "$BINDING" > "$FALLBACK"
    exit 1
  fi
  [ "$(cat "$FALLBACK" 2>/dev/null)" != "$BINDING" ] || rm -f "$FALLBACK"
  BODY_SHA256='' ATTEMPT_SHA256='' CLIENT_ID='' OBSERVED_TURN='' PRESENTED_AT='' PART=null
  needs_watcher || exit 0
  if ! declare -F fm_wake_delivery_snapshot >/dev/null || ! declare -F fm_wake_delivery_retire >/dev/null; then
    terminal receipt-api-unavailable
    exit 1
  fi
  SNAPSHOT=$(mktemp "$STATE/.codex-native-snapshot.XXXXXX") || exit 1
  MESSAGE=$(mktemp "$STATE/.codex-native-message.XXXXXX") || exit 1
  if [ -e "$PARTS" ]; then
    progress=$(jq -c --arg binding "$BINDING" '
      if .binding == $binding and .next_byte < .total then . else null end' "$PARTS") || { terminal parts-unproved; exit 1; }
  fi
fi
rc=0
# A verified prefix is continuation of the same wake. The watcher has already
# surfaced that row and can suppress it until another independent event.
# Due rows also skip the arm: fm_wake_stop_delivery_due (bin/fm-wake-lib.sh)
# owns why, and recover_receipt above already stopped at an unconfirmed attempt.
if [ "$progress" = null ] && { [ -z "$FM_CN_PROOF" ] || ! fm_wake_stop_delivery_due; }; then
  publish arming || exit 1
  # Perl is required by the binding, so fm_exec_timed uses its owner-death reap.
  # shellcheck disable=SC2031 # Independent child; explicitly assigns its own owner.
  (export FM_EXEC_TIMED_OWNER_PID=$$; fm_exec_timed 3540 5 "$SCRIPT_DIR/fm-watch-arm.sh") > "$OUT" 2>&1 &
  CHILD=$!
  publish watching || exit 1
  while kill -0 "$CHILD" 2>/dev/null; do
    owned && needs_watcher || exit 0
    [ "$(cat "$FALLBACK" 2>/dev/null)" != "$BINDING" ] || exit 0
    sleep 1
  done
  wait "$CHILD" || rc=$?
  CHILD=
  owned && needs_watcher || exit 0
  [ "$(cat "$FALLBACK" 2>/dev/null)" != "$BINDING" ] || exit 0
  case "$rc" in
    124|137) : ;;
    0) grep -Eq '^(signal:|stale:|check:|heartbeat($|:))' "$OUT" || rc=1 ;;
  esac
fi
message=$legacy_message
fm_wake_quota_mode main codex
if [ "$FM_WAKE_QUOTA_MODE" = notice ] && [ -z "$FM_CN_PROOF" ]; then hold_at_floor; fi
KEEP_FALLBACK=0
if [ "$FM_WAKE_QUOTA_MODE" = all ] && [ "$rc" -ne 0 ] && ! fm_timed_out "$rc"; then
  KEEP_FALLBACK=1
  owned && printf '%s\n' "$BINDING" > "$FALLBACK" || exit 1
fi
while owned; do
  fm_wake_quota_mode main codex
  quota_mode=$FM_WAKE_QUOTA_MODE
  if [ "$quota_mode" = notice ] && [ -z "$FM_CN_PROOF" ]; then hold_at_floor; fi
  [ "$(date +%s)" -lt "$DEADLINE" ] || { terminal lease-ended; exit 1; }
  CLIENT_ID=$(python3 -c 'import uuid; print(uuid.uuid4())') || exit 1
  SUBMISSION=
  OBSERVED_TURN=
  BODY_SHA256=
  ATTEMPT_SHA256=
  PRESENTED_AT=
  PART=null
  send_args=()
  if [ -n "$FM_CN_PROOF" ]; then
    message='Firstmate delivered these watcher notices. Resolve each decision or worker reply by its own key. Native Stop records receipt.'
    fm_wake_delivery_snapshot main "$quota_mode" > "$SNAPSHOT" || { terminal snapshot-unproved; exit 1; }
    if [ "$quota_mode" = notice ] && [ ! -s "$SNAPSHOT" ]; then hold_at_floor; fi
    fm_supervision_poll_needed "$STATE" "$SNAPSHOT" || exit 0
    fm_operational_input_encode watcher "$message" message || exit 1
    batch_progress=$progress
    previous_attempt=$ATTEMPT
    if [ "$progress" != null ]; then
      pinned_hash=$(jq -er '.attempt_sha256' <<< "$progress") || exit 1
      if [ "$(fm_custom_check_sha256 "$ATTEMPT")" != "$pinned_hash" ]; then
        previous_attempt=$PARTS_ATTEMPT
      fi
      if [ "$quota_mode" = notice ]; then
        batch_progress=null
      fi
    fi
    batch=$(printf '%s\n\n' "$message" | python3 -B "$RPC" batch \
      --manifest "$SNAPSHOT" --attempt "$ATTEMPT.tmp.$$" --message-file "$MESSAGE" \
      --previous-attempt "$previous_attempt" --progress "$batch_progress") || { terminal batch-unproved; exit 1; }
    BODY_SHA256=$(jq -r '.body_sha256' <<< "$batch")
    ATTEMPT_SHA256=$(jq -r '.attempt_sha256' <<< "$batch")
    PART=$(jq -c '.part' <<< "$batch")
    if [ "$quota_mode" = all ] && fm_quota_floor_quiet "$STATE"; then hold_at_floor; fi
    if [ -n "$ATTEMPT_SHA256" ]; then
      # An exempt notice or a replacement batch can overwrite the attempt
      # before admission. Preserve any verified prefix until another receipt
      # supersedes it.
      if [ "$progress" != null ] && [ "$previous_attempt" = "$ATTEMPT" ] &&
        [ "$ATTEMPT_SHA256" != "$pinned_hash" ]; then
        cp "$ATTEMPT" "$PARTS_ATTEMPT.tmp.$$" &&
          mv -f "$PARTS_ATTEMPT.tmp.$$" "$PARTS_ATTEMPT" || exit 1
      fi
      mv -f "$ATTEMPT.tmp.$$" "$ATTEMPT" || exit 1
    else
      printf '%s\n' "$message" > "$MESSAGE"
      BODY_SHA256=$(fm_custom_check_sha256 "$MESSAGE") || exit 1
    fi
    send_args=(--expect-sha256 "$BODY_SHA256")
  else
    fm_operational_input_encode watcher "$message" message || exit 1
  fi
  # The generation's singleton plus atomic pre-dispatch receipt is the claim.
  # A dead/interrupted sender retains the latch; no later hook replays it.
  if [ "$quota_mode" = all ] && fm_quota_floor_quiet "$STATE"; then hold_at_floor; fi
  if [ -n "$FM_CN_PROOF" ] && [ "$batch_progress" != null ] &&
    jq -e '.resumed == false' <<< "$batch" >/dev/null; then
    # The verified prefix cannot apply to an unrelated batch.
    owned && rm -f "$PARTS" "$PARTS_ATTEMPT" || exit 1
    progress=null
  fi
  publish delivering || exit 1
  owned && printf '%s\n' "$BINDING" > "$FALLBACK" || exit 1
  admitted=0
  sent=0
  if [ -n "$FM_CN_PROOF" ]; then
    protocol queue < "$MESSAGE" || sent=$?
  else
    protocol queue <<< "$message" || sent=$?
  fi
  if [ "$sent" -eq 0 ] && SUBMISSION=$(jq -er '.submission | strings | select(length > 0)' "$OUT"); then
    publish_admission || exit 1
    admitted=1
  elif [ -z "$FM_CN_PROOF" ]; then
    terminal delivery-unproved
    exit 1
  fi
  missing=0
  unreadable=0
  completed_at=0
  retired=0
  while owned; do
    if [ -z "$FM_CN_PROOF" ] && handoff_requested; then publish handed-off; exit 0; fi
    [ "$(date +%s)" -lt "$DEADLINE" ] || { terminal lease-ended; exit 1; }
    [ -n "$FM_CN_PROOF" ] || needs_watcher || exit 0
    outcome_args=("${send_args[@]}")
    if [ -n "$OBSERVED_TURN" ]; then outcome_args+=(--turn-id "$OBSERVED_TURN"); fi
    if ! protocol outcome "${outcome_args[@]}"; then
      unreadable=$((unreadable + 1))
      if [ -z "$FM_CN_PROOF" ] || [ "$unreadable" -ge 4 ]; then
        terminal outcome-unproved
        exit 1
      fi
      sleep 1
      continue
    fi
    unreadable=0
    next_turn=$(jq -r '.turn_id // empty' "$OUT")
    status=$(jq -r '.status' "$OUT")
    if [ "$admitted" -eq 0 ]; then
      # A lost or rejected response leaves the pre-dispatch claim intact.
      # Reconcile the same client ID before advertising readiness or retrying.
      if [ -n "$next_turn" ]; then
        jq -e '.body_verified == true' "$OUT" >/dev/null || { terminal body-unproved; exit 1; }
        OBSERVED_TURN=$next_turn
      elif ! protocol queue-status || ! jq -e --arg client "$CLIENT_ID" \
        '.queue_state == "queued" and .client_id == $client' "$OUT" >/dev/null; then
        missing=$((missing + 1))
        [ "$missing" -lt 4 ] || { terminal outcome-unproved; exit 1; }
        sleep 1
        continue
      fi
      publish_admission || exit 1
      admitted=1
      missing=0
    fi
    if [ -n "$next_turn" ]; then
      OBSERVED_TURN=$next_turn
      first_observation=0
      if [ "${FM_DIAGNOSTICS:-1}" != 0 ] && [ -n "$ATTEMPT_SHA256" ] && [ -z "$PRESENTED_AT" ] &&
        jq -e '.body_verified == true' "$OUT" >/dev/null; then
        PRESENTED_AT=$(date +%s) || PRESENTED_AT=''
        first_observation=1
      fi
      publish queued || exit 1
      if [ "$first_observation" -eq 1 ] && [ -n "$PRESENTED_AT" ] &&
        [ "$PART" = null ] && [ "$status" = inProgress ]; then
        confirm_receipt queued "$GENERATION" observe || true
      fi
    fi
    if [ -n "$FM_CN_PROOF" ] && { [ "$status" = completed ] || { [ "$status" = inProgress ] && handoff_requested; }; }; then
      jq -e '.body_verified == true' "$OUT" >/dev/null || { terminal body-unproved; exit 1; }
      if [ "$retired" -eq 0 ]; then
        confirm_receipt queued "$GENERATION" || { terminal receipt-unproved; exit 1; }
        retired=1
      fi
      if handoff_requested; then publish handed-off; exit 0; fi
    fi
    case "$status" in
      failed)
        [ "$(jq -r '.error_class' "$OUT")" = capacity ] || { terminal turn-failed; exit 1; }
        if fm_quota_floor_quiet "$STATE"; then hold_at_floor; fi
        [ "$ATTEMPTS" -lt 2 ] || { terminal retry-exhausted; exit 1; }
        [ "$FAILED_TURN" != "$OBSERVED_TURN" ] && [ -n "$OBSERVED_TURN" ] || { terminal correlation-unproved; exit 1; }
        FAILED_TURN=$OBSERVED_TURN
        ATTEMPTS=$((ATTEMPTS + 1))
        owned && printf '%s\n' "$BINDING" > "$FALLBACK" || exit 1
        publish retry-claimed || exit 1
        message="Firstmate recovery after a verified capacity failure. Do not repeat already ACKed actions. $legacy_message"
        break ;;
      interrupted) terminal turn-interrupted; exit 1 ;;
      completed)
        [ "$completed_at" -ne 0 ] || completed_at=$(date +%s)
        [ "$(date +%s)" -lt "$((completed_at + 10))" ] || { terminal successor-unproved; exit 1; } ;;
      inProgress) missing=0 ;;
      unknown)
        missing=$((missing + 1))
        if [ -z "$FM_CN_PROOF" ]; then
          [ "$missing" -lt 4 ] || { terminal correlation-unproved; exit 1; }
        fi ;;
      *) terminal outcome-unproved; exit 1 ;;
    esac
    sleep 1
  done
done
