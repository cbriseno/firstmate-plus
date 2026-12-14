#!/usr/bin/env bash
# Stage delegated child outcomes from the remote reply adapter.
# state/remote-replies/<mate>.outcomes/ holds a per-key pending record (route,
# cutoff, original line, owner, launch binding, and source retirement count),
# or a staged/unrouted receipt. Legacy deposited receipts still suppress replay.
# .indexed-v4 records the one-time backfill of the current cursor's proven prefix.
# .history holds a raw prefix and its last complete page checkpoint while
# backfill is in progress. It is independent of the live cursor and receipts.
# The ingest lock serializes journal updates. The primary's action records
# own any worker disposition.

# shellcheck source=bin/fm-delegated-outcome-lib.sh
. "${BASH_SOURCE[0]%/*}/fm-delegated-outcome-lib.sh"

fm_remote_outcome_route() { # <mate>
  secondmate_registry_line_for_id "$DATA/secondmates.md" "$1" &&
    [ "$SECONDMATE_REGISTRY_REMOTE" = 1 ] || return 1
  printf '%s\t%s\t%s\n' "$SECONDMATE_REGISTRY_HOST" "$SECONDMATE_REGISTRY_ROOT" "$SECONDMATE_REGISTRY_HOME"
}

fm_remote_outcome_read_pending() { # <file>; fills the caller's record fields
  {
    IFS= read -r original && IFS= read -r cutoff && IFS= read -r line &&
      IFS= read -r owner && IFS= read -r lineage || return 1
    IFS= read -r binding || true
    IFS= read -r source_generation || true
  } < "$1"
}

fm_remote_outcome_confirm_source() { # <pending> <route> <proven line> <generation>
  local pending=$1 route=$2 proven=$3 generation=$4
  local original='' cutoff='' line='' owner='' lineage='' binding='' source_generation=''
  fm_remote_outcome_read_pending "$pending" || return 1
  # A live delta or verified historical prefix can confirm this same outcome.
  # Preserve an already resolved owner and its launch binding on that proof.
  [ "$original" = "$route" ] && [ "$line" = "$proven" ] &&
    [ "$source_generation" != "$generation" ] || return 0
  fm_delegated_outcome_store "$pending" "$original" "$cutoff" "$line" \
    "$owner" "$lineage" "$binding" "$generation"
}

fm_remote_outcome_stage() { # <journal> <route> <generation> <source-file> [local receipt epoch]
  local dir=$1 route=$2 generation=$3 source=$4 received=${5:-} line key child cutoff record existing
  local verb header='^(done|failed)[[:blank:]]+\[key=(child-outcome-([A-Za-z0-9][A-Za-z0-9._-]{0,127})-(done|failed)-[0-9a-f]{8})\]'
  while IFS= read -r line; do
    [[ "$line" =~ $header ]] || continue
    verb=${BASH_REMATCH[1]} key=${BASH_REMATCH[2]} child=${BASH_REMATCH[3]}
    [ "$verb" = "${BASH_REMATCH[4]}" ] || continue
    [[ "${line#*:}" = " child $child $verb: "* ]] || continue
    record="$dir/$key"
    for existing in "$record.deposited" "$record.staged" "$record.unrouted" "$record.pending"; do
      [ ! -L "$existing" ] || return 1
      [ -e "$existing" ] || continue
      [ -f "$existing" ] || return 1
      if [ "$existing" = "$record.pending" ]; then
        fm_remote_outcome_confirm_source "$existing" "$route" "$line" "$generation" || return 1
      fi
      continue 2
    done
    cutoff=$(status_line_at_epoch "$line") || cutoff=$received
    if [ -n "$received" ] && [ "$received" -lt "$cutoff" ]; then cutoff=$received; fi
    # A historical line without an emission time cannot identify its owner
    # incarnation. Keep it inspectable and leave that inbox untouched.
    fm_delegated_outcome_store "$record.pending" "$route" "$cutoff" "$line" '' '' '' "$generation" || return 1
  done < "$source"
}

fm_remote_outcome_init() { # <journal>
  local dir=$1
  [ ! -L "$dir" ] && [ ! -L "$dir/.indexed-v4" ] || return 1
  (umask 077; mkdir -p -- "$dir") || return 1
}

fm_remote_outcome_cursor_covers() { # <target offset> <target digest>, after reading the live cursor
  [ "$CURSOR_OFFSET" -gt "$1" ] ||
    { [ "$CURSOR_OFFSET" -eq "$1" ] && [ "$CURSOR_HASH" = "$2" ]; }
}

fm_remote_outcome_backfill() ( # <mate>
  local id=$1 dir="$CURSOR_DIR/$1.outcomes" route target digest retirements tmp ingest_lock
  # STATE is set by fm-procevent-remote-reply.sh before it sources this library.
  # shellcheck disable=SC2153
  local history_lock="$STATE/.remote-reply-history-$1.lock" history checkpoint prefix
  local scanned_route scanned_retirements offset hash page
  local CURSOR_OFFSET CURSOR_HASH RETIREMENT_COUNT
  [ -f "$(mirrored_source_path "$id")" ] || return 0
  history="$dir/.history"
  [ ! -f "$dir/.indexed-v4" ] || [ -d "$history" ] || return 0
  fm_lock_try_acquire "$history_lock" || return 1
  trap 'fm_lock_release "$history_lock"' EXIT
  fm_remote_outcome_init "$dir" || return 1
  checkpoint="$history/checkpoint" prefix="$history/prefix"
  [ ! -L "$history" ] && [ ! -L "$checkpoint" ] && [ ! -L "$prefix" ] || return 1
  [ ! -e "$checkpoint" ] || [ -f "$checkpoint" ] || return 1
  [ ! -e "$prefix" ] || [ -f "$prefix" ] || return 1
  # A killed atomic checkpoint writer can leave its private rename source.
  if [ -d "$history" ]; then
    rm -f -- "$history"/.outcome.* || return 1
  fi
  if [ -f "$dir/.indexed-v4" ]; then
    rm -f -- "$checkpoint" "$prefix" && rmdir "$history"
    return
  fi
  route=$(fm_remote_outcome_route "$id") || return 1
  read_retirement_count "$id"
  retirements=$RETIREMENT_COUNT
  read_cursor "$id"
  [ "$CURSOR_OFFSET" -gt 0 ] || return 0
  (umask 077; mkdir -p -- "$history") || return 1
  # A live ingest can extend the cursor between polls. Its continuity proof
  # extends the saved target, so only a changed route or a reset starts over.
  if ! { [ -f "$checkpoint" ] && [ -f "$prefix" ] &&
    {
      IFS= read -r scanned_route && IFS= read -r scanned_retirements &&
        IFS= read -r target && IFS= read -r digest &&
        IFS= read -r offset && IFS= read -r hash
    } < "$checkpoint" &&
    [ "$scanned_route" = "$route" ] && [ "$scanned_retirements" = "$retirements" ] &&
    [[ "$target" =~ ^[0-9]+$ && "$offset" =~ ^[0-9]+$ &&
      "$digest" =~ ^[0-9a-f]{64}$ && "$hash" =~ ^[0-9a-f]{64}$ ]] &&
    [ "$target" -gt 0 ] && [ "$offset" -le "$(wc -c < "$prefix" | tr -d ' ')" ] &&
    fm_remote_outcome_cursor_covers "$target" "$digest"; }; then
    target=$CURSOR_OFFSET digest=$CURSOR_HASH offset=0
    hash=$(empty_hash) || return 1
    rm -f -- "$checkpoint" || return 1
    (umask 077; : > "$prefix") || return 1
  fi
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-remote-reply-history.XXXXXX") || return 1
  trap 'rm -rf -- "$tmp"; fm_lock_release "$history_lock"' EXIT
  if [ "$offset" -lt "$target" ]; then
    page=$(remote_reply_read_prefix_page "$id" "$offset" "$hash" "$tmp/page" "$prefix") || return 1
    read -r offset hash <<< "$page"
    fm_delegated_outcome_store "$checkpoint" "$route" "$retirements" "$target" "$digest" "$offset" "$hash" || return 1
    [ "$offset" -ge "$target" ] || return 0
  fi
  # The mirror also contains bytes from retired routes. Only the exact prefix
  # certified by the saved cursor can supply rows for the current route.
  head -c "$target" "$prefix" > "$tmp/prefix" || return 1
  if [ "$(sha256_file "$tmp/prefix")" != "$digest" ]; then
    rm -f -- "$checkpoint" "$prefix"
    return 1
  fi
  normalize_payload "$tmp/prefix" "$tmp/normalized" || return 1
  ingest_lock=$(ingest_lock_path "$id")
  fm_lock_try_acquire "$ingest_lock" || return 1
  trap 'fm_lock_release "$ingest_lock"; rm -rf -- "$tmp"; fm_lock_release "$history_lock"' EXIT
  [ ! -f "$dir/.indexed-v4" ] || return 0
  read_retirement_count "$id"
  read_cursor "$id"
  [ "$RETIREMENT_COUNT" = "$retirements" ] && [ "$(fm_remote_outcome_route "$id")" = "$route" ] &&
    fm_remote_outcome_cursor_covers "$target" "$digest" || return 1
  fm_remote_outcome_stage "$dir" "$route" "$retirements" "$tmp/normalized" || return 1
  fm_delegated_outcome_store "$dir/.indexed-v4" "$route" || return 1
  rm -f -- "$checkpoint" "$prefix" && rmdir "$history"
)

fm_remote_outcome_local_doc() { # <mate> <data-relative wire pointer>
  local document directory resolved data_root
  safe_doc_path "$2" || return 1
  data_root=$(CDPATH='' cd -- "$DATA" && pwd -P) || return 1
  document="$data_root/remote-secondmates/$1/$2"
  [ -f "$document" ] && [ ! -L "$document" ] || return 1
  directory=${document%/*}
  resolved=$(CDPATH='' cd -- "$directory" && pwd -P) || return 1
  [ "$resolved" = "$directory" ] || return 1
  printf '%s\n' "$document"
}

fm_remote_outcome_reports() { # <mate> <child> <raw outcome>
  local id=$1 child=$2 line=$3 doc offered location
  offered=$(printf '%s\n' "$line" | process_document_pointers extract '') || return 1
  # A close can predate the report. Without a pointer, probe the same report
  # names that the native child publisher will offer when they exist.
  while IFS= read -r doc; do
    safe_doc_path "$doc" || continue
    if ! location=$(fm_remote_outcome_local_doc "$id" "$doc"); then
      if fm_local_operation "$CONFIG" || ! fetch_document "$id" "$doc" location ||
        ! location=$(fm_remote_outcome_local_doc "$id" "$doc"); then
        continue
      fi
    fi
    printf 'Report: %s\n' "$location"
  done <<EOF
${offered:-data/$child/report.md
data/$child/report.html}
EOF
}

fm_remote_outcome_record() ( # <record> <owner> <lineage> <origin> <line> <reports>
  local record=$1 owner=$2 lineage=$3 origin=$4 line=$5 reports=$6 identity path
  # STATE is set by fm-procevent-remote-reply.sh before it sources this library.
  # shellcheck disable=SC2153
  local meta="$STATE/$2.meta" lock key=${1##*/}
  lock=$(fm_meta_lock_path "$meta") || return 1
  fm_lock_try_acquire "$lock" || return 1
  trap 'fm_lock_release "$lock"' EXIT
  identity=$(fm_delegated_outcome_owner "$meta" "$owner") || return 1
  if [ "${identity#* }" != "$lineage" ]; then
    # Late evidence may complete a record for a previous incarnation. It
    # must never create a new binding to the replacement worker.
    path=$(fm_delegated_outcome_path "$STATE" "$owner" "$origin" "$key") || return 1
    [ -f "$path" ] && [ ! -L "$path" ] || return 1
  fi
  fm_delegated_outcome_record "$STATE" "$owner" "$origin" "$key" "$lineage" "$line" '' "$reports" || return 1
  [ -n "$reports" ] || return 0
  fm_delegated_outcome_store "$record.staged" "$owner" "$lineage" || return 1
  rm -f -- "$record.pending" "$record.body"
)

fm_remote_outcome_deliver() { # <mate> <journal record> <current route> <generation>
  local id=$1 record=$2 route=$3 generation=$4
  local original='' cutoff='' line='' owner='' lineage='' binding='' source_generation=''
  local key child meta response rc=0 reports identity path
  [ ! -f "$record.deposited" ] && [ ! -f "$record.staged" ] && [ ! -f "$record.unrouted" ] || return 0
  fm_remote_outcome_read_pending "$record.pending" || return 1
  [ "$original" = "$route" ] || return 1
  # A matching endpoint with no retirements can only refer to generation zero.
  # After retirement, a legacy record needs proof from the current source.
  if [ -z "$source_generation" ] && [ "$generation" = 0 ]; then
    fm_delegated_outcome_store "$record.pending" "$original" "$cutoff" "$line" \
      "$owner" "$lineage" "$binding" "$generation" || return 1
    source_generation=$generation
  fi
  [ "$source_generation" = "$generation" ] || return 1
  key=${record##*/}
  child=${key#child-outcome-}; child=${child%-*}; child=${child%-*}
  if [ -z "$owner" ]; then
    fm_local_operation "$CONFIG" && return 1
    response=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" fm_run_timed 10 "$SCRIPT_DIR/fm-on.sh" \
      "$id" fm-remote-file.sh get "data/.delegations/$child" 129 2>&1) || rc=$?
    if [ "$rc" -eq 1 ] && [[ "$response" = "error: file is not a non-symlink regular file: "* ||
      "$response" = "error: file parent is unavailable: "* ]]; then
      fm_delegated_outcome_store "$record.unrouted" "$original" "$cutoff" "$line" || return 1
      rm -f -- "$record.pending"
      return
    fi
    [ "$rc" -eq 0 ] && [[ "$response" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ ]] || return 1
    owner=$response
    fm_delegated_outcome_store "$record.pending" "$original" "$cutoff" "$line" "$owner" '' '' "$generation" || return 1
  fi
  if [ ! -e "$STATE/$owner.meta" ] && [ ! -e "$STATE/$owner.parked" ]; then
    # The owner was closed: no worker can receive this result, so stop
    # retrying it. Every listener iteration retried such results; on 11 Dec
    # 55 of them cost 150-300 processes per iteration. The mirrored status
    # line keeps the result.
    fm_delegated_outcome_store "$record.unrouted" "$original" "$cutoff" "$line" || return 1
    rm -f -- "$record.pending"
    return
  fi
  meta="$STATE/$owner.meta"
  if [ -z "$lineage" ]; then
    identity=$(fm_delegated_outcome_owner "$meta" "$owner") || return 1
    lineage=${identity#* }
    fm_delegated_outcome_precedes "$meta" "$identity" "$cutoff" || return 1
    # Re-read the generation after reading its timestamp, before pinning it.
    [ "$(fm_delegated_outcome_owner "$meta" "$owner")" = "$identity" ] || return 1
    fm_delegated_outcome_store "$record.pending" "$original" "$cutoff" "$line" \
      "$owner" "$lineage" lineage "$generation" || return 1
  elif [ -z "$binding" ]; then
    # Older pending records pinned the active generation, which may have
    # been an intermediate launch in the current verified resume chain.
    identity=$(fm_delegated_outcome_owner "$meta" "$owner") || return 1
    fm_delegated_outcome_legacy_binding "$meta" "$identity" "$lineage" "$cutoff" || return 1
    [ "$(fm_delegated_outcome_owner "$meta" "$owner")" = "$identity" ] || return 1
    lineage=${identity#* }
    fm_delegated_outcome_store "$record.pending" "$original" "$cutoff" "$line" \
      "$owner" "$lineage" lineage "$generation" || return 1
  fi
  [ "$(fm_remote_outcome_route "$id")" = "$route" ] || return 1
  # A report can arrive after its status. Keep the result visible meanwhile.
  path=$(fm_delegated_outcome_path "$STATE" "$owner" "$id:$child" "$key") || return 1
  if [ ! -f "$path" ]; then
    fm_remote_outcome_record "$record" "$owner" "$lineage" "$id:$child" "$line" '' || return 1
  fi
  reports=$(fm_remote_outcome_reports "$id" "$child" "$line") || return 1
  [ -n "$reports" ] || return 0
  fm_remote_outcome_record "$record" "$owner" "$lineage" "$id:$child" "$line" "$reports"
}

fm_remote_outcome_retry() ( # <mate>
  local id=$1 dir="$CURSOR_DIR/$1.outcomes" lock route pending started=$SECONDS
  local CURSOR_OFFSET CURSOR_HASH RETIREMENT_COUNT
  [ ! -L "$dir" ] || return 1
  set -- "$dir"/*.pending
  [ "$1" != "$dir/*.pending" ] || return 0
  lock=$(ingest_lock_path "$id")
  fm_lock_try_acquire "$lock" || return 0
  trap 'fm_lock_release "$lock"' EXIT
  route=$(fm_remote_outcome_route "$id") || return 1
  read_cursor "$id"
  [ "$CURSOR_OFFSET" -gt 0 ] || return 0
  read_retirement_count "$id"
  # One pass stays bounded even if an old installation has many outcomes.
  # Remember the last attempt so a persistently missing report cannot starve
  # newer results in a restarted listener.
  local after='' rolling=0
  if [ -f "$dir/.last-attempt" ]; then
    IFS= read -r after < "$dir/.last-attempt" || after=''
  fi
  for pending in "$@" '' "$@"; do
    if [ -z "$pending" ]; then
      rolling=1
      continue
    fi
    if [ "$rolling" = 0 ]; then
      [[ "${pending##*/}" > "$after" ]] || continue
    else
      [[ "${pending##*/}" > "$after" ]] && break
    fi
    [ -f "$pending" ] && [ ! -L "$pending" ] || continue
    fm_delegated_outcome_store "$dir/.last-attempt" "${pending##*/}" || return 1
    fm_remote_outcome_deliver "$id" "${pending%.pending}" "$route" "$RETIREMENT_COUNT" || true
    [ "$((SECONDS - started))" -lt 10 ] || break
  done
)
