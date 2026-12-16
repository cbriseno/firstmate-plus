#!/usr/bin/env bash
# fm-close-delivered.sh - see which finished workers are safe to close, and close them in a batch.
#
# Usage: fm-close-delivered.sh list
#        fm-close-delivered.sh close <task-id>... | --all-safe
#
# list prints one row per ship, scout and host task: whether its result was
# delivered, the pane observation, which open review board it owns
# (bin/fm-lavish-watch.sh owned) and a verdict, `safe` or `keep: <reason>`.
# A task is safe to close when its last declaration is done and it is not
# working again, owns no open board and has no open decision, pending job
# or unread steer. A delivery still subject to a blocked gate is kept.
# close re-reads those facts for each named task (or every safe one with
# --all-safe) and closes it the way the watcher does, printing one progress
# line per task: fm-teardown.sh, which refuses work that has not landed, then,
# for a ship, fm-control.sh park, which closes the pane and keeps the record,
# copy and branch for landing. Nothing is discarded and a task that is not
# safe stays open. Exit 1 when any named task was refused or kept.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_HOME="${FM_HOME:-$(cd "$SCRIPT_DIR/.." && pwd)}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
export FM_HOME

usage() { sed -n '2,/^set -u$/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'; }
case "${1:-}" in list|close) cmd=$1; shift ;; -h|--help) usage; exit 0 ;; *) usage >&2; exit 2 ;; esac
command -v jq >/dev/null 2>&1 || { echo "fm-close-delivered: jq not found" >&2; exit 1; }

snapshot=$("$SCRIPT_DIR/fm-fleet-snapshot.sh" --json) || exit $?
boards=$(FM_STATE_OVERRIDE="$STATE" bash "$SCRIPT_DIR/fm-lavish-watch.sh" owned 2>/dev/null) && boards_ok=1 || boards_ok=0

# The snapshot limits background work to a short display list. A pending
# job outside that list still needs the task's checkout, as does one that
# arrived after the snapshot. Reuse the archive owner's complete check.
jobs_settled() {
  local jobs="$STATE/$1.jobs"
  [ -e "$jobs" ] || [ -L "$jobs" ] || return 0
  # shellcheck source=bin/fm-worktree-archive-lib.sh
  declare -F fm_archive_jobs_settled >/dev/null || . "$SCRIPT_DIR/fm-worktree-archive-lib.sh" || return 1
  fm_archive_jobs_settled "$jobs"
}

# Decode the full snapshot once. Keep unknown columns explicit so that
# Bash does not shift a missing declaration into the current state.
rows=$(jq -r '
    if ([.tasks[].id] | unique | length) != (.tasks | length) then error("duplicate task in fleet snapshot") else . end |
    .tasks[] | select(.kind != "secondmate") |
    [.id, .kind, (.current_state.declared_state // .declaration.state // "unknown"),
     (.current_state.state // "unknown"), (.endpoint.status // "unknown"),
     ((.hints.open_decisions // []) | length), (.current_state.agent_state // "unknown"),
     any(.current_state.background_jobs.items[]?; .state != "passed" and .state != "failed")]
    | map(if . == "" then "unknown" else . end) | @tsv' <<< "$snapshot") || exit 1
unset snapshot

# <id> -> "<kind>\t<delivery>\t<pane>\t<board>\t<verdict>"
facts() {
  local id=$1 task row=${2:-} fields kind decl cur ep decisions delivery pane board='' verdict agent busy file path
  if [ -z "$row" ]; then
    while IFS=$'\t' read -r task fields; do
      [ "$task" = "$id" ] || continue
      row=$fields
      break
    done <<< "$rows"
  fi
  [ -n "$row" ] || return 1
  IFS=$'\t' read -r kind decl cur ep decisions agent busy <<< "$row"
  case "$ep" in present|alive) pane=open ;; absent) pane=closed ;; dead) pane=shell ;; *) pane=unknown ;; esac
  case "$agent" in idle) pane=idle ;; no_agent) pane=shell ;; active_turn) pane=active ;; absent) pane=closed ;; esac
  [ "$cur" != parked ] || pane=closed
  delivery=$cur
  if [ "$decl" = "done" ] && [ "$agent" != active_turn ]; then
    case "$cur:$pane" in
      done:*|parked:*|unknown:closed|unknown:shell) delivery=delivered ;;
    esac
  fi
  while IFS=$'\t' read -r task path _; do
    [ "$task" = "$id" ] || continue
    board=$path
    break
  done <<< "$boards"
  if [ "$kind" = secondmate ]; then return 1
  elif [ "$decl" = 'done' ] && [ "$cur" = unknown ] && [ "$delivery" != delivered ]; then
    verdict='keep: done was declared but current activity is unverified'
  elif [ "$delivery" != delivered ]; then verdict="keep: no result delivered yet ($cur)"
  elif [ "$boards_ok" = 0 ]; then verdict='keep: board ownership could not be read'
  elif [ -n "$board" ]; then verdict="keep: owns open board ${board##*/}"
  elif [ "$decisions" != 0 ]; then verdict='keep: open decision'
  elif [ "$busy" != false ] || ! jobs_settled "$id"; then verdict='keep: unfinished or unverified background job'
  else
    verdict=safe
    for file in "$STATE/$id.inbox"/*.msg "$STATE/$id.inbox"/.*.msg "$STATE/$id.inbox/.msg"; do
      if [ -e "$file" ] || [ -L "$file" ]; then verdict='keep: unread steering'; break; fi
    done
  fi
  printf -v f '%s\t%s\t%s\t%s\t%s' "$kind" "$delivery" "$pane" "${board:--}" "$verdict"
}

if [ "$cmd" = list ]; then
  printf '%s\n' 'task | kind | result | pane | board | verdict'
  while IFS=$'\t' read -r id record; do
    [ -n "$id" ] || continue
    facts "$id" "$record" || continue
    printf '%s | %s\n' "$id" "${f//$'\t'/ | }"
  done <<< "$rows"
  exit 0
fi

[ "$#" -gt 0 ] || { usage >&2; exit 2; }
if [ "$1" = --all-safe ]; then
  [ "$#" -eq 1 ] || { usage >&2; exit 2; }
  targets=''
  while IFS=$'\t' read -r id record; do
    [ -n "$id" ] || continue
    facts "$id" "$record" || continue
    [ "${f##*$'\t'}" != safe ] || targets="$targets $id"
  done <<< "$rows"
else
  targets="$*"
fi
read -r -a targets_arr <<< "$targets"
set -- "${targets_arr[@]}"
total=$#
[ "$total" -gt 0 ] || { echo 'nothing safe to close'; exit 0; }

n=0 closed=0 parked=0 kept=0 refused=0
for id in "$@"; do
  n=$((n + 1))
  printf '[%d/%d] %s: ' "$n" "$total" "$id"
  facts "$id" || { echo 'kept: not a closable task'; kept=$((kept + 1)); continue; }
  verdict=${f##*$'\t'}
  if [ "$verdict" != safe ]; then echo "$verdict"; kept=$((kept + 1)); continue; fi
  kind=${f%%$'\t'*}
  rc=0
  out=$(FM_STATE_OVERRIDE="$STATE" bash "$SCRIPT_DIR/fm-teardown.sh" "$id" 2>&1) || rc=$?
  if [ "$rc" = 0 ]; then echo 'closed'; closed=$((closed + 1)); continue; fi
  if [ "$kind" = ship ]; then
    prc=0
    pout=$(FM_STATE_OVERRIDE="$STATE" bash "$SCRIPT_DIR/fm-control.sh" "$id" park 2>&1) || prc=$?
    if [ "$prc" = 0 ]; then echo 'parked (work kept for landing; record, copy and branch stay)'; parked=$((parked + 1)); continue; fi
    out=$pout
  fi
  echo "refused: $(printf '%s\n' "$out" | tail -1)"
  refused=$((refused + 1))
done
echo "closed $closed, parked $parked, kept open $kept, refused $refused"
[ $((kept + refused)) -eq 0 ]
