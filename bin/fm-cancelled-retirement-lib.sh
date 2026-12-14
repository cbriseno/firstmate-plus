#!/usr/bin/env bash
# The records-only path of fm-teardown.sh. Its caller holds the ordinary
# lease, project (for pool slots), lifecycle and task metadata locks.
# shellcheck disable=SC2153 # Teardown supplies the uppercase runtime paths.

fm_cancelled_refuse() {
  printf 'REFUSED: cancelled retirement of %s: %s\n' "$ID" "$1" >&2
  return 1
}

fm_cancelled_exists() {
  [ -e "$1" ] || [ -L "$1" ]
}

fm_cancelled_record() {
  python3 "$SCRIPT_DIR/fm_cancelled_retirement.py" "$1" "$DATA" "$FM_HOME" "$STATE" "$ID" "$generation"
}

fm_cancelled_verify_row() {
  local reason=$1 row body
  if fm_backlog_row_probe "$DATA" "$ID" --full; then
    [ "$FM_BACKLOG_ROW_SHOWN_ID" = "$ID" ] &&
      [ "${FM_BACKLOG_ROW_STATE%% *}" = 'done' ] &&
      [ "$FM_BACKLOG_ROW_KIND" = scout ] &&
      [ "$FM_BACKLOG_ROW_HOLD_KIND" != captain ] ||
      { fm_cancelled_refuse 'current backlog row is not a closed scout'; return 1; }
    body=$(fm_backlog_decode_body "$FM_BACKLOG_ROW_SHOWN_BODY") || return 1
  elif [ "$FM_BACKLOG_ROW_RESULT" = not_found ]; then
    row=$(fm_backlog_read_archive "$DATA" "$ID" --unique) ||
      { fm_cancelled_refuse 'archived backlog row is unreadable or ambiguous'; return 1; }
    case "${row%%$'\n'*}" in
      '- [x] '*" (kind: scout)"*) ;;
      *) fm_cancelled_refuse 'no closed archived scout row'; return 1 ;;
    esac
    case "${row%%$'\n'*}" in
      *' (hold-kind: captain)'*) fm_cancelled_refuse 'archived row has a captain hold'; return 1 ;;
    esac
    body=${row#*$'\n'}
  else
    fm_cancelled_refuse "cannot read backlog row: $FM_BACKLOG_ROW_ERROR"
    return 1
  fi
  # tasks-axi done --note appends the reason to the body in both backends.
  local last
  last=$(printf '%s\n' "$body" | LC_ALL=C awk 'NF { sub(/^[ \t]+/, ""); last=$0 } END { print last }')
  [ "$last" = "$reason" ] || fm_cancelled_refuse 'closed row does not record the cancellation reason'
}

fm_cancelled_verify_custody() {
  local custody_project=$1 worktree=$2 slot_path marker inventory lease owner owner_home
  if [ -z "$custody_project" ]; then
    # The endpoint validator has already bound this installation audit to
    # its own exact scratch path. The entire data directory is retained.
    [ "$(fm_backend_meta_exact_value "$META" installation_audit)" = 1 ]
    return
  fi
  if [ "$TREEHOUSE_PROJECT_LOCK_HELD" != 1 ] ||
     [ "$(fm_treehouse_project_lock_path "$custody_project")" != "$TREEHOUSE_PROJECT_LOCK" ] ||
     ! fm_treehouse_pool_slot "$custody_project" "$worktree"; then
    fm_cancelled_refuse 'recorded copy is not a verified pool slot under its project lock'
    return 1
  fi
  slot_path=$(CDPATH='' cd -- "$worktree" && pwd -P) || return 1
  fm_treehouse_slot_owner_state "$slot_path" "$ID" "$FM_HOME"
  marker=$(fm_treehouse_slot_owner_marker "$slot_path") || return 1
  if [ "$FM_TREEHOUSE_SLOT_OWNER" != other ] ||
     ! owner=$(fm_backend_meta_exact_value "$marker" task) ||
     ! owner_home=$(fm_backend_meta_exact_value "$marker" home) ||
     ! fm_task_id_path_safe "$owner" || [[ "$owner_home" != /* ]] ||
     [ ! -d "$owner_home" ]; then
    fm_cancelled_refuse 'pool copy does not have an unambiguous different owner claim'
    return 1
  fi
  # shellcheck source=bin/fm-worktree-archive-lib.sh
  . "$SCRIPT_DIR/fm-worktree-archive-lib.sh"
  if ! inventory=$(fm_archive_pool "$custody_project") ||
     ! lease=$(fm_archive_slot "$inventory" "$slot_path"); then
    fm_cancelled_refuse 'cannot verify pool lease inventory'
    return 1
  fi
  jq -e --arg holder "firstmate:$owner" '
    .status == "leased" and .lease_holder == $holder and
    (.lease_id | type == "string" and length > 0)
  ' >/dev/null <<< "$lease" || fm_cancelled_refuse 'pool lease does not match the other owner claim'
}

fm_cancelled_verify_endpoint() {
  local archived_park=$1 parked="$STATE/$ID.parked"
  if ! fm_cancelled_exists "$parked"; then parked=$archived_park; fi
  if fm_cancelled_exists "$parked" &&
     { [ -L "$parked" ] || ! fm_task_parking_confirmed "$parked" ||
       [ "$(fm_backend_meta_exact_value "$parked" spawn_gen)" != "$generation" ] ||
       [ "$(fm_backend_meta_exact_value "$parked" window)" != "$FM_BACKEND_VALIDATED_TARGET" ]; }; then
    fm_cancelled_refuse 'parking journal does not confirm this endpoint and generation'
    return 1
  fi
  fm_backend_source "$FM_BACKEND_VALIDATED_BACKEND" || return 1
  case "$FM_BACKEND_VALIDATED_BACKEND" in
    herdr) fm_backend_herdr_endpoint_confirmed_gone "$FM_BACKEND_VALIDATED_TARGET" ;;
    tmux)
      [ "$(fm_control_endpoint_absence_verdict tmux "$FM_BACKEND_VALIDATED_TARGET" "$META" "$parked")" = $'gone\t' ]
      ;;
    *) return 1 ;;
  esac
}

fm_retire_cancelled() {
  local generation='' reason archive
  local lock="$DATA/.work.lock"
  local active_meta=0
  if fm_cancelled_exists "$META"; then
    fm_backlog_meta_spawn_gen "$META" "$STATE" ||
      { fm_cancelled_refuse "$FM_BACKLOG_TRANSITION_ERROR"; return 1; }
    generation=$FM_BACKLOG_META_SPAWN_GEN
    active_meta=1
  fi
  if fm_cancelled_exists "$STATE/$ID.backlog-close"; then
    fm_cancelled_refuse 'an ordinary backlog teardown is already staged'
    return 1
  fi
  if [ "$active_meta" = 1 ]; then
    fm_cancelled_verify_live_record || return 1
  fi
  if ! fm_cancelled_exists "$lock"; then
    python3 "$SCRIPT_DIR/fm_work_lock.py" --wait-seconds 0 "$DATA" true || return 1
  fi
  # A child locks this inherited file description. The same shell that holds
  # the lifecycle locks keeps it open throughout the records transaction.
  [ ! -L "$lock" ] && [ -f "$lock" ] || return 1
  exec 9< "$lock" || return 1
  FM_WORK_OWNER_FD=9 python3 "$SCRIPT_DIR/fm_cancelled_retirement.py" lock "$DATA" || return 1
  reason=$(fm_cancelled_record verify) || return 1
  fm_cancelled_verify_row "$reason" || return 1
  if [ "$active_meta" = 0 ]; then
    archive=$(fm_cancelled_record repeat) || return 1
    printf 'cancelled retirement %s already complete (%s)\n' "$ID" "$archive"
    return 0
  fi

  archive=$(fm_cancelled_record prepare) || return 1
  fm_task_inbox_retire "$STATE" "$ID" ||
    { fm_cancelled_refuse 'could not archive the steering inbox'; return 1; }
  status_retire_presentation_task "$STATE" "$ID" "$archive/status.log" retry ||
    { fm_cancelled_refuse 'could not archive the status journal'; return 1; }
  fm_wake_queue_prune_task "$STATE" "$ID" || return 1
  rm -f -- "$STATE/$ID.turn-ended" "$STATE/$ID.progress" "$STATE/$ID.resume-reason" \
    "$(fm_wake_signal_seen_path "$STATE" "$STATE/$ID.turn-ended")" || return 1
  fm_cancelled_record finish || return 1
  # The final commit point. A repeat with no meta checks the durable receipt
  # against the current cancellation and never touches a newer incarnation.
  fm_backlog_atomic_transition remove "$META" "task record" "$STATE" || return 1
  printf 'cancelled retirement %s complete (%s/receipt.json)\n' "$ID" "$archive"
}

fm_cancelled_verify_live_record() {
  local project worktree journal status="$STATE/$ID.status"
  if [ "$(fm_backend_meta_exact_value "$META" kind)" != scout ] ||
     LC_ALL=C grep -Eq '^branch=.+|^archive_restore_intent=.+|^archive_source_released=0$' "$META"; then
    fm_cancelled_refuse 'requires a branchless scout without a worktree transaction'
    return 1
  fi
  fm_backend_validate_task_endpoint "$META" "$ID" || return 1
  if fm_cancelled_exists "$status" && { [ -L "$status" ] || [ ! -f "$status" ]; }; then
    fm_cancelled_refuse 'status journal is not a regular task record'
    return 1
  fi
  project=$(fm_backend_meta_exact_value "$META" project) || project=
  worktree=$(fm_backend_meta_exact_value "$META" worktree) || return 1
  fm_cancelled_verify_custody "$project" "$worktree" || return 1
  journal="$STATE/$ID.control-relaunch"
  if fm_cancelled_exists "$journal" &&
     { [ -L "$journal" ] || [ ! -f "$journal" ] ||
       [ "$(fm_backend_meta_exact_value "$journal" task)" != "$ID" ] ||
       [ "$(fm_backend_meta_exact_value "$journal" phase)" != complete ]; }; then
    fm_cancelled_refuse 'relaunch journal still records an incomplete or unknown operation'
    return 1
  fi
  if ! fm_cancelled_verify_endpoint "$DATA/$ID/cancelled-retirement/$generation/parked" ||
     ! python3 "$SCRIPT_DIR/fm-worker-processes.py" park-gone "$META"; then
    fm_cancelled_refuse 'cannot prove the recorded endpoint and worker scope are gone'
    return 1
  fi
  # A registered check has its own authority and may ring without task metadata.
  # Leave it to its owner before retiring the task.
  if fm_cancelled_exists "$STATE/$ID.check.sh"; then
    fm_cancelled_refuse 'a registered check must be retired first'
    return 1
  fi
}
