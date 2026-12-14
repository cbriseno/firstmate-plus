#!/usr/bin/env bash
# Record an independently actionable step for the owning primary.
# Usage: FM_HOME=<home> bash bin/fm-primary-action.sh open <task> <key> <description> [--require-check]
#        FM_HOME=<home> bash bin/fm-primary-action.sh resolve <task> <key> [--evidence <verified result>]
#        FM_HOME=<home> bash bin/fm-primary-action.sh assign <task> <key> worker|captain <destination-task>
#        FM_HOME=<home> bash bin/fm-primary-action.sh reconcile < batch.tsv
#        FM_HOME=<home> bash bin/fm-primary-action.sh decide <task> <admitted-key> order|impediment <text>
#        FM_HOME=<home> bash bin/fm-primary-action.sh pending
#        FM_HOME=<home> bash bin/fm-primary-action.sh outcomes <task>
#        FM_HOME=<home> bash bin/fm-primary-action.sh deliver-outcome <task> <action> <origin> <outcome-key> <delivery-key> <instruction>
#        FM_HOME=<home> bash bin/fm-primary-action.sh defer-paused <task> <key> <remaining-work>
# An action stays open across progress and wake acknowledgements until resolved.
# --require-check matches the saved description and resumes a failed check
# before reporting success. A published check remains proof after resolution.
# pending prints the owner, first deadline (epoch seconds) and open actions
# without presenting or claiming wakes.
# defer-paused lets the owning primary save a continuation held by the task
# pause. The same check becomes presentable when the task's pause clears.
# Batch input is
# task TAB key TAB resolve TAB evidence or task TAB key TAB worker|captain TAB
# destination-task. Successful lines are durable even if another line fails.
# Worker rows share one durable message per destination. Ordered operations
# on the same key are kept separate. Each key keeps its own durable receipt.
# Captain assignments refer to an already-open native captain call.
# Complete either assignment with resolve --evidence after verifying its result.
# A worker's resolve of an assigned action returns its evidence to the owning
# primary as the open action; only the primary completes the assignment.
# Outcomes lists delegated evidence retained for the accountable primary.
# When an open action needs a worker instruction, deliver-outcome attaches
# that evidence to the same message without closing the primary's action.
# Origin is a local child id or MATE:CHILD. Retry with the same delivery key
# and instruction. Use a fresh delivery key for a material correction.
set -eu
if [ "${1:-}" = --help ]; then
  sed -n '2,/^set -eu/{/^set -eu/d;s/^# *//p;}' "$0"
  exit 0
fi
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
: "${FM_HOME:?FM_HOME is required}"
STATE=${FM_STATE_OVERRIDE:-$FM_HOME/state}
if [ "${1:-}" = pending ] && [ ! -d "$STATE" ]; then exit 0; fi
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"

list_pending() {
  local root="$STATE/primary-actions" dir action task key description availability publication marker opened deadline interval
  [ -d "$root" ] && [ ! -L "$root" ] || return 0
  # shellcheck source=/dev/null # The obligations library has its own lint root.
  . "$SCRIPT_DIR/fm-obligation-lib.sh"
  interval=$(fm_obligation_interval "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}") || return 1
  for dir in "$root"/*; do
    [ -d "$dir" ] && [ ! -L "$dir" ] || continue
    task=${dir##*/}
    case "$task" in .*|*[!A-Za-z0-9._-]*) continue ;; esac
    availability=eligible
    for action in "$dir"/*; do
      [ -f "$action" ] && [ ! -L "$action" ] || continue
      key=${action##*/}
      case "$key" in .*|*[!A-Za-z0-9._-]*) continue ;; esac
      if ! fm_primary_action_description "$action" description; then
        [ -f "$action" ] || continue
        description='description unavailable'
      fi
      marker="$STATE/.obligation-action-${#task}-$task-$key"
      opened=''; deadline=''
      if [ -f "$marker" ]; then
        { IFS= read -r opened; IFS= read -r; IFS= read -r; IFS= read -r deadline; } < "$marker" || :
      fi
      if ! [[ $deadline =~ ^[0-9]{1,12}$ ]]; then
        [[ $opened =~ ^[0-9]{1,12}$ ]] || opened=$(fm_path_mtime "$action") || continue
        deadline=$((opened + interval))
      fi
      availability=eligible
      if fm_primary_action_held "$task"; then availability=held; fi
      publication=$availability
      [ ! -f "$dir/.orphan-$key" ] || publication=orphan
      [ ! -f "$dir/.check-pending-$key" ] || publication='publication pending'
      printf '%s\ttask=%s\tkey=%s\towner=primary\t%s\tdeadline=%s\n' "$publication" "$task" "$key" "$description" "$deadline"
    done
  done
}

if [ "${1:-}" = pending ]; then
  [ "$#" -eq 1 ] || exit 2
  list_pending
  exit
fi
action_paths() {
  folder="$STATE/primary-actions/$task"
  file="$folder/$key"
  pending="$folder/.check-pending-$key"
  published="$folder/.check-published-$key"
  orphan="$folder/.orphan-$key"
  receipt="$folder/.settled-$key"
  protected="$folder/.live-$key"
  closure_notice="$folder/.closure-notice-$key"
  assignment_receipt="$folder/.assignment-$key"
  worker_intent="$folder/.worker-assignment-$key"
  decision="$folder/.decision-$key"
  impediment="$folder/.impediment-$key"
  claim="$STATE/.lock.acquire"
  lock="$STATE/.primary-action-$task-$key.lock"
}

record_description() {
  local target=$1 tmp
  tmp=$(mktemp "$folder/.action.XXXXXX") || return 1
  if ! printf '%s\n' "$description" > "$tmp" || ! _fm_atomic_replace "$tmp" "$target"; then
    rm -f -- "$tmp"
    return 1
  fi
}

require_description() {
  local saved
  saved=$(cat "$1") || return 1
  if [ "$saved" != "$description" ]; then
    echo "action $task/$key already has a different description" >&2
    return 2
  fi
}

close_action() {
  rm -f -- "$file" "$pending" "$orphan" "$worker_intent" "$protected" "$closure_notice" "$STATE/.obligation-action-${#task}-$task-$key"
}

action_assignment_pending() {
  local state
  [ -f "$receipt" ] && IFS=$'\t' read -r _ state _ < "$receipt" &&
    [[ "$state" == assigned-* ]]
}

settle_action() { # <disposition> <evidence> [complete assignment]
  local settled_at completing=0
  if [ "$1" = resolved ] && action_assignment_pending; then
    [ "${3:-}" = complete ] || { echo 'complete the assignment with resolve --evidence' >&2; return 1; }
    description=$(cat "$receipt") || return 1
    record_description "$assignment_receipt" || return 1
    completing=1
  fi
  if [ -f "$file" ] || [ "$completing" = 1 ]; then
    fm_epoch_seconds_to settled_at || return 1
    description="$settled_at"$'\t'"$1"$'\t'"$2"
    record_description "$receipt" || return 1
    close_action || return 1
  fi
  [ ! -f "$receipt" ] || printf '%s\t%s\t%s\n' "$task" "$key" "$(cat "$receipt")"
}

valid_action_key() { [[ "$1" =~ ^[A-Za-z0-9_-][A-Za-z0-9._-]*$ ]]; }

list_outcomes() { # <task>
  local record root="$STATE/primary-actions/$1/.delegated-outcomes" route child key
  [ -d "$root" ] && [ ! -L "$root" ] || return 0
  for record in "$root"/*/child-outcome-*; do
    [ -f "$record" ] && [ ! -L "$record" ] && [ ! -L "${record%/*}" ] || continue
    key=${record##*/}
    child=${key#child-outcome-}; child=${child%-*}; child=${child%-*}
    route=${record%/*}; route=${route##*/}
    [ "$route" != - ] || route=''
    fm_delegated_outcome_body "$record" "${route:+$route:}$child" "$key" || return 1
  done
}

deliver_outcome() { # <origin> <outcome key> <delivery key> <instruction>; holds the action lock
  local origin=$1 outcome=$2 delivery_key=$3 instruction=$4 result identity lineage saved_hash hash body
  local delivery_dir intent result_receipt inbox_record='' rc=0 current
  [ -z "${FM_TASK_ID:-}" ] && [ "${FM_AUTODISPATCH:-0}" != 1 ] || return 1
  valid_action_key "$delivery_key" || return 2
  case "$instruction" in *[![:space:]]*) ;; *) return 2 ;; esac
  # shellcheck source=bin/fm-lease-lib.sh
  . "$SCRIPT_DIR/fm-lease-lib.sh"
  fm_lease_forbid_branch 'deliver a primary disposition' || return 1
  # shellcheck source=bin/fm-task-inbox-lib.sh
  . "$SCRIPT_DIR/fm-task-inbox-lib.sh"
  result=$(fm_delegated_outcome_path "$STATE" "$task" "$origin" "$outcome") || return 2
  hash=$(printf '%s\n' "$origin" "$outcome" "$instruction" |
    python3 -c 'import hashlib, sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())') || return 1
  delivery_dir="$folder/.outcome-deliveries/$key/$delivery_key"
  intent="$delivery_dir/intent"
  result_receipt="$delivery_dir/receipt"
  if [ -f "$intent" ]; then
    {
      IFS= read -r saved_hash && IFS= read -r lineage && body=$(cat)
    } < "$intent" || return 1
    if [ "$saved_hash" != "$hash" ]; then
      printf 'delivery %s/%s/%s already identifies another instruction\n' "$task" "$key" "$delivery_key" >&2
      return 2
    fi
    if [ -f "$result_receipt" ]; then
      cat "$result_receipt"
      return
    fi
    inbox_record=$(fm_task_inbox_find_message "$STATE" "$task" "$body") || rc=$?
    [ "$rc" -le 1 ] || return 1
  else
    [ -f "$file" ] && [ -f "$result" ] || { echo 'open action or delegated result is unavailable' >&2; return 1; }
    IFS= read -r lineage < "$result" || return 1
    body=$(fm_delegated_outcome_body "$result" "$origin" "$outcome") || return 1
    body="[action=$key] [delivery=$delivery_key] $instruction"$'\n\n'"$body"
  fi
  if [ -z "$inbox_record" ]; then
    [ -f "$file" ] || return 1
    identity=$(fm_delegated_outcome_owner "$STATE/$task.meta" "$task") || return 1
    if [ "${identity#* }" != "$lineage" ]; then
      printf 'delegated result %s belongs to another incarnation of %s\n' "$outcome" "$task" >&2
      return 1
    fi
    if [ ! -f "$intent" ]; then
      (umask 077; mkdir -p -- "$delivery_dir") || return 1
      fm_delegated_outcome_store "$intent" "$hash" "$lineage" "$body" || return 1
    fi
    rc=0
    printf '%s' "$body" | FM_SEND_INBOX_STDIN=1 FM_SEND_IDEMPOTENT=1 \
      FM_SEND_EXPECTED_SPAWN_GEN="${identity%% *}" bash "$SCRIPT_DIR/fm-send.sh" "$task" >/dev/null || rc=$?
    # A failed doorbell can follow a successful deposit. The inbox and its
    # handled directory own the acknowledgement, including after a resume.
    if ! current=$(fm_task_inbox_find_message "$STATE" "$task" "$body"); then
      [ "$rc" -ne 0 ] || rc=1
      return "$rc"
    fi
    inbox_record=$current
  fi
  fm_delegated_outcome_store "$result_receipt" "$task.inbox/${inbox_record##*/}" || return 1
  cat "$result_receipt"
}

# The step stays the primary's: a worker that closed it would leave nothing
# for the primary to act on, as when a ready tip went unintegrated for hours.
return_assignment_result() { # <evidence>; caller holds the action lock
  description=$(printf 'Worker %s reported a result for this assignment; verify it, finish the step and resolve with --evidence: %s' \
    "$FM_TASK_ID" "$1" | python3 -c '
import sys
text = sys.stdin.buffer.read().translate(bytes.maketrans(b"\n\r\t", b"   "))
sys.stdout.buffer.write(text[:300].decode("utf-8", "ignore").encode("utf-8"))
')
  record_description "$file" || return 1
  fm_wake_append check "primary-action:$task:$key" "check: action for the primary: $task ($key): $description" || return 1
  printf 'returned %s/%s to the owning primary to verify and complete\n' "$task" "$key"
}

prepare_worker_assignment() { # <target> <generation> <can-send>; caller holds the action lock
  local target=$1 generation=$2 can_send=$3 prefix text legacy_text token intent_target intent_gen found temp status
  assignment_line=''
  if [ -f "$receipt" ]; then
    # Receipt publication can succeed immediately before an interrupted close.
    [ ! -f "$file" ] || close_action || return 1
    printf '%s\t%s\t%s\n' "$task" "$key" "$(cat "$receipt")"
    return 0
  fi
  [ -f "$file" ] || return 0
  fm_primary_action_description "$file" text || return 1
  prefix="[action=$key] $task/$key: "
  text="$text. Acceptance: record a verified result for $task/$key."
  if [ -f "$worker_intent" ]; then
    IFS=$'\t' read -r intent_target intent_gen token < "$worker_intent" || return 1
    [[ "$intent_target" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ && -n "$intent_gen" && "$token" =~ ^[A-Za-z0-9]{12}$ ]] || return 1
    status=0
    found=$(fm_task_inbox_find_line_prefix "$STATE" "$intent_target" "${prefix}[assignment-receipt=$token] ") || status=$?
    if [ "$status" -eq 0 ]; then
      settle_action assigned-worker "$intent_target.inbox/${found##*/}"
      return
    fi
    [ "$status" -eq 1 ] || return 1
    if [ "$target" != "$intent_target" ] || [ "$generation" != "$intent_gen" ]; then
      rm -f -- "$worker_intent" || return 1
      printf 'assignment for %s/%s changed recipient or generation before delivery; retry the assignment\n' "$task" "$key" >&2
      return 1
    fi
  else
    # Recover a single-action send interrupted before this version was installed.
    LC_ALL=C IFS= read -r legacy_text < "$file" || [ -n "$legacy_text" ] || return 1
    status=0
    found=$(fm_task_inbox_find_message "$STATE" "$target" \
      "$prefix$legacy_text. Acceptance: record a verified result for $task/$key.") || status=$?
    if [ "$status" -eq 0 ]; then
      [ -f "$found" ] || found="$STATE/$target.inbox/handled/${found##*/}"
      if [ ! "$file" -nt "$found" ]; then
        settle_action assigned-worker "$target.inbox/${found##*/}"
        return
      fi
      # A record that moved during the age comparison is uncertain until retry.
      [ -f "$found" ] || return 1
    fi
    [ "$status" -le 1 ] || return 1
    [ "$can_send" = 1 ] || return 1
    temp=$(mktemp "$folder/.worker-assignment.XXXXXXXXXXXX") || return 1
    token=${temp##*.}
    if ! { printf '%s\t%s\t%s\n' "$target" "$generation" "$token" > "$temp" && _fm_atomic_replace "$temp" "$worker_intent"; }; then
      rm -f -- "$temp"
      return 1
    fi
  fi
  [ "$can_send" = 1 ] || return 1
  assignment_line="${prefix}[assignment-receipt=$token] $text"
}

assign_worker_batch() ( # <target> <task TAB key rows>
  local target=$1 rows=$2 group_lock generation can_send=0 task key held seen=$'\n'
  local assignment_line message='Primary action assignments. Each line carries its own acceptance.'
  local ready='' delivery result=0
  local -a locks=()
  [ -z "${FM_TASK_ID:-}" ] && [ "${FM_AUTODISPATCH:-0}" != 1 ] || return 1
  # shellcheck source=/dev/null # Canonical lint roots.
  . "$SCRIPT_DIR/fm-lease-lib.sh"
  # shellcheck source=/dev/null
  . "$SCRIPT_DIR/fm-task-inbox-lib.sh"
  fm_lease_forbid_branch 'assign a primary action' || return 1
  # Serialize multi-action lock acquisition across groups, including groups
  # that share an action with a different recipient.
  group_lock="$STATE/.primary-action-worker-batch.lock"
  fm_lock_acquire_wait "$group_lock" || return 1
  trap 'for held in ${locks[@]+"${locks[@]}"}; do fm_lock_release "$held"; done; fm_lock_release "$group_lock"' EXIT
  generation=$(fm_meta_get "$STATE/$target.meta" spawn_gen) || generation=''
  generation=${generation:--}
  if [ -f "$STATE/$target.meta" ] && [ ! -e "$STATE/$target.parked" ] && ! fm_task_notice_paused "$target" reminder; then
    can_send=1
  fi
  while IFS=$'\t' read -r task key; do
    [ -n "$task" ] || continue
    action_paths
    if [[ "$seen" != *$'\n'"$lock"$'\n'* ]]; then
      fm_lock_acquire_wait "$lock" || return 1
      locks+=("$lock")
      seen+="$lock"$'\n'
    fi
    if ! prepare_worker_assignment "$target" "$generation" "$can_send"; then
      printf 'could not assign %s/%s to %s\n' "$task" "$key" "$target" >&2
      result=1
      continue
    fi
    [ -n "$assignment_line" ] || continue
    message+=$'\n'"$assignment_line"
    ready+="$task"$'\t'"$key"$'\n'
  done <<< "$rows"
  [ -n "$ready" ] || return "$result"
  delivery=$(FM_SEND_INBOX_STDIN=1 FM_SEND_IDEMPOTENT=1 FM_SEND_EXPECTED_SPAWN_GEN="$generation" \
    FM_SEND_DEFER_PARKED_STATUS=1 bash "$SCRIPT_DIR/fm-send.sh" "$target" <<< "$message") || return 1
  delivery=$(awk -v target="$target" '$1 == "sent" && $2 == target && $3 ~ /^[0-9]+\.msg$/ {print $3; exit}' <<< "$delivery")
  [ -n "$delivery" ] || { echo "missing durable assignment receipt for $target" >&2; return 1; }
  while IFS=$'\t' read -r task key; do
    [ -n "$task" ] || continue
    action_paths
    settle_action assigned-worker "$target.inbox/$delivery" || result=1
  done <<< "$ready"
  return "$result"
)

reconcile_workers() { # <destination TAB task TAB key rows>
  local ordered target task key previous='' rows='' result=0
  [ -n "$1" ] || return 0
  ordered=$(LC_ALL=C sort -u <<< "$1") || return 1
  while IFS=$'\t' read -r target task key; do
    [ -n "$target" ] || continue
    if [ -n "$previous" ] && [ "$previous" != "$target" ]; then
      assign_worker_batch "$previous" "$rows" || result=1
      rows=''
    fi
    rows+="$task"$'\t'"$key"$'\n'
    previous=$target
  done <<< "$ordered"
  assign_worker_batch "$previous" "$rows" || result=1
  return "$result"
}

admitted_order_ready() {  # <candidate> <generation>; 1 changed, 2 unverified
  local candidate=$1 generation=$2 meta="$STATE/$task.meta" current line dependency plan eligible
  # shellcheck source=/dev/null # fm-backend.sh is a canonical lint root.
  . "$SCRIPT_DIR/fm-backend.sh"
  # shellcheck source=bin/fm-classify-lib.sh
  . "$SCRIPT_DIR/fm-classify-lib.sh"
  fm_task_notice_paused "$task" && return 1
  [ ! -e "$STATE/$task.parked" ] && [ ! -L "$STATE/$task.parked" ] || return 1
  [ ! -L "$meta" ] || return 2
  [ -f "$meta" ] || return 1
  current=$(fm_meta_get "$meta" spawn_gen) || return 2
  [[ "$current" =~ ^[a-zA-Z0-9_.-]+$ ]] || return 2
  [ "$current" = "$generation" ] || return 1
  line=$(status_declared_wait_line "$STATE/$task.status")
  status_is_paused "$line" || return 1
  dependency=$(status_wait_task_id "$line") || return 1
  plan=$(bash "$SCRIPT_DIR/fm-tasks-axi.sh" work continuations \
    --admitted-lane "$task" "$dependency" --admitted-candidate "$candidate") || return 2
  eligible=$(jq -r --arg task "$task" --arg candidate "$candidate" '
    if (.admitted_lane_candidates | type) != "array" then error("missing candidate projection")
    else any(.admitted_lane_candidates[]; .lane == $task and .id == $candidate) end
  ' <<< "$plan") || return 2
  [ "$eligible" = true ]
}

admitted_order_recorded() (  # <exact text>; 1 absent, 2 unverified
  local text=$1 inbox record handled sample
  # shellcheck source=/dev/null # fm-task-inbox-lib.sh is a canonical lint root.
  . "$SCRIPT_DIR/fm-task-inbox-lib.sh"
  inbox=$(fm_task_inbox_dir "$STATE" "$task")
  [ ! -L "$inbox" ] && [ ! -L "$inbox/handled" ] || exit 2
  [ -e "$inbox" ] || exit 1
  [ -d "$inbox" ] && fm_task_inbox_lock_acquire "$inbox/.seq.lock" || exit 2
  sample=''
  trap 'if [ -n "$sample" ]; then rm -f -- "$sample"; fi; fm_lock_release "$inbox/.seq.lock"' EXIT
  sample=$(mktemp "$inbox/.order-read.XXXXXX") || exit 2
  shopt -s nullglob
  for record in "$inbox/"*.msg "$inbox/handled/"*.msg; do
    handled="$inbox/handled/${record##*/}"
    [ ! -L "$record" ] && [ ! -L "$handled" ] || exit 2
    # The worker acknowledges by moving the file without taking .seq.lock.
    if ! fm_task_inbox_body "$record" > "$sample"; then
      fm_task_inbox_body "$handled" > "$sample" || exit 2
    fi
    if printf '%s' "$text" | cmp -s - "$sample"; then exit 0; fi
  done
  exit 1
)

recover_admitted_order() {  # <approved text> <requested outcome>
  local recorded=0 ready=0
  admitted_order_recorded "[action=$key] $1" || recorded=$?
  case "$recorded:$2" in
    0:order) return 0 ;;
    0:impediment) echo 'the saved order was already delivered; reconcile that order' >&2; return 2 ;;
    1:*) ;;
    *) echo 'could not establish whether the saved order reached the inbox' >&2; return 1 ;;
  esac
  admitted_order_ready "$candidate" "$generation" || ready=$?
  case "$ready:$2" in
    0:order) send_order=1 ;;
    1:impediment) decision_target=$impediment ;;
    0:impediment) echo 'the saved order is still eligible; retry the exact decision' >&2; return 2 ;;
    1:order) echo 'the saved order is no longer eligible; record the impediment' >&2; return 1 ;;
    *) echo 'could not verify current eligibility for the saved order' >&2; return 1 ;;
  esac
}

if [ "${1:-}" = reconcile ] && [ "$#" -eq 1 ]; then
  result=0 workers='' worker_keys=$'\n'
  while IFS=$'\t' read -r task key disposition argument; do
    if [ "$disposition" = worker ]; then
      if ! valid_action_key "$task" || ! valid_action_key "$key" || [[ "$key" =~ ^admitted-[0-9]+-[0-9]+$ ]] ||
        ! [[ "$argument" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]]; then
        printf 'invalid worker assignment for %s/%s\n' "$task" "$key" >&2
        result=1
        continue
      fi
      row="$argument"$'\t'"$task"$'\t'"$key"$'\n'
      [[ $'\n'"$workers" == *$'\n'"$row"* ]] && continue
      if [[ "$worker_keys" == *$'\n'"$task/$key"$'\n'* ]]; then
        reconcile_workers "$workers" || result=1
        workers=''
        worker_keys=$'\n'
      fi
      workers+="$row"
      worker_keys+="$task/$key"$'\n'
      continue
    fi
    if [[ "$worker_keys" == *$'\n'"$task/$key"$'\n'* ]]; then
      reconcile_workers "$workers" || result=1
      workers=''
      worker_keys=$'\n'
    fi
    case "$disposition" in
      resolve) bash "$0" resolve "$task" "$key" --evidence "$argument" || result=1 ;;
      captain) bash "$0" assign "$task" "$key" captain "$argument" || result=1 ;;
      *) printf 'invalid disposition for %s/%s\n' "$task" "$key" >&2; result=1 ;;
    esac
  done
  reconcile_workers "$workers" || result=1
  exit "$result"
fi

case "${1:-}" in
  outcomes|deliver-outcome)
    # shellcheck source=bin/fm-delegated-outcome-lib.sh
    . "$SCRIPT_DIR/fm-delegated-outcome-lib.sh"
    if [ "$1" = outcomes ]; then
      [ "$#" -eq 2 ] && valid_action_key "$2" || exit 2
      list_outcomes "$2"
      exit
    fi
    [ "$#" -eq 7 ] || exit 2
    ;;
esac
[ "$#" -ge 3 ] || { echo 'usage: fm-primary-action.sh --help' >&2; exit 2; }
operation=$1 task=$2 key=$3
if ! valid_action_key "$task" || ! valid_action_key "$key"; then
  echo 'invalid task or key' >&2
  exit 2
fi
if [ "$operation" = assign ] && [ "${4:-}" = worker ]; then
  [ "$#" -eq 5 ] && [[ "$5" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ && ! "$key" =~ ^admitted-[0-9]+-[0-9]+$ ]] || exit 2
  assign_worker_batch "$5" "$task"$'\t'"$key"
  exit
fi
if [ "$operation" = defer-paused ]; then
  [ "$#" -eq 4 ] && [ -z "${FM_TASK_ID:-}" ] && [ "${FM_AUTODISPATCH:-0}" != 1 ] || exit 2
  case "$4" in *[![:space:]]*) ;; *) exit 2 ;; esac
  # shellcheck source=bin/fm-lease-lib.sh
  . "$SCRIPT_DIR/fm-lease-lib.sh"
  fm_lease_forbid_branch "defer a primary continuation"
fi
action_paths
mkdir -p "$folder"
fm_lock_acquire_wait "$lock" || exit 1
wake_locked=0
claim_locked=0
trap 'if [ "$wake_locked" -eq 1 ]; then fm_lock_release "$FM_WAKE_QUEUE_LOCK"; fi
if [ "$claim_locked" -eq 1 ]; then fm_lock_release "$claim"; fi
fm_lock_release "$lock"' EXIT

if [ "$operation" = defer-paused ]; then
  # shellcheck source=bin/fm-session-lock-lib.sh
  . "$SCRIPT_DIR/fm-session-lock-lib.sh"
  fm_lock_acquire_wait_max "$claim" 5 || exit 1
  claim_locked=1
  fm_session_lock_owned_by_self "$STATE" || exit 1
  # A retry may finish an intent recorded before the pause cleared. Read the
  # pending side first because the drain can promote it to published.
  if [ ! -f "$pending" ] && [ ! -f "$published" ] && ! fm_task_notice_paused "$task"; then
    echo "task $task has no active pause to retain this continuation" >&2
    exit 1
  fi
  set -- open "$task" "$key" "Blocked by task pause. Owner: primary. Trigger: task pause clears. $4" --require-check
  operation=open
fi

case "$operation" in
  deliver-outcome) deliver_outcome "$4" "$5" "$6" "$7" ;;
  open)
    strict=${5:-}
    if { [ "$#" -ne 4 ] && { [ "$#" -ne 5 ] || [ "$strict" != --require-check ]; }; } || [ -z "$4" ]; then
      echo 'open requires a description and optionally --require-check' >&2
      exit 2
    fi
    action_assignment_pending && exit 0
    description=$(printf '%s' "$4" | python3 -c '
import sys
text = sys.stdin.buffer.read().translate(bytes.maketrans(b"\n\r\t", b"   "))
sys.stdout.buffer.write(text[:300].decode("utf-8", "ignore").encode("utf-8"))
')
    # Mark new actions before publication so archival cannot retire live work.
    : > "$protected"
    wake_key="primary-action:$task:$key"
    reason="check: action for the primary: $task ($key): $description"
    if [ -z "$strict" ]; then
      [ ! -f "$file" ] || exit 0
      rm -f -- "$receipt" "$assignment_receipt" "$worker_intent"
      record_description "$file"
      fm_wake_append check "$wake_key" "$reason"
      exit
    fi
    if [ "$description" != "$4" ]; then
      echo 'a checked action requires a single UTF-8 line of at most 300 bytes' >&2
      exit 2
    fi
    fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || exit 1
    wake_locked=1
    if [ -f "$published" ]; then
      require_description "$published"
      exit
    fi
    if [ -f "$file" ]; then require_description "$file"; fi
    if [ -f "$pending" ]; then
      require_description "$pending"
    else
      [ -f "$file" ] || rm -f -- "$receipt" "$assignment_receipt" "$worker_intent"
      # Record the identity before making the action visible. The same file
      # becomes the publication proof once its check reaches the queue.
      record_description "$pending"
    fi
    if [ ! -f "$file" ]; then record_description "$file"; fi
    if ! fm_wake_queued_carries_locked check "$wake_key" "$reason"; then
      fm_wake_append_locked check "$wake_key" "$reason"
    fi
    fm_wake_commit_primary_action_check_locked "$wake_key" "$reason"
    [ -f "$published" ]
    ;;
  resolve)
    [ "$#" -eq 3 ] || { [ "$#" -eq 5 ] && [ "$4" = --evidence ] && [ -n "$5" ]; } || exit 2
    if [[ "$key" =~ ^admitted-[0-9]+-[0-9]+$ ]]; then
      echo 'record an order or impediment with fm-primary-action.sh decide' >&2
      exit 2
    fi
    if [ -n "${FM_TASK_ID:-}" ] && action_assignment_pending; then
      return_assignment_result "$(printf '%s' "${5:-no evidence given}" | tr '\n\r\t' '   ')"
      exit
    fi
    if [ -f "$pending" ] || [ -f "$published" ]; then
      fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || exit 1
      wake_locked=1
    fi
    # Resolution can race with the producer's status write. The proof belongs
    # to the delivery, so closing the action does not erase it.
    evidence=$(printf '%s' "${5:-resolved by the calling owner}" | tr '\n\r\t' '   ')
    if [ "$#" -eq 5 ]; then settle_action resolved "$evidence" complete; else settle_action resolved "$evidence" >/dev/null; fi ;;
  assign)
    [ "$#" -eq 5 ] && [ "$4" = captain ] && [[ "$5" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]] || exit 2
    [ -z "${FM_TASK_ID:-}" ] && [ "${FM_AUTODISPATCH:-0}" != 1 ] || exit 1
    # shellcheck source=bin/fm-lease-lib.sh
    . "$SCRIPT_DIR/fm-lease-lib.sh"
    fm_lease_forbid_branch "assign a primary action"
    [[ ! "$key" =~ ^admitted-[0-9]+-[0-9]+$ ]] || exit 2
    if [ -f "$file" ]; then
      bash "$SCRIPT_DIR/fm-captain-hold.sh" open "$5" --distinguish-absent >/dev/null
    fi
    settle_action assigned-captain "$5" ;;
  orphan)
    [ "$#" -eq 3 ] && [ -f "$file" ] && [ ! -f "$orphan" ] || exit 0
    fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || exit 1
    wake_locked=1
    wake_key="primary-action-orphan:$task:$key"
    reason="check: orphaned primary action $task/$key has no task in the backlog. Adopt it or retire it with evidence."
    if ! fm_wake_queued_carries_locked check "$wake_key" "$reason"; then
      fm_wake_append_locked check "$wake_key" "$reason"
    fi
    description=$reason
    record_description "$orphan" ;;
  decide)
    [ "$#" -eq 5 ] && [[ "$key" =~ ^admitted-[0-9]+-[0-9]+$ ]] || exit 2
    case "$4" in order|impediment) ;; *) exit 2 ;; esac
    case "$5" in *[![:space:]]*) ;; *) exit 2 ;; esac
    [ -f "$published" ] || exit 1
    [ -z "${FM_TASK_ID:-}" ] && [ "${FM_AUTODISPATCH:-0}" != 1 ] || exit 1
    # shellcheck source=bin/fm-lease-lib.sh
    . "$SCRIPT_DIR/fm-lease-lib.sh"
    fm_lease_forbid_branch "decide an admitted continuation"
    # shellcheck source=bin/fm-session-lock-lib.sh
    . "$SCRIPT_DIR/fm-session-lock-lib.sh"
    IFS=' ' read -r proposed bound _ < "$published"
    candidate=${proposed#candidate=}
    generation=${bound#gen=}
    [[ "$proposed" == candidate=* && "$bound" == gen=* ]] &&
      [[ "$candidate" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ && "$generation" =~ ^[a-zA-Z0-9_.-]+$ ]] || exit 1
    message=$(printf '%s' "$5")
    description="$4"$'\n'"$message"
    decision_target=$decision
    send_order=0
    if [ -f "$impediment" ]; then
      require_description "$impediment"
      decision_target=$impediment
    elif [ -f "$decision" ]; then
      {
        IFS= read -r saved_outcome
        saved_message=$(cat)
      } < "$decision"
      if [ "$4" != impediment ] || [ "$saved_outcome" != order ] || [ ! -f "$file" ]; then
        require_description "$decision"
      fi
      if [ "$saved_outcome" = order ] && [ -f "$file" ]; then
        recover_admitted_order "$saved_message" "$4"
      fi
    else
      [ -f "$file" ] || exit 1
      if [ "$4" = order ]; then
        if ! admitted_order_ready "$candidate" "$generation"; then
          echo 'could not verify eligibility for the proposed continuation; review its scope or record the impediment' >&2
          exit 1
        fi
        send_order=1
      fi
    fi
    # Record the primary's choice under the same claim that protects handoff.
    # The native send can then complete or retry the exact recorded body.
    fm_lock_acquire_wait_max "$claim" 5 || exit 1
    claim_locked=1
    fm_session_lock_owned_by_self "$STATE" || exit 1
    if [ ! -f "$decision_target" ]; then record_description "$decision_target"; fi
    fm_lock_release "$claim"
    claim_locked=0
    [ -f "$file" ] || exit 0
    if [ "$send_order" -eq 1 ]; then
      FM_SEND_IDEMPOTENT=1 FM_SEND_DEFER_PARKED_STATUS=1 FM_SEND_EXPECTED_SPAWN_GEN="$generation" \
        FM_SEND_DEPENDENCY_ORIGIN='' FM_SEND_DEPENDENCY_STATUS='' \
        bash "$SCRIPT_DIR/fm-send.sh" "$task" "[action=$key] $message"
    fi
    fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || exit 1
    wake_locked=1
    settle_action "$4" "$message" ;;
  *) exit 2 ;;
esac
