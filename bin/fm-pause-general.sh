#!/usr/bin/env bash
# fm-pause-general.sh on [reason] [--also TASK ... | --except [TASK ...] | --remove TASK ...] | off | status
# The primary starts the pause in every registered home in parallel. It records
# the pause before parking covered workers with their existing progress. It waits for their processes to stop and
# reports an incomplete pause if that cannot be verified within five minutes.
# Repeating on retries the same pause. --also and its alias --except add tasks
# to existing exemptions. An empty --except keeps them. --remove revokes only
# the named exemptions. Repeat the same flag to combine groups.
# The pause holds only work unrelated to the change of direction. It never
# covers another primary, and exemptions follow the direction's work to every
# home: a fleet change forwards this home's whole exemption list to each home,
# or only the removals, so any retry converges a home that missed a grant.
# A new order to work during the current pause is task-scoped. Dispatch it with
# fm-spawn.sh --during-pause TASK ... or return work with fm-send.sh TASK
# --during-pause MESSAGE. They grant admission in the worker's home as part of
# the order. Capacity, ordinary retries, and the rest of the fleet keep their
# existing rules. allow-task TASK records just this grant without settling,
# then offers it to each registered home within a minute; the order proceeds
# even when a home is unavailable, and fm-on.sh carries the grant again with
# the next piece delegated there.
# status shows direct and inherited exemptions for this home.
# For fleet updates, each secondmate must support the forwarded --also or
# --remove. An older home that rejects the flag must be updated before retrying.
# The first two record lines remain the start epoch and reason of legacy pauses.
set -eu -o pipefail
pause_order_started=$SECONDS
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}}"
export FM_HOME
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
RECORD="$STATE/.pause-general"

# shellcheck source=bin/fm-autodispatch-pause-lib.sh
. "$SCRIPT_DIR/fm-autodispatch-pause-lib.sh"

# A confirmed park under an earlier pause still needs lifecycle verification.
# Recheck the current order before each item, including grants made while
# another check was running. All lanes share the original five-minute bound.
recheck_parked_workers() {  # <first> <stride> <epoch>, parked_tasks from caller
  local index task current remaining failed=0
  for ((index=$1; index<${#parked_tasks[@]}; index+=$2)); do
    task=${parked_tasks[index]}
    [ -f "$RECORD" ] || break
    IFS= read -r current < "$RECORD" || return 1
    [ "$current" = "$3" ] || return 1
    fm_general_pause_settles "$STATE" "$task" || continue
    fm_general_pause_task_settled "$STATE" "$task" "$3" && continue
    remaining=$((285 - SECONDS + pause_order_started))
    [ "$remaining" -gt 0 ] || return 1
    FM_LAVISH_IN_USE_OK=1 FM_GENERAL_PAUSE_EPOCH="$3" \
      fm_run_timed "$remaining" bash "$SCRIPT_DIR/fm-control.sh" "$task" park || failed=1
  done
  return "$failed"
}

settle_workers() {
  local meta task epoch='' rc=0 pid remaining slots lane
  local -a settle_pids=() parked_tasks=()
  [ -f "$RECORD" ] || return 0
  # The order lock must remain available for exemptions and cancellation.
  # Serialize only the verification pass. Never acknowledge a competing
  # watcher tick as a successful settlement. The next tick checks the receipts.
  local settlement="$RECORD.settle.lock"
  if ! declare -F fm_lock_try_acquire >/dev/null; then
    # shellcheck source=bin/fm-wake-lib.sh
    . "$SCRIPT_DIR/fm-wake-lib.sh"
  fi
  if [ "$1" = tick ]; then
    fm_lock_try_acquire "$settlement" || return 75
  else
    remaining=$((285 - SECONDS + pause_order_started))
    [ "$remaining" -gt 0 ] && fm_lock_acquire_wait_max "$settlement" "$remaining" || return 1
  fi
  # Each caller exits after settlement or launches it as its own process.
  # The record remains in scope when the function returns to the exit trap.
  trap 'fm_lock_release "$RECORD.settle.lock"' EXIT
  [ -f "$RECORD" ] || return 0
  IFS= read -r epoch < "$RECORD" || :
  # shellcheck source=bin/fm-timeout-lib.sh
  . "$SCRIPT_DIR/fm-timeout-lib.sh"
  # shellcheck source=bin/fm-backend.sh
  . "$SCRIPT_DIR/fm-backend.sh"
  for meta in "$STATE"/*.meta; do
    [ -f "$meta" ] || continue
    task=${meta##*/}; task=${task%.meta}
    fm_general_pause_settles "$STATE" "$task" || continue
    # A worker already parked under this pause is settled; repeating the order
    # retries only the rest instead of stopping every parked worker again.
    fm_general_pause_task_settled "$STATE" "$task" "$epoch" && continue
    if fm_task_parking_confirmed "$STATE/$task.parked"; then
      parked_tasks+=("$task")
      continue
    fi
    # The task lifecycle lock serializes a simultaneous watcher tick or resume.
    remaining=$((285 - SECONDS + pause_order_started))
    if [ "$remaining" -le 0 ]; then rc=1; break; fi
    FM_LAVISH_IN_USE_OK=1 FM_GENERAL_PAUSE_EPOCH="$epoch" fm_run_timed "$remaining" bash "$SCRIPT_DIR/fm-control.sh" "$task" park &
    settle_pids+=("$!")
  done
  if [ "${#parked_tasks[@]}" -gt 0 ]; then
    # Start live stops first. A previous controller may not know this probe.
    slots=$(python3 -B "$SCRIPT_DIR/fm-governor.py" park-recheck-slots 2>/dev/null) || slots=1
    [[ "$slots" =~ ^[1-9][0-9]{0,5}$ ]] || slots=1
    for ((lane=0; lane<slots && lane<${#parked_tasks[@]}; lane++)); do
      recheck_parked_workers "$lane" "$slots" "$epoch" &
      settle_pids+=("$!")
    done
  fi
  for pid in ${settle_pids[@]+"${settle_pids[@]}"}; do wait "$pid" || rc=1; done
  if [ "$rc" != 0 ] || [ "$((SECONDS - pause_order_started))" -ge 300 ]; then
    echo "$(uname -n): pause incomplete after $((SECONDS - pause_order_started))s" >&2
    return 1
  fi
  [ "$1" = tick ] || echo "$(uname -n): pause settled in $((SECONDS - pause_order_started))s"
}

home_only=0
if [ "${1:-}" = --home-only ]; then home_only=1; shift; fi
operation=${1:-}
allow_task=0
if [ "$operation" = allow-task ]; then
  [ "$#" -eq 2 ] || { echo 'usage: fm-pause-general.sh allow-task TASK' >&2; exit 2; }
  fm_general_pause_order_allowed || exit $?
  # shellcheck source=bin/fm-gate-refuse-lib.sh
  . "$SCRIPT_DIR/fm-gate-refuse-lib.sh"
  fm_refuse_if_gate_agent
  allow_task=1
  operation=on
  set -- on --also "$2"
fi
case "$operation" in
  -h|--help) sed -n '2,/^set -eu/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
  --settle) settle_workers tick; exit ;;
  status)
    if [ ! -f "$RECORD" ]; then echo running; exit 0; fi
    summary=$(awk 'NR==1 {start=$0} NR==2 {print "paused: " start " " $0} NR>2 {print "except: " $0}' "$RECORD")
    printf '%s\n' "$summary"
    delegations="${FM_DATA_OVERRIDE:-$FM_HOME/data}/.delegations"
    [ ! -L "$delegations" ] || exit 0
    for edge in "$delegations"/*; do
      [ -f "$edge" ] && [ ! -L "$edge" ] || continue
      id=${edge##*/}
      [[ $'\n'$summary$'\n' != *$'\n'"except: $id"$'\n'* ]] || continue
      fm_general_pause_applies "$STATE" "$id" || printf 'inherited exception: %s\n' "$id"
    done
    exit 0 ;;
  on|off) ;;
  *) sed -n '2s/^# /usage: /p' "$0" >&2; exit 2 ;;
esac

exempt_task_id_valid() { [[ $1 != --* ]] && fm_task_id_creation_valid "$1"; }

if [ "$operation" = on ]; then
  # shellcheck source=bin/fm-pr-lib.sh
  . "$SCRIPT_DIR/fm-pr-lib.sh"
  shift
  reason="pausa general del capitán"
  case "${1:-}" in
    --also|--except|--remove) ;;
    *) if [ "$#" -gt 0 ]; then reason=$(printf '%s' "$1" | tr '\r\n' '  '); shift; fi ;;
  esac
  exemption_mode=${1:-}
  exemptions=()
  if [ "$#" -gt 0 ]; then
    case "$exemption_mode" in
      --also|--except|--remove) ;;
      *) echo 'expected --also TASK ..., --except [TASK ...], or --remove TASK ...' >&2; exit 2 ;;
    esac
    for id in "$@"; do
      [ "$id" != "$exemption_mode" ] || continue
      exempt_task_id_valid "$id" || { printf 'invalid exempt task id: %s\n' "$id" >&2; exit 2; }
      exemptions+=("$id")
    done
    if [ "$exemption_mode" != --except ] && [ -z "${exemptions[0]:-}" ]; then
      printf '%s requires at least one task id\n' "$exemption_mode" >&2; exit 2
    fi
  fi
fi

if [ "$allow_task" = 1 ]; then
  [ -f "$RECORD" ] || exit 0
  pause_epoch=${FM_ORDER_PAUSE_EPOCH-$(fm_general_pause_epoch "$STATE")}
fi
# Keep fleet orders in sequence while allowing one directed order to proceed
# during an unrelated worker's stop. Only the atomic record update is shared.
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
order_lock="$RECORD.lock"
order_wait=3
if [ "$allow_task" = 1 ]; then
  order_lock="$STATE/.pause-order-${exemptions[0]}.lock"
  order_wait=280
fi
fm_lock_acquire_wait_max "$order_lock" "$order_wait" || { echo 'pause order is busy' >&2; exit 1; }
trap 'fm_lock_release "$order_lock"' EXIT
fm_lock_acquire_wait_max "$RECORD.write-lock" 3 || { echo 'pause record update is busy' >&2; exit 1; }
trap 'fm_lock_release "$RECORD.write-lock"; fm_lock_release "$order_lock"' EXIT
if [ "$allow_task" = 1 ]; then
  [ -f "$RECORD" ] || exit 0
  [ -n "$pause_epoch" ] && [ "$(head -n 1 "$RECORD")" = "$pause_epoch" ] ||
    { echo 'pause changed during admission' >&2; exit 75; }
fi
if [ "$operation" = off ]; then
  rm -f -- "$RECORD"
  echo resumed
else
  tmp=$(mktemp "$RECORD.XXXXXX")
  removals=''
  if [ "$exemption_mode" = --remove ]; then
    removals=$(printf '%s\n' "${exemptions[@]}")
  fi
  {
    if [ -f "$RECORD" ]; then
      head -n 2 "$RECORD"
      tail -n +3 "$RECORD" | while IFS= read -r id || [ -n "$id" ]; do
        if exempt_task_id_valid "$id"; then printf '%s\n' "$id"; fi
      done
    else
      printf '%s\n%s\n' "$(date +%s)" "$reason"
    fi
    if [ "$exemption_mode" != --remove ]; then
      for id in ${exemptions[@]+"${exemptions[@]}"}; do printf '%s\n' "$id"; done
    fi
  } | awk -v removals="$removals" '
    NR <= 2 || (index("\n" removals "\n", "\n" $0 "\n") == 0 && !seen[$0]++)
  ' > "$tmp"
  if cmp -s "$tmp" "$RECORD"; then
    rm -f -- "$tmp"
  else
    mv -- "$tmp" "$RECORD"
  fi
  # Exemptions name the work of the change of direction, which may be
  # delegated to any home: every forward carries this home's whole list, so
  # a retry also converges a home that missed an earlier grant.
  if [ "$allow_task" = 1 ]; then
    set -- allow-task "${exemptions[0]}"
  elif [ "$exemption_mode" = --remove ]; then
    set -- on "$reason" --remove "${exemptions[@]}"
  else
    exemptions=()
    while IFS= read -r id || [ -n "$id" ]; do exemptions+=("$id"); done < <(tail -n +3 "$RECORD")
    set -- on "$reason"
    [ -z "${exemptions[0]:-}" ] || set -- "$@" --also "${exemptions[@]}"
  fi
fi

fm_lock_release "$RECORD.write-lock"
trap 'fm_lock_release "$order_lock"' EXIT

registry="${FM_DATA_OVERRIDE:-$FM_HOME/data}/secondmates.md"
if [ "$home_only" = 0 ] && [ ! -f "$FM_HOME/.fm-secondmate-home" ] && [ -s "$registry" ]; then
  FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
  # shellcheck source=bin/fm-ff-lib.sh
  . "$SCRIPT_DIR/fm-ff-lib.sh"
  # shellcheck source=bin/fm-timeout-lib.sh
  . "$SCRIPT_DIR/fm-timeout-lib.sh"
  pids=()
  forward_seconds=290
  if [ "$allow_task" = 1 ]; then
    # The order proceeds here whatever another home answers.
    forward_seconds=60
  elif [ "$operation" = on ]; then
    settle_workers on & pids+=("$!")
  fi
  rc=0
  if secondmate_registry_validate_bindings "$registry" secondmate_registry_path_key; then
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in '- '*) ;; *) continue ;; esac
      secondmate_registry_parse_line "$line" || { rc=1; continue; }
      if [ "$SECONDMATE_REGISTRY_REMOTE" = 1 ]; then
        fm_run_timed "$forward_seconds" "$SCRIPT_DIR/fm-on.sh" "$SECONDMATE_REGISTRY_ID" fm-pause-general.sh --home-only "$@" </dev/null &
      elif validate_secondmate_home "$SECONDMATE_REGISTRY_ID" "$SECONDMATE_REGISTRY_HOME"; then
        # The order's epoch belongs to this home; the receiving home checks its own.
        env -u FM_ORDER_PAUSE_EPOCH \
          FM_HOME="$VALIDATED_HOME" FM_STATE_OVERRIDE="$VALIDATED_HOME/state" FM_CONFIG_OVERRIDE="$VALIDATED_HOME/config" \
          FM_DATA_OVERRIDE="$VALIDATED_HOME/data" FM_PROJECTS_OVERRIDE="$VALIDATED_HOME/projects" \
          "$SCRIPT_DIR/fm-pause-general.sh" --home-only "$@" </dev/null &
      else
        echo "$SECONDMATE_REGISTRY_ID: $VALIDATION_ERROR" >&2
        rc=1; continue
      fi
      pids+=("$!")
    done < "$registry"
  else
    echo "$SECONDMATE_REGISTRY_ERROR" >&2
    rc=1
  fi
  for pid in ${pids[@]+"${pids[@]}"}; do wait "$pid" || rc=1; done
  if [ "$allow_task" = 1 ]; then
    [ "$rc" = 0 ] || printf 'warning: %s is granted here; a home that did not confirm it receives it with the next delegated add or fleet retry\n' "$2" >&2
    exit 0
  fi
  if [ "$((SECONDS - pause_order_started))" -ge 300 ]; then rc=1; fi
  echo "Fleet $1: elapsed $((SECONDS - pause_order_started))s, exit $rc"
  exit "$rc"
fi
[ "$allow_task" != 1 ] || exit 0
fm_lock_release "$RECORD.lock"
trap - EXIT
if [ "$operation" = on ]; then settle_workers on; fi
