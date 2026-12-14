#!/usr/bin/env bash
# Store delegated results with the accountable primary's action records.
# Sources publish evidence here. Only a named primary disposition sends it
# to the worker. An explicit child wait uses fm-task-dependency-lib.sh.

# shellcheck source=bin/fm-backend.sh
. "${BASH_SOURCE[0]%/*}/fm-backend.sh"

fm_delegated_outcome_store() { # <file> <line>...
  local path=$1 staged
  shift
  [ ! -L "$path" ] && { [ ! -e "$path" ] || [ -f "$path" ]; } || return 1
  staged=$(umask 077; mktemp "${path%/*}/.outcome.XXXXXX") || return 1
  if ! { printf '%s\n' "$@" > "$staged" && mv -f -- "$staged" "$path"; }; then
    rm -f -- "$staged"
    return 1
  fi
}

fm_delegated_outcome_path() { # <state> <owner> <origin> <key>
  local origin=$3 key=$4 child route=- id='[A-Za-z0-9][A-Za-z0-9._-]{0,127}'
  child=${origin##*:}
  if [ "$origin" != "$child" ]; then
    route=${origin%:*}
    [[ "$route" =~ ^$id$ ]] || return 1
  fi
  [[ "$2" =~ ^$id$ && "$child" =~ ^$id$ ]] || return 1
  [[ "$key" =~ ^child-outcome-$id-(done|failed)-[0-9a-f]{8}$ ]] || return 1
  case "$key" in "child-outcome-$child-done-"*|"child-outcome-$child-failed-"*) ;; *) return 1 ;; esac
  printf '%s/primary-actions/%s/.delegated-outcomes/%s/%s\n' "$1" "$2" "$route" "$key"
}

fm_delegated_outcome_owner() { # <meta> <owner>, returns generation and resume lineage
  local meta=$1 task=$2 generation lineage endpoint
  [ -f "$meta" ] && [ ! -L "$meta" ] || return 1
  [ -z "$(fm_meta_get "$meta" remote_host)" ] || return 1
  [ "$(fm_backend_of_meta "$meta")" != remote ] || return 1
  case "$(fm_meta_get "$meta" kind)" in ship|scout|host) ;; *) return 1 ;; esac
  endpoint=$(fm_meta_get "$meta" endpoint_task_id)
  [ -z "$endpoint" ] || [ "$endpoint" = "$task" ] || return 1
  generation=$(fm_meta_get "$meta" spawn_gen)
  # Only a verified resume carries this lineage from the parked launch.
  lineage=$(fm_meta_get "$meta" scope_authority_gen)
  lineage=${lineage:-$generation}
  [[ "$generation" =~ ^[A-Za-z0-9._:-]+$ && "$lineage" =~ ^[A-Za-z0-9._:-]+$ ]] || return 1
  printf '%s %s\n' "$generation" "$lineage"
}

fm_delegated_outcome_precedes() { # <meta> <identity> <outcome epoch>
  local meta=$1 identity=$2 cutoff=$3 start spawn sessions
  [[ "$cutoff" =~ ^[0-9]{1,12}$ ]] || return 1
  spawn=$(fm_meta_get "$meta" spawned_at)
  start=$(fm_utc_iso_to_epoch "$spawn") || return 1
  [ "$start" -ge "$cutoff" ] || return 0
  # A verified resume can happen between publication and its first ingest.
  # The session ledger retains the exact original launch and its start.
  [ "${identity%% *}" != "${identity#* }" ] || return 1
  sessions=$(fm_meta_get "$meta" sessions_file)
  [ -f "$sessions" ] && [ ! -L "$sessions" ] || return 1
  spawn=$(jq -er -s --arg launch "${identity#* }" \
    'map(select(.launch == $launch)) | if length == 1 then .[0].started_at else empty end' "$sessions") || return 1
  start=$(fm_utc_iso_to_epoch "$spawn") || return 1
  [ "$start" -lt "$cutoff" ]
}

fm_delegated_outcome_legacy_binding() { # <meta> <identity> <pinned generation> <outcome epoch>
  local meta=$1 generation=${2%% *} lineage=${2#* } pinned=$3 cutoff=$4 sessions spawn start
  [ "$pinned" != "$generation" ] && [ "$pinned" != "$lineage" ] || return 0
  [ "$generation" != "$lineage" ] && [[ "$cutoff" =~ ^[0-9]{1,12}$ ]] || return 1
  sessions=$(fm_meta_get "$meta" sessions_file)
  [ -f "$sessions" ] && [ ! -L "$sessions" ] || return 1
  # The current metadata attests the verified resume chain back to lineage.
  # A legacy pin must name a retained launch within that chain's bounds.
  spawn=$(jq -er -s --arg lineage "$lineage" --arg pinned "$pinned" --arg generation "$generation" '
    def position($launch): indices([$launch]) | if length == 1 then .[0] else empty end;
    map(.launch) as $launches |
    ($launches | position($lineage)) as $first |
    ($launches | position($pinned)) as $bound |
    ($launches | position($generation)) as $current |
    select($first < $bound and $bound < $current) | .[$bound].started_at
  ' "$sessions") || return 1
  start=$(fm_utc_iso_to_epoch "$spawn") || return 1
  [ "$start" -lt "$cutoff" ]
}

fm_delegated_outcome_record() { # <state> <owner> <origin> <key> <lineage> <status> <report-base> [report paths]
  # The caller holds the owner meta lock. A local report base is retained so a
  # late report is visible even after the producer's status and metadata retire.
  local path old_lineage
  path=$(fm_delegated_outcome_path "$1" "$2" "$3" "$4") || return 1
  local route_dir=${path%/*} root=${path%/*/*}
  [ ! -L "$path" ] && [ ! -L "$route_dir" ] && [ ! -L "$root" ] &&
    [ ! -L "${root%/*}" ] && [ ! -L "$1/primary-actions" ] || return 1
  (umask 077; mkdir -p -- "${path%/*}") || return 1
  if [ -f "$path" ]; then
    IFS= read -r old_lineage < "$path" || return 1
    [ "$old_lineage" = "$5" ] || return 1
    [ -n "${8:-}" ] || return 0
  fi
  fm_delegated_outcome_store "$path" "$5" "$6" "$7" "${8:-}"
}

fm_delegated_outcome_body() { # <record> <origin> <key>
  local status base report
  [ -f "$1" ] && [ ! -L "$1" ] || return 1
  {
    IFS= read -r _ && IFS= read -r status && IFS= read -r base || return 1
    printf 'Delegated task: %s\nOutcome: %s\nResult: %s\n' "$2" "$3" "$status"
    if [ -n "$base" ]; then
      for report in "$base"/report.{md,html}; do
        [ -f "$report" ] && [ ! -L "$report" ] || continue
        printf 'Report: %s\n' "$report"
      done
    fi
    cat
  } < "$1"
}

fm_delegated_outcome_local_record() ( # <state> <owner> <origin> <key> <stamped status> <report-base>
  local meta="$1/$2.meta" lock identity cutoff
  [ -f "$meta" ] || return 0
  lock=$(fm_meta_lock_path "$meta") || return 1
  fm_lock_try_acquire "$lock" || return 1
  trap 'fm_lock_release "$lock"' EXIT
  identity=$(fm_delegated_outcome_owner "$meta" "$2") || return 0
  cutoff=$(status_line_at_epoch "$5") || return 0
  fm_delegated_outcome_precedes "$meta" "$identity" "$cutoff" || return 0
  fm_delegated_outcome_record "$1" "$2" "$3" "$4" "${identity#* }" "$5" "$6"
)

fm_delegated_outcome_local_owner() { # <data> <child>, the same lineage record used by the remote adapter
  local dir="$1/.delegations" owner
  [ ! -L "$dir" ] && [ -f "$dir/$2" ] && [ ! -L "$dir/$2" ] || return 1
  owner=$(cat "$dir/$2") || return 1
  [[ "$owner" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ && "$owner" != "$2" ]] || return 1
  printf '%s\n' "$owner"
}
