#!/usr/bin/env bash
# Spawn rollback and cleanup, sourced by fm-spawn.sh.

spawn_failure_notice() {  # <exit code>
  local status=$1 key message rc=0
  case "$status" in 0|75|76|77|78) return 0 ;; esac
  # Automatic dispatch and control retain their own retry or relay verdict.
  [ "${FM_AUTODISPATCH:-0}" != 1 ] && [ -z "${FM_CONTROL_RELAUNCH_TX:-}" ] &&
    [ -n "$SPAWN_NOTICE_ID" ] || return 0
  key="spawn-failed-$SPAWN_NOTICE_ID-$status"
  message="check: launch of $SPAWN_NOTICE_ID failed (exit $status). Inspect its command output and task state before retrying."
  fm_lock_acquire_wait_max "$FM_WAKE_QUEUE_LOCK" 5 || return 1
  if ! fm_wake_queued_carries_locked check "$key"; then
    fm_wake_append_locked check "$key" "$message" || rc=$?
  fi
  fm_lock_release "$FM_WAKE_QUEUE_LOCK" || return 1
  return "$rc"
}

spawn_finish() {
  local result=$1
  trap - EXIT
  if [ "$SPAWN_CLEANUP_READY" = 1 ]; then
    spawn_abort_cleanup "$result" || result=$?
  fi
  fm_diag_flow_end "$result" 2>/dev/null || :
  spawn_failure_notice "$result" ||
    printf 'warning: could not queue the failed launch notice for %s\n' "$SPAWN_NOTICE_ID" >&2
  exit "$result"
}

spawn_fresh_commit_rollback() {
  # Delivery may have started a worker; its original ownership is the only
  # safe handle for reconciliation while the endpoint remains open or unknown.
  if [ "$SPAWN_LAUNCH_SENT" = 1 ] && [ "$SPAWN_ENDPOINT_CLOSED" != 1 ]; then
    SPAWN_FRESH_COMMIT_PENDING=0
    echo "error: task $ID may be running at endpoint $T with local copy $WT; its original record at $STATE/$ID.meta and generation are retained. Reconcile this same worker and backlog before retrying; do not spawn a duplicate" >&2
    return 0
  fi
  if fm_backlog_atomic_transition rollback "$STATE/$ID.meta" \
    "$FM_ROOT/bin/fm-busy-event.sh" "$STATE" "$ID" "${BUSY_GEN:-}"; then
    SPAWN_FRESH_COMMIT_PENDING=0
    return 0
  fi
  echo "error: $FM_BACKLOG_TRANSITION_ERROR" >&2
  return 1
}

# A pool return may reset its checkout. Retain any edits and detach the saved
# ref first so a failed dispatch cannot reset the branch it just resumed.
spawn_release_preserved_copy() {
  local dirty branch
  [ -n "${SAVED_BRANCH:-}" ] || return 0
  dirty=$(git -C "$WT" status --porcelain --untracked-files=all) || return 1
  [ -z "$dirty" ] || return 1
  branch=$(git -C "$WT" symbolic-ref -q HEAD) || branch=
  [ -n "$branch" ] || return 0
  [ "$branch" = "refs/heads/$SAVED_BRANCH" ] &&
    git -C "$WT" switch --quiet --detach --no-overwrite-ignore
}

spawn_abort_cleanup() {
  local status=${1:-$?}
  [ -z "${BRIEF_DRAFT:-}" ] || rm -f -- "$BRIEF_DRAFT"
  [ -z "${BRIEF_SOURCE_DRAFT:-}" ] || rm -f -- "$BRIEF_SOURCE_DRAFT"
  if [ -n "${SPAWN_LAUNCH_ATTEMPT:-}" ] && [ -f "$SPAWN_LAUNCH_ATTEMPT" ]; then
    SPAWN_LAUNCH_SENT=1
    if grep -Fxq committed "$SPAWN_LAUNCH_ATTEMPT"; then
      SPAWN_FRESH_COMMIT_PENDING=0
    fi
    rm -f -- "$SPAWN_LAUNCH_ATTEMPT"
  fi
  if [ "$RELAUNCH_REPLACEMENT_PENDING" = 1 ] &&
    [ "$SPAWN_META_PUBLISH_STARTED" = 1 ] &&
    [ -n "$SPAWN_META_TMP" ] &&
    [ ! -e "$SPAWN_META_TMP" ] &&
    [ ! -L "$SPAWN_META_TMP" ]; then
    RELAUNCH_REPLACEMENT_PENDING=0
  fi
  if [ "$RELAUNCH_REPLACEMENT_PENDING" = 1 ]; then
    RELAUNCH_REPLACEMENT_PENDING=0
    if ! clear_relaunch_harness_wiring \
      "$RELAUNCH_REPLACEMENT_HARNESS" \
      "$RELAUNCH_REPLACEMENT_WT" \
      "$RELAUNCH_REPLACEMENT_STATE" \
      "$ID" \
      "$KIND"; then
      echo "warning: could not remove replacement wiring after aborted relaunch of $ID" >&2
    fi
    if [ -n "$RELAUNCH_REPLACEMENT_BUSY_GEN" ]; then
      if ! "$FM_ROOT/bin/fm-busy-event.sh" retire \
        "$RELAUNCH_REPLACEMENT_STATE" "$ID" \
        --gen "$RELAUNCH_REPLACEMENT_BUSY_GEN"; then
        echo "warning: could not retire replacement busy generation after aborted relaunch of $ID" >&2
      fi
    fi
  fi
  if [ "$HERDR_PROJECTION_ABORT_CLEANUP" = 1 ] &&
    [ "$HERDR_PRESENTATION_ORDER_LOCK_HELD" != 1 ]; then
    if ! spawn_herdr_presentation_order_lock_acquire "${HERDR_PROJECTION_ABORT_SESSION:-}"; then
      echo "warning: herdr presentation focus lock unavailable; retaining the projection journal and refusing concurrent abort cleanup" >&2
      HERDR_PROJECTION_ABORT_CLEANUP=0
    fi
  fi
  if [ "$HERDR_PROJECTION_ABORT_CLEANUP" = 1 ]; then
    HERDR_PROJECTION_ABORT_CLEANUP=0
    fm_backend_herdr_projection_cleanup_exact \
      "$HERDR_PROJECTION_ABORT_SESSION" \
      "$HERDR_PROJECTION_ABORT_TASK_PANE" \
      "$HERDR_PROJECTION_ABORT_SEEDED_PANE" || true
  fi
  if [ "$HERDR_PRESENTATION_ORDER_LOCK_HELD" = 1 ]; then
    HERDR_PRESENTATION_ORDER_LOCK_HELD=0
    fm_lock_release "$HERDR_PRESENTATION_ORDER_LOCK" || true
  fi
  if [ "$SPAWN_TASK_LOCK_HELD" = 1 ]; then
    SPAWN_TASK_LOCK_HELD=0
    fm_lock_release "$SPAWN_TASK_LOCK" || true
  fi
  if [ "$SPAWN_FRESH_COMMIT_PENDING" = 1 ]; then
    if ! spawn_fresh_commit_rollback; then
      status=1
    fi
  fi
  # An endpoint this attempt created, before any agent was launched into it
  # and while no published record names it, is only a shell this attempt
  # owns: close that exact endpoint so a failed spawn leaves no orphan pane.
  if [ "$status" -ne 0 ] && [ "$SPAWN_ENDPOINT_CREATED" = 1 ] &&
    [ "$SPAWN_LAUNCH_SENT" = 0 ] && [ -n "${T:-}" ] &&
    { [ "${RELAUNCH:-0}" -eq 1 ] || { [ ! -e "$STATE/$ID.meta" ] && [ ! -L "$STATE/$ID.meta" ]; }; }; then
    SPAWN_ENDPOINT_CREATED=0
    if fm_backend_kill "$BACKEND" "$T" "" "fm-$ID" >/dev/null 2>&1; then
      SPAWN_ENDPOINT_CLOSED=1
      echo "cleanup: closed endpoint $T that this failed spawn created" >&2
    else
      echo "warning: endpoint $T that this failed spawn created could not be closed; close it by hand" >&2
    fi
  fi
  if [ "$SPAWN_META_LOCK_HELD" = 1 ]; then
    SPAWN_META_LOCK_HELD=0
    fm_lock_release "$SPAWN_META_LOCK" || true
  fi
  # A spawn that aborts after claiming its slot but before its record survives
  # must not leave a claim naming a task no record describes. The release is a
  # read-then-remove, so it runs only while the project lock that wrote the
  # claim is still held (aborts before metadata publication); a later abort has
  # already released that lock and leaves the claim for reconciliation.
  # The release never removes another task's claim.
  if [ "$SPAWN_SLOT_LEASED" = 1 ] && [ "$SPAWN_TREEHOUSE_PROJECT_LOCK_HELD" = 1 ] &&
    [ "$SPAWN_ENDPOINT_CLOSED" = 1 ] && [ ! -e "$STATE/$ID.meta" ] && [ ! -L "$STATE/$ID.meta" ]; then
    if spawn_release_preserved_copy &&
      (cd "$PROJ_ABS" && treehouse return --force --if-lease-holder "firstmate:$ID" "$WT") >/dev/null; then
      SPAWN_SLOT_LEASED=0
    else
      echo "warning: could not release the failed spawn's reserved slot $WT" >&2
    fi
  fi
  if [ "$SPAWN_SLOT_CLAIMED" = 1 ] && [ "$SPAWN_SLOT_LEASED" = 0 ] && [ -n "${WT:-}" ] &&
    [ ! -e "$STATE/$ID.meta" ] && [ ! -L "$STATE/$ID.meta" ] &&
    fm_treehouse_pool_slot "$PROJ_ABS" "$WT"; then
    SPAWN_SLOT_CLAIMED=0
    if [ "$SPAWN_TREEHOUSE_PROJECT_LOCK_HELD" = 1 ]; then
      fm_treehouse_slot_owner_release "$WT" "$ID" || true
    else
      echo "warning: leaving task $ID's slot claim on $WT in place; reconcile the claim before reuse because the Treehouse project lock is no longer held" >&2
    fi
  fi
  if [ "$SPAWN_TREEHOUSE_PROJECT_LOCK_HELD" = 1 ]; then
    SPAWN_TREEHOUSE_PROJECT_LOCK_HELD=0
    fm_lock_release "$SPAWN_TREEHOUSE_PROJECT_LOCK" || true
  fi
  if [ "$SPAWN_TASK_SET_LOCK_HELD" = 1 ]; then
    SPAWN_TASK_SET_LOCK_HELD=0
    fm_lock_release "$SPAWN_TASK_SET_LOCK" || true
  fi
  if [ "$SPAWN_CONTROL_LOCK_HELD" = 1 ]; then
    SPAWN_CONTROL_LOCK_HELD=0
    fm_lock_release "$SPAWN_CONTROL_LOCK" || true
  fi
  [ -z "$SPAWN_META_TMP" ] || rm -f "$SPAWN_META_TMP" 2>/dev/null || true
  if [ "$CONFIG_INHERIT_LOCK_HELD" = 1 ]; then
    CONFIG_INHERIT_LOCK_HELD=0
    fm_lock_release "$CONFIG_INHERIT_LOCK" || true
  fi
  # The per-id spawn lock is retaken so a concurrent spawn of the same id, which
  # reinstalls this strip dir, is never undone. A launched agent whose endpoint
  # was not closed may still be committing, so it keeps its strip.
  if [ "$status" -ne 0 ] && [ -n "$GIT_HOOKS_DIR" ] &&
    { [ "$SPAWN_LAUNCH_SENT" = 0 ] || [ "$SPAWN_ENDPOINT_CLOSED" = 1 ]; } &&
    fm_lock_try_acquire "$SPAWN_TASK_LOCK"; then
    if [ ! -e "$STATE/$ID.meta" ] && [ ! -L "$STATE/$ID.meta" ]; then
      chmod u+w "$GIT_HOOKS_DIR" 2>/dev/null || true
      rm -rf "$GIT_HOOKS_DIR" 2>/dev/null || true
    fi
    fm_lock_release "$SPAWN_TASK_LOCK" || true
  fi
  # Keep the refusal visible after endpoint cleanup.
  if [ -n "${SPAWN_TREEHOUSE_REFUSAL:-}" ]; then
    printf '%s\n' "$SPAWN_TREEHOUSE_REFUSAL" >&2
  fi
  return "$status"
}
