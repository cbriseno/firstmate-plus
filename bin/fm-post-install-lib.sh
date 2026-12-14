#!/usr/bin/env bash
# Bridge a verified local installation to one ordinary primary continuation.
# The merge owner records <task> <installed SHA> [next task] in state/.post-install-continuations.
# A declared service stages the exact task and head in .unverified before
# advancing the default ref with the task control lock held. Teardown preserves
# the owner of a landed .unverified record. A merge retry can verify that
# landing by its SHA even after either branch advances. Only a successful
# verifier promotes it to .pending, which is the only input to Stop.
# With no service declaration, the verified checkout itself is the installation.
# Stop keeps a chosen task until the checked primary action is resolved. The
# action owns the wake and its receipt. A confirmed wait keeps its last receipt.

fm_post_install_write() {  # <file> <line>
  local temp
  temp=$(mktemp "$STATE/.post-install-continuations/.receipt.XXXXXX") || return 1
  if ! printf '%s\n' "$2" > "$temp" || ! _fm_atomic_replace "$temp" "$1"; then
    rm -f -- "$temp"
    return 1
  fi
}

fm_post_install_service_path() {  # <task> <landed SHA>
  printf '%s/%s-%s.unverified\n' "$STATE/.post-install-continuations" "$1" "$2"
}

fm_post_install_landed_service_head() {  # <task> <project> <base-ref>; 1 none
  local record head
  for record in "$STATE/.post-install-continuations/$1-"*.unverified; do
    [ -f "$record" ] && [ ! -L "$record" ] || continue
    head=${record##*/}
    head=${head#"$1-"}
    head=${head%.unverified}
    [[ "$head" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] || continue
    # A failed or interrupted merge may have staged a head it never landed.
    # Only a definite ancestry rejection clears that record for teardown.
    git -C "$2" merge-base --is-ancestor "$head" "$3" 2>/dev/null || {
      [ "$?" -ne 1 ] || continue
    }
    printf '%s\n' "$head"
    return 0
  done
  return 1
}

fm_post_install_stage_service() {  # <task> <landed SHA>
  local folder="$STATE/.post-install-continuations"
  [ ! -L "$folder" ] && mkdir -p "$folder" || return 1
  fm_post_install_write "$(fm_post_install_service_path "$1" "$2")" "$1 $2"
}

fm_post_install_record() {  # <task> <installed SHA>
  local folder="$STATE/.post-install-continuations" service receipt
  [ ! -L "$folder" ] && mkdir -p "$folder" || return 1
  service=$(fm_post_install_service_path "$1" "$2")
  receipt="$folder/$1-$2.pending"
  if [ -f "$service" ] && [ ! -L "$service" ]; then
    _fm_atomic_replace "$service" "$receipt"
  else
    fm_post_install_write "$receipt" "$1 $2"
  fi
}

fm_post_install_candidate() {  # 0 next task; 1 verified wait; 2 unavailable verdict
  local task brief rc=0
  if fm_autodispatch_paused "$STATE"; then
    printf '%s\n' 'automatic dispatch is paused'
    return 1
  fi
  fm_primary_continuations_read || return 2
  # shellcheck source=/dev/null # The delivery owner is linted separately.
  . "$SCRIPT_DIR/fm-dod-lib.sh"
  for task in $FM_PRIMARY_QUEUED; do
    case "$task" in ''|[!A-Za-z0-9]*|*[!A-Za-z0-9._-]*) continue ;; esac
    [ ! -e "$STATE/$task.meta" ] && [ ! -L "$STATE/$task.meta" ] &&
      [ ! -e "$STATE/$task.parked" ] && [ ! -L "$STATE/$task.parked" ] || continue
    fm_general_pause_applies "$STATE" "$task" && continue
    brief="${FM_DATA_OVERRIDE:-$FM_HOME/data}/$task/brief.md"
    [ -f "$brief" ] && [ ! -L "$brief" ] || continue
    fm_brief_task_placeholders_present "$brief" && continue
    fm_brief_task_content_valid "$brief" || continue
    # The native order keeps its head when the live brief cannot be admitted.
    FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
      fm_run_timed 15 bash "$SCRIPT_DIR/fm-capacity.sh" --admit --task-brief "$brief" >/dev/null 2>&1 || rc=$?
    case "$rc" in
      0) printf '%s\n' "$task"; return 0 ;;
      75) printf 'ordinary admission deferred for %s\n' "$task"; return 1 ;;
      *) return 2 ;;
    esac
  done
  printf '%s\n' 'no eligible queued brief'
  return 1
}

# Only the Stop's verified primary can issue the continuation. A failed checked
# publication leaves the same task and action key available to the successor.
fm_post_install_stop() (
  local folder="$STATE/.post-install-continuations" pending task head candidate extra key rc=0
  local lock="$STATE/.post-install-continuation.lock" action published
  local staged=() unselected=()
  [ ! -L "$folder" ] || return 0
  fm_lock_try_acquire "$lock" || return 0
  trap 'fm_lock_release "$lock"' EXIT
  # shellcheck source=bin/fm-autodispatch-pause-lib.sh
  . "$SCRIPT_DIR/fm-autodispatch-pause-lib.sh"
  # Recover a selected continuation before later installations can select
  # the same task and open a second action.
  for pending in "$folder"/*.pending; do
    [ -f "$pending" ] && [ ! -L "$pending" ] || continue
    IFS=' ' read -r task head candidate extra < "$pending" || continue
    if [ -n "$candidate" ]; then
      staged+=("$pending")
    else
      unselected+=("$pending")
    fi
  done
  for pending in ${staged[@]+"${staged[@]}"} ${unselected[@]+"${unselected[@]}"}; do
    IFS=' ' read -r task head candidate extra < "$pending" || continue
    case "$task" in ''|[!A-Za-z0-9]*|*[!A-Za-z0-9._-]*) continue ;; esac
    [[ "$head" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] && [ -z "$extra" ] || continue
    # Existing admitted-lane actions already own their orders and generation.
    if [ -z "$candidate" ]; then
      for action in "$STATE"/primary-actions/*/admitted-*; do
        [ -f "$action" ] && [ -f "${action%/*}/.check-published-${action##*/}" ] || continue
        local lane=${action%/*}
        fm_task_notice_paused "${lane##*/}" && continue
        fm_session_lock_owned_by_self "$STATE" || return 0
        printf 'Local installation %s is verified. Continue the existing admitted-lane action %s and verify first work before stopping.\n' "$head" "${action##*/}" >&2
        return 2
      done
      rc=0
      candidate=$(fm_post_install_candidate) || rc=$?
      fm_session_lock_owned_by_self "$STATE" || return 0
      case "$rc" in
        0)
          if ! fm_post_install_write "$pending" "$task $head $candidate"; then
            printf 'Local installation %s is verified. The selected continuation could not be saved; retry before stopping.\n' "$head" >&2
            return 2
          fi ;;
        1)
          fm_post_install_write "$STATE/.post-install-wait" "$task $head $candidate" || return 0
          rm -f -- "$pending" || return 0
          continue ;;
        *) printf 'Local installation %s is verified. Check native work continuations and admission before stopping; the eligibility read was unavailable.\n' "$head" >&2; return 2 ;;
      esac
    fi
    case "$candidate" in ''|[!A-Za-z0-9]*|*[!A-Za-z0-9_.-]*) continue ;; esac
    key="after-install-$task-$head"
    fm_session_lock_owned_by_self "$STATE" || return 0
    action="$STATE/primary-actions/$candidate/$key"
    published="${action%/*}/.check-published-$key"
    if [ ! -f "$published" ]; then
      if [ ! -f "$action" ] && [ -f "$STATE/$candidate.meta" ]; then
        rm -f -- "$pending" || return 0
        continue
      fi
      if fm_task_notice_paused "$candidate" || fm_autodispatch_paused "$STATE"; then continue; fi
      if ! FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
        fm_run_timed 15 bash "$SCRIPT_DIR/fm-primary-action.sh" open "$candidate" "$key" \
        "Verified local installation $head. Recheck $candidate. Use its saved replay if present, otherwise ordinary dispatch. Verify first work or record the impediment." --require-check; then
        printf 'The continuation after installation %s is still pending. Retry its checked publication before stopping.\n' "$head" >&2
        return 2
      fi
    fi
    # The publication proof survives resolution. Only the proof together with
    # the absence of the open action lets Stop retire this receipt.
    if [ ! -f "$action" ]; then
      rm -f -- "$pending" || return 0
      continue
    fi
    if fm_task_notice_paused "$candidate" || fm_autodispatch_paused "$STATE"; then continue; fi
    printf 'Local installation %s is verified. Handle primary action %s for %s through ordinary dispatch. Resolve it after verifying first work or recording a verified impediment.\n' "$head" "$key" "$candidate" >&2
    return 2
  done
  return 0
)
