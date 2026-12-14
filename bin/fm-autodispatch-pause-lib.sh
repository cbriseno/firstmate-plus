#!/usr/bin/env bash
# fm-autodispatch-pause-lib.sh - the general pause switch for automatic dispatch.
#
# The switch is one file, state/.autodispatch-paused, written and lifted only
# through `bin/fm-autodispatch.sh --pause|--resume|--status` (its header owns
# the command). While it stands and has not expired, nothing launches work by
# itself: the watcher skips fresh automatic launches, the replay of deferred
# launches, and every report about ready work waiting for a lane; a launch
# the primary starts by hand is not affected. Lowering config/lane-capacity is
# not a pause: that file only sets how many lanes admit work.
#
# File: lines "since=<epoch>", "until=<epoch, 0 for no expiry>", "reason=<text>".
# A source file defines functions only and keeps Bash 3.2 compatibility.

# fm_autodispatch_paused <state-dir> - 0 while a live pause marker stands.
fm_autodispatch_paused() {
  local marker="$1/.autodispatch-paused" stop_at now
  [ -f "$marker" ] || return 1
  stop_at=$(sed -n 's/^until=//p' "$marker" 2>/dev/null | head -n 1)
  case "$stop_at" in ''|*[!0-9]*) return 0 ;; esac  # a damaged marker stays a pause
  [ "$stop_at" -eq 0 ] && return 0
  now=$(date +%s)
  [ "$now" -lt "$stop_at" ]
}

# fm_autodispatch_pause_describe <state-dir> - one line naming the pause state.
fm_autodispatch_pause_describe() {
  local marker="$1/.autodispatch-paused" since stop_at reason
  if [ ! -f "$marker" ]; then echo "automatic dispatch: running"; return 0; fi
  since=$(sed -n 's/^since=//p' "$marker" | head -n 1)
  stop_at=$(sed -n 's/^until=//p' "$marker" | head -n 1)
  reason=$(sed -n 's/^reason=//p' "$marker" | head -n 1)
  if fm_autodispatch_paused "$1"; then
    case "$stop_at" in ''|0|*[!0-9]*) stop_at="until lifted with --resume" ;; *) stop_at="until epoch $stop_at" ;; esac
    echo "automatic dispatch: PAUSED since epoch ${since:-unknown}, $stop_at${reason:+ ($reason)}"
  else
    echo "automatic dispatch: running (an earlier pause expired; --resume removes its marker)"
  fi
}

# Resolve the direct edges registered at delegation. fm-on carries the same
# chain to the destination when a child is delegated across homes.
fm_delegation_lineage() {  # <data-dir> <task-id> -> FM_DELEGATION_LINEAGE
  local directory="$1/.delegations" id=$2 file extra
  FM_DELEGATION_LINEAGE=''
  [ ! -L "$directory" ] || return 1
  while [[ $id =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,127}$ ]] && [[ /$FM_DELEGATION_LINEAGE/ != *"/$id/"* ]]; do
    FM_DELEGATION_LINEAGE="${FM_DELEGATION_LINEAGE:+$FM_DELEGATION_LINEAGE/}$id"
    file="$directory/$id"
    [ ! -L "$file" ] || return 1
    [ -e "$file" ] || return 0
    [ -f "$file" ] || return 1
    {
      IFS= read -r id || [ -n "$id" ] || return 1
      if IFS= read -r extra || [ -n "$extra" ]; then return 1; fi
    } < "$file" || return 1
  done
  return 1
}

# A two-line legacy general pause covers every worker. Further lines name
# captain-exempt task ids, one per line, within this pause only.
# Another primary is never covered: a secondmate record names a home that
# applies the pause to its own workers and keeps taking delegated work.
fm_general_pause_applies() {  # <state-dir> [task-id]
  local id=${2:-} data=${FM_DATA_OVERRIDE:-${FM_HOME:-${1%/*}}/data} FM_DELEGATION_LINEAGE line kind=''
  [ -f "$1/.pause-general" ] || return 1
  case "$id" in ''|*/*) return 0 ;; esac
  fm_delegation_lineage "$data" "$id" || FM_DELEGATION_LINEAGE=$id
  fm_general_pause_covers_lineage "$1" "$FM_DELEGATION_LINEAGE" || return 1
  [ -f "$1/$id.meta" ] || return 0
  # Builtins only, last value wins as in fm_meta_get: the watcher asks on every pass.
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in kind=*) kind=${line#*=} ;; esac
  done < "$1/$id.meta"
  [ "$kind" != secondmate ]
}

# Also used before creation, when the validated edges have not been written.
fm_general_pause_covers_lineage() {  # <state-dir> <slash-separated lineage>
  local record="$1/.pause-general" exempt
  [ -f "$record" ] || return 1
  {
    IFS= read -r exempt && IFS= read -r exempt || return 0
    while IFS= read -r exempt || [ -n "$exempt" ]; do
      case "$exempt" in ''|*/*) continue ;; esac
      case "/$2/" in *"/$exempt/"*) return 1 ;; esac
    done
  } < "$record"
  return 0
}

fm_general_pause_admit() {  # <state-dir> <task-id>
  fm_general_pause_applies "$1" "$2" || return 0
  echo "deferred: general pause covers task $2" >&2
  return 75
}

# Directed orders originate in supervision. Background replay and workers
# consume recorded admission and may never establish a new grant.
fm_general_pause_order_allowed() {
  if [ -n "${FM_TASK_ID:-}" ] || [ "${FM_AUTODISPATCH:-0}" = 1 ]; then
    echo 'a worker or automatic dispatch cannot grant pause admission' >&2
    return 2
  fi
}

fm_general_pause_epoch() {  # <state-dir>, empty when running
  [ ! -f "$1/.pause-general" ] || head -n 1 "$1/.pause-general"
}

# Settling the pause parks every covered worker of an agent kind. These read
# records with builtins only: the watcher asks on every completion pass, and a
# fleet of parked workers must not cost a process per worker to confirm.
fm_general_pause_settles() {  # <state-dir> <task-id>
  local line kind=''
  fm_general_pause_applies "$1" "$2" || return 1
  [ -f "$1/$2.meta" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in kind=*) kind=${line#*=} ;; esac
  done < "$1/$2.meta"
  case "$kind" in ship|scout|host|'') return 0 ;; esac
  return 1
}

# A worker is settled under the pause started at <epoch> once its parking
# receipt confirms park under that pause and, when it has task jobs, that they
# were stopped under it. The last value of each key counts, as in fm_meta_get.
fm_general_pause_task_settled() {  # <state-dir> <task-id> <epoch>
  local parked="$1/$2.parked" line phase='' pause='' jobs=''
  [ -f "$parked" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      park_phase=*) phase=${line#*=} ;;
      park_pause_epoch=*) pause=${line#*=} ;;
      park_jobs_stopped_epoch=*) jobs=${line#*=} ;;
    esac
  done < "$parked"
  [ "$phase" = parked ] && [ "$pause" = "$3" ] || return 1
  [ ! -d "$1/$2.jobs" ] || [ "$jobs" = "$3" ]
}

# Succeeds while the standing pause still has a covered worker to settle.
fm_general_pause_unsettled() {  # <state-dir>
  local epoch='' meta task
  [ -f "$1/.pause-general" ] || return 1
  IFS= read -r epoch < "$1/.pause-general" || [ -n "$epoch" ] || return 0
  for meta in "$1"/*.meta; do
    [ -f "$meta" ] || continue
    task=${meta##*/}; task=${task%.meta}
    fm_general_pause_settles "$1" "$task" || continue
    fm_general_pause_task_settled "$1" "$task" "$epoch" || return 0
  done
  return 1
}
