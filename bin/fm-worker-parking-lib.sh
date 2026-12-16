#!/usr/bin/env bash
# Idle-worker park/resume mechanics sourced only by fm-control.sh under its
# per-task lifecycle lock. The parked file copies launch fields from metadata,
# plus park_phase, park_wait and (tmux only) park_tmux_socket. Archived
# copies are restored through fm-worktree-archive-lib.sh before relaunch.
# A failed stop/close retains phase=stopping for the next park or resume.
# Resume clears the parked file only after the replacement is confirmed alive.
# A relay blocked on plan alignment retains its handoff and the refused
# generation. Resume rechecks native dispatch and starts a fresh conversation.
# Globals below belong to the sourcing control command.
# shellcheck disable=SC2034,SC2153

# Bash 3.2 uses the portable clock for quota checks on park and resume.
# shellcheck source=bin/fm-platform-lib.sh
. "$SCRIPT_DIR/fm-platform-lib.sh"
# shellcheck source=bin/fm-quota-axi-lib.sh
. "$SCRIPT_DIR/fm-quota-axi-lib.sh"
# shellcheck source=bin/fm-worktree-archive-lib.sh
. "$SCRIPT_DIR/fm-worktree-archive-lib.sh"
# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"
# shellcheck source=bin/fm-dispatch-wait-lib.sh
. "$SCRIPT_DIR/fm-dispatch-wait-lib.sh"
# shellcheck source=bin/fm-dispatch-matrix-lib.sh
. "$SCRIPT_DIR/fm-dispatch-matrix-lib.sh"

park_record_matches_worker() {
  local saved=$1 generation
  generation=$(fm_meta_get "$META" spawn_gen)
  [ -n "$generation" ] && [ "$(fm_meta_get "$saved" spawn_gen)" = "$generation" ] &&
    [ "$(fm_meta_get "$saved" window)" = "$T" ] &&
    [ "$(fm_meta_get "$saved" worktree)" = "$WT" ]
}

relay_plan_refused() {
  [ -n "$RELAY_GENERATION" ] &&
    [ "$FM_BACKLOG_DISPATCH_WAIT:$FM_BACKLOG_DISPATCH_FACT" = permission:work-plan-alignment ]
}

park_relay_alignment() {
  # The decision belongs to the primary even if the worker has another wait.
  local key="primary-wait-relay-$RELAY_GENERATION" check="work dispatch-check --task $ID --relaunch"
  bash "$SCRIPT_DIR/fm-primary-action.sh" open "$ID" "$key" \
    "Review the relay task against the current plan using work plan.status and work plan.review. Resume once $check allows dispatch." \
    --require-check >&2 || return 1
  # The spawner can refuse before taking over a projected relaunch's lock.
  # Parking closes the pane through the backend's own presentation lock.
  release_relaunch_presentation || return 1
  do_park "$RELAY_GENERATION" >&2 || return $?
  printf 'relay-parked %s\n' "$ID"
}

relay_blocked_refused() {
  [ -n "$RELAY_GENERATION" ] &&
    [ "$FM_BACKLOG_DISPATCH_WAIT:$FM_BACKLOG_DISPATCH_FACT" = dependency:backlog-prerequisite ]
}

# A relay whose row has open blockers parks the worker that waits on them; the
# watcher resumes it once the row is a ready continuation again. On 10 Dec such
# a relay failed every half hour for two hours, its pane idle.
park_relay_blocked() {
  release_relaunch_presentation || return 1
  do_park >&2 || return $?
  printf 'relay-parked %s backlog-blocked\n' "$ID"
}

park_backlog_blockers() {  # <out-var>: the open blockers of this task's backlog row
  local shown line blocked=0 list=''
  shown=$(FM_HOME="$FM_HOME" bash "$SCRIPT_DIR/fm-tasks-axi.sh" show "$ID" 2>/dev/null) || return 1
  while IFS= read -r line; do
    case "$line" in
      '  blocked: yes') blocked=1 ;;
      '  blocked_by: '*) list=${line#  blocked_by: } ;;
    esac
  done <<< "$shown"
  [ "$blocked" = 1 ] && [ -n "$list" ] && [ "$list" != none ] || return 1
  printf -v "$1" '%s' "$list"
}

park_stop_jobs() {
  [ -d "$STATE/$ID.jobs" ] || return 0
  local receipt="$STATE/$ID.parked"
  if [ "$(fm_meta_get "$receipt" park_keep_jobs)" = 1 ]; then
    sed 's/^park_keep_jobs=1$/park_keep_jobs=0/' "$receipt" > "$receipt.tmp" && mv -f "$receipt.tmp" "$receipt" || return 1
  fi
  python3 "$SCRIPT_DIR/fm-task-job.py" --stop "$STATE" "$ID" "$1"
}

park_cancel_copy_tests() {
  [ -n "$WT" ] && [ -f "$WT/bin/fm-test-run.sh" ] || return 0
  bash "$SCRIPT_DIR/fm-test-run.sh" --cancel-copy "$WT"
}

do_park() {
  fm_diag_flow_step park-check 2>/dev/null || :
  local pending job wait_line current_wait state verdict process_check socket='' park_cause='' saved="$STATE/$ID.parked"
  local quota_episode quota_balance park_wait relay_generation=${1:-} saved_relay_generation phase
  local PARK_WHEN_IDLE=$PARK_WHEN_IDLE emergency=${FM_GENERAL_PAUSE_EPOCH:-} stop_status=0 job_stop_reason=park keep_job=0
  # do_exit_agent rechecks this occurrence before sending input.
  local park_failure='' failure busy_gen='' verb=''
  case "$KIND" in ship|scout|host) ;; *) die 'parking applies to task workers only' ;; esac
  # shellcheck source=bin/fm-classify-lib.sh
  . "$SCRIPT_DIR/fm-classify-lib.sh"
  if [ -n "$emergency" ]; then
    # Serialize a directed order with the entire stop, including the checkpoint.
    fm_lock_acquire_wait_max "$STATE/.pause-order-$ID.lock" 280 || die 'task pause order is busy'
    PAUSE_ORDER_LOCK="$STATE/.pause-order-$ID.lock"
  fi
  wait_line=$(status_current_line "$STATE/$ID.status" "$KIND")
  park_wait=$wait_line
  fm_meta_get "$saved" park_phase phase
  fm_meta_get "$saved" park_relay_generation saved_relay_generation
  if [ "$phase" = stopping ] && ! park_record_matches_worker "$saved"; then
    # An explicit general pause can checkpoint its current worker afresh.
    [ -n "$emergency" ] || die 'incomplete park belongs to a different or unverified worker'
    phase=
  fi
  # The general pause (bin/fm-pause-general.sh) is itself the wait condition.
  if [ "$phase" = stopping ]; then
    fm_meta_get "$saved" park_cause park_cause
    [ "$park_cause" != work-plan-alignment ] || PARK_WHEN_IDLE=1
  elif [ -n "$relay_generation" ] || [ -n "$saved_relay_generation" ]; then
    park_cause=work-plan-alignment
    relay_generation=${relay_generation:-$saved_relay_generation}
    park_wait="Current plan alignment permits work dispatch-check --task $ID --relaunch."
    PARK_WHEN_IDLE=1
  elif fm_general_pause_applies "$STATE" "$ID"; then
    park_cause=general-pause
  elif [ "$PARK_WHEN_IDLE" = 1 ] && [ "${FM_PARK_CODEX_WEEKLY:-}" = codex-weekly-quota ] && [ ! -f "$saved" ]; then
    [ "$(fm_control_harness_family "$RECORDED_HARNESS")" = codex ] &&
      [ -n "${FM_PARK_WATCH_PID:-}" ] || return 75
    # shellcheck source=bin/fm-dispatch-wait-lib.sh
    . "$SCRIPT_DIR/fm-dispatch-wait-lib.sh"
    fm_codex_weekly_is "$STATE" low || return 75
    # A resume must have an eligible durable backlog row to return to.
    control_backlog_preflight && [[ "$BACKLOG_ROW_STATE" = in_flight\ * ]] || return 75
    park_cause=codex-weekly-quota
    quota_episode=$FM_CODEX_WEEKLY_EPISODE quota_balance=$FM_CODEX_WEEKLY_BALANCE
  elif [ "$PARK_WHEN_IDLE" = 1 ] && [ -n "${FM_LOAD_SAFE_POINT:-}" ] &&
       [[ "$wait_line" == paused*"[key=safe-point-$FM_LOAD_SAFE_POINT]"* ]]; then
    park_cause=machine-memory
  elif [ "$PARK_WHEN_IDLE" = 1 ] && [ -n "${FM_PARK_REVIEWED_IDLE:-}" ] &&
       [ "$(cat "$STATE/.idle-reviewed-$ID" 2>/dev/null)" = "$FM_PARK_REVIEWED_IDLE" ] &&
       [ "$(python3 "$SCRIPT_DIR/fm-worker-message.py" idle-revision "$STATE" "$ID" 2>/dev/null)" = "$FM_PARK_REVIEWED_IDLE" ]; then
    # Firstmate reviewed this exact completed turn and nothing changed since:
    # activities left open are not running work, and a steer resumes it.
    park_cause=reviewed-idle
  else
    park_cause=$(fm_meta_get "$saved" park_cause)
    fm_meta_get "$saved" park_quota_episode quota_episode
    fm_meta_get "$saved" park_quota_balance quota_balance
  fi
  if [ "$park_cause" = codex-provider-error ] && [ -z "$emergency" ]; then
    PARK_WHEN_IDLE=1
    fm_meta_get "$saved" park_failure park_failure
    [ -n "$park_failure" ] || die 'park receipt is missing the verified Codex failure'
  fi
  if [ -n "$emergency" ]; then
    fm_general_pause_applies "$STATE" "$ID" && [ "$(head -n 1 "$STATE/.pause-general")" = "$emergency" ] || return 0
  fi
  if [ "$PARK_WHEN_IDLE" = 1 ] && [ "$phase" != stopping ] && [ -z "$park_cause" ]; then
    status_worker_park_line "$STATE/$ID.status" "$wait_line" park_wait
    [ -z "${FM_PARK_WAIT_JOB:-}" ] || [ "$park_wait" = "$FM_PARK_WAIT_JOB" ] ||
      die 'durable job wait changed before parking; retry the current task'
  fi
  if fm_general_pause_applies "$STATE" "$ID"; then
    job_stop_reason=general-pause
  elif [ "$PARK_WHEN_IDLE" = 1 ] && [ -z "$park_cause" ]; then
    # A verified job wait retires the conversation while the job runs.
    if { [ -f "$saved" ] && [ "$(fm_meta_get "$saved" park_keep_jobs)" = 1 ]; } ||
       status_is_own_job_wait "$park_wait" ||
       { [ -n "${FM_PARK_WAIT_JOB:-}" ] && [ "$park_wait" = "$FM_PARK_WAIT_JOB" ]; }; then
      keep_job=1
    fi
  fi
  if [ "$phase" != stopping ] && [ -z "$park_cause" ] &&
     ! status_worker_wait_can_park "$STATE/$ID.status" "$park_wait" "$PARK_WHEN_IDLE"; then
    # Native turn failure or an open backlog prerequisite can attest why a
    # worker without a usable declaration may park.
    if [ "$HARNESS" = codex ] && ! fm_general_pause_applies "$STATE" "$ID" &&
      failure=$(fm_busy_turn_failure "$META" "$ID" "$STATE"); then
      PARK_WHEN_IDLE=1
      park_failure=${failure%%$'\t'*}
      park_cause=codex-provider-error
      park_wait="Codex turn failed (${failure#*$'\t'}). Review the failure before resuming."
    elif [ "$PARK_WHEN_IDLE" = 0 ] && park_backlog_blockers park_wait; then
      park_cause=backlog-blocked
      park_wait="Open backlog blockers: $park_wait. The watcher resumes this worker once its backlog row is ready again."
    else
      die 'parking requires a result, a blocker, a decision, a pause with an observable condition or a verified Codex turn failure'
    fi
  fi
  state=$(agent_state)
  if [ -z "$WT" ]; then
    # An archived identity can certify absence only. Never stop a live
    # endpoint or touch the previous path, even with a matching journal.
    if [ -z "$emergency" ] || [ "$phase" != parked ] || [ "$state" != missing ] ||
      [ "$(fm_backend_meta_exact_value "$META" archive_source_released)" != 1 ] ||
      ! fm_archive_read_checkpoint "$META" "$(fm_backend_meta_exact_value "$META" project)"; then
      die 'cannot confirm a released archive and an absent parked worker'
    fi
  fi
  if [ "$BACKEND" = tmux ] && { [ "$phase" = stopping ] || { [ "$state" = missing ] && ! fm_task_parking_confirmed "$saved"; }; }; then
    fm_meta_get "$saved" park_tmux_socket socket
    [ -n "$socket" ] && [ "$(tmux display-message -p '#{socket_path}' 2>/dev/null)" = "$socket" ] ||
      die 'cannot finish parking from a different tmux socket'
  fi
  if [ "$state" = missing ] && fm_task_parking_confirmed "$saved"; then
    [ "$(fm_control_endpoint_absence_verdict "$BACKEND" "$T" "$META")" = $'gone\t' ] || die 'cannot prove parked endpoint is gone'
    if [ "$keep_job" = 0 ]; then
      park_stop_jobs "$job_stop_reason" || return 1
      park_cancel_copy_tests || return 1
    fi
    python3 "$SCRIPT_DIR/fm-worker-processes.py" cleanup-meta "$META" --stop-tests || return 1
    if [ -n "$emergency" ]; then printf 'park_jobs_stopped_epoch=%s\n' "$emergency" >> "$saved"; fi
    [ -z "$emergency" ] || printf 'park_pause_epoch=%s\n' "$emergency" >> "$saved"
    echo "already-parked $ID"
    return
  fi
  case "$state" in
    dead) ;;
    alive)
      if [ -z "$emergency" ] && [ -z "$park_failure" ]; then
        verdict=$(busy_verdict)
        case "$PARK_WHEN_IDLE:$verdict" in
          1:idle*|0:*) ;;
          *) die "task $ID is not positively idle ($verdict); retry park once it is" ;;
        esac
        case "$verdict" in
          idle*) ;;
          'busy fm-spawn') echo "warning: $ID has only an unconfirmed launch seed; parking relies on Firstmate's verified operation-complete safe point" >&2 ;;
          busy*) die "task $ID is busy; retry park after its operation finishes" ;;
          *) echo "warning: $ID activity is unknown; parking relies on Firstmate's verified operation-complete safe point" >&2 ;;
        esac
      fi
      ;;
    missing)
      [ -f "$saved" ] || [ -n "$emergency" ] || { [ "$BACKEND" = herdr ] && [ -n "$relay_generation" ]; } ||
        die 'cannot park an endpoint whose ownership is unproven'
      if [ "$BACKEND" != tmux ]; then
        [ "$(fm_control_endpoint_absence_verdict "$BACKEND" "$T" "$META")" = $'gone\t' ] \
          || die 'cannot prove the parked endpoint is gone'
      fi
      ;;
    *) die "cannot park an endpoint in state $state" ;;
  esac
  PARK_META_LOCK=$(fm_meta_lock_path "$META") || return 1
  if [ -n "${FM_PARK_WATCH_PID:-}" ]; then
    fm_lock_acquire_wait_max "$PARK_META_LOCK" 120 &&
      fm_control_watch_owns_retirement "$ID" "$FM_PARK_WATCH_PID" "${FM_PARK_WATCH_IDENTITY:-}" "${FM_PARK_WATCH_GEN:-}" || return 75
  else
    fm_lock_acquire_wait "$PARK_META_LOCK" || die 'task metadata is busy; retry park'
  fi
  if [ "$phase" = stopping ] && [ "$state" = alive ] &&
     [ -z "$emergency" ] && [ "$park_cause" != codex-weekly-quota ] &&
     compgen -G "$STATE/$ID.inbox/*.msg" >/dev/null; then
    # A directed resume can keep the live worker. For a dead worker, finish
    # the stop so the saved inbox can be delivered through ordinary resume.
    return 75
  fi
  if [ "$PARK_WHEN_IDLE" = 1 ] && [ -z "$emergency" ] && [ ! -f "$saved" ]; then
    [ "$(status_current_line "$STATE/$ID.status" "$KIND")" = "$wait_line" ] ||
      die 'worker declaration changed while parking; retry the current task'
    # The request owns this launch from publication through handoff.
    # There may be no relay-ready file or control attempt yet. A blank
    # request from a failed send alone does not pin the worker.
    status_line_verb "$wait_line" verb
    if { [ "$verb" = resolved ] && [ -z "$park_cause" ]; } || [ "$park_cause" = reviewed-idle ]; then
      fm_meta_get "$META" busy_gen busy_gen
      if [[ "$busy_gen" =~ ^[a-zA-Z0-9._-]+$ ]] && [ -f "$DATA/$ID/relay-request-$busy_gen" ] &&
         { [ -s "$DATA/$ID/relay-request-$busy_gen" ] || [ -s "$DATA/$ID/relay-note-$busy_gen.md" ]; }; then
        echo "deferred: the pending context relay owns the next turn for $ID" >&2
        return 75
      fi
    fi
    if [ -z "$park_cause" ]; then
      status_worker_park_line "$STATE/$ID.status" "$wait_line" current_wait
      [ "$current_wait" = "$park_wait" ] ||
        die 'durable job wait changed while parking; retry the current task'
      status_worker_wait_can_park "$STATE/$ID.status" "$park_wait" "$PARK_WHEN_IDLE" ||
        die 'worker still has an unfinished assignment; retry after its verified wait'
    fi
  fi
  if [ "$PARK_WHEN_IDLE" = 1 ] && [ -z "$emergency" ] &&
    { [ ! -f "$saved" ] || { [ -n "$park_failure" ] && [ "$state" = alive ]; }; }; then
    case "$wait_line" in *'[wait-pid='*) die 'worker still owns a pending process' ;; esac
    for job in "$STATE/$ID.jobs"/*.json; do
      [ -f "$job" ] || continue
      # Control already verified the current job set under the lock.
      status_is_own_job_wait "$park_wait" && break
      fm_wait_job_declared "$wait_line" "$job" && continue
      fm_task_job_parks_beside "$wait_line" "$job" && continue
      fm_task_job_quiescent "$job" ||
        die 'worker still owns a pending job'
    done
  fi
  # A steer that arrived before this lock must be read before closing its pane.
  if [ ! -f "$saved" ] && [ -z "$emergency" ]; then
    for pending in "$STATE/$ID.inbox"/*.msg; do
      [ ! -f "$pending" ] || die 'task has pending steering; let the worker read it before parking'
    done
  fi
  # Emergency parking records the last progress without making shutdown
  # depend on an intact checkout. Resume validates the checkout before launch.
  [ "$phase" = stopping ] || [ -n "$emergency" ] || safe_checkpoint
  if [ "$PARK_WHEN_IDLE" = 1 ]; then
    process_check=park-safe
    case "$state" in missing|dead) process_check=park-gone ;; esac
    python3 "$SCRIPT_DIR/fm-worker-processes.py" "$process_check" "$META" \
      || die 'worker process scope has active or unverified work; retry park when it is clear'
  fi
  if [ "$phase" != stopping ]; then
    if [ -n "$park_failure" ] && [ "$state" = alive ]; then
      failure=$(fm_busy_turn_failure "$META" "$ID" "$STATE") &&
        [ "${failure%%$'\t'*}" = "$park_failure" ] ||
        die 'the verified Codex failure changed while parking; inspect the current turn'
    fi
    fm_diag_flow_step checkpoint 2>/dev/null || :
    park_save_checkpoint "$saved" "$park_cause" "$park_wait" "$relay_generation" \
      "${quota_episode:-}" "${quota_balance:-}" "$park_failure" "$keep_job" || return $?
  fi
  fm_lock_release "$PARK_META_LOCK" || return 1
  PARK_META_LOCK=
  # Record the pause before copy-based cancellation can finish a job's own
  # test runner and make its wrapper report an ordinary failure.
  fm_diag_flow_step stop-jobs 2>/dev/null || :
  if [ "$keep_job" = 0 ]; then
    park_stop_jobs "$job_stop_reason" || stop_status=1
    park_cancel_copy_tests || stop_status=1
  fi
  fm_diag_flow_step stop-agent 2>/dev/null || :
  if [ -n "$emergency" ] && [ -n "$(fm_meta_get "$META" process_scope)" ]; then
    # After the existing progress is saved, close the verified process scope.
    # This also reaches work detached from the pane on Linux and macOS.
    python3 "$SCRIPT_DIR/fm-worker-processes.py" cleanup-meta "$META" --stop-tests || return 1
  elif [ "$state" != missing ]; then
    do_exit --stop-tests >/dev/null || return
  else
    python3 "$SCRIPT_DIR/fm-worker-processes.py" cleanup-meta "$META" --stop-tests || return 1
  fi
  if [ "$(agent_state)" != missing ]; then
    [ "$(agent_state)" != alive ] || do_exit --stop-tests >/dev/null || return
    fm_backend_kill "$BACKEND" "$T" || die 'agent stopped but endpoint close failed; retry park'
  fi
  fm_diag_flow_step confirm 2>/dev/null || :
  case "$BACKEND" in
    herdr)
      fm_backend_source herdr || die 'cannot load the Herdr adapter to confirm endpoint closure'
      fm_backend_herdr_endpoint_confirmed_gone "$T" || die 'endpoint close is unconfirmed; retry park'
      ;;
    tmux) [ "$(agent_state)" = missing ] || die 'endpoint is still present; retry park' ;;
  esac
  [ "$stop_status" = 0 ] || return 1
  if [ "$PARK_WHEN_IDLE" = 1 ]; then
    python3 "$SCRIPT_DIR/fm-worker-processes.py" park-gone "$META" ||
      die 'worker endpoint closed but its process scope is not confirmed empty; retry the preserved checkpoint'
  fi
  # Publish the completed phase in one rename. A killed writer leaves the
  # original stopping receipt available for the next controller.
  fm_diag_flow_step publish 2>/dev/null || :
  {
    cat "$saved" || return 1
    if [ -n "$emergency" ]; then
      printf 'park_pause_epoch=%s\n' "$emergency" || return 1
      printf 'park_jobs_stopped_epoch=%s\n' "$emergency" || return 1
      if [ "$phase" = stopping ] && [ -z "$park_cause" ]; then
        printf 'park_cause=general-pause\n' || return 1
      fi
    fi
    printf 'park_phase=parked\n'
  } > "$saved.tmp" && mv -f "$saved.tmp" "$saved" || return 1
  echo "parked $ID backend=$BACKEND worktree=$WT"
}

park_save_checkpoint() {  # <receipt> <cause> <wait> <relay generation> <quota episode> <quota balance> <turn failure> <keep job>
  local saved=$1 park_cause=$2 park_wait=$3 relay_generation=$4 quota_episode=$5 quota_balance=$6 turn_failure=$7 keep_job=$8
  local note="$DATA/$ID/park-note.md" emergency=${FM_GENERAL_PAUSE_EPOCH:-} socket=''
  if [ "$KIND" = ship ] && [ -z "$emergency" ]; then
    FM_HOME="$FM_HOME" FM_DATA_OVERRIDE="$DATA" FM_STATE_OVERRIDE="$STATE" \
      "$SCRIPT_DIR/fm-install-followup.sh" operator-handoff "$ID" "$META" || return 1
  fi
  mkdir -p "$DATA/$ID" || return 1
  if [ "$BACKEND" = tmux ]; then
    socket=$(tmux display-message -p '#{socket_path}') || die 'cannot save tmux socket identity'
  fi
  if [ "$park_cause" = codex-weekly-quota ] && [ ! -f "$saved" ]; then
    fm_codex_weekly_is "$STATE" low && [ "$FM_CODEX_WEEKLY_EPISODE" = "$quota_episode" ] || return 75
  fi
  # Save the exact launch identity, wait and progress before stopping anything.
  {
    awk -F= '$1 ~ /^(harness|model|effort|kind|worktree|project|spawn_gen|spawned_at|sessions_file|window|backend|herdr_session|herdr_pane_id)$/ {print}' "$META"
    printf '\npark_phase=stopping\npark_wait=%s\npark_tmux_socket=%s\n' "$park_wait" "$socket"
    [ -z "$park_cause" ] || printf 'park_cause=%s\n' "$park_cause"
    printf 'park_keep_jobs=%s\n' "$keep_job"
    [ -z "$turn_failure" ] || printf 'park_failure=%s\n' "$turn_failure"
    [ -z "$relay_generation" ] || printf 'park_relay_generation=%s\n' "$relay_generation"
    if [ "$park_cause" = codex-weekly-quota ]; then
      printf 'park_quota_episode=%s\npark_quota_balance=%s\n' "$quota_episode" "$quota_balance"
    fi
  } > "$saved.tmp" || return 1
  if [ -z "$(fm_meta_get "$saved" park_relay_generation)" ]; then
    {
      printf 'Resume task %s in %s. Previous wait: %s\n\n' "$ID" "$WT" "$park_wait"
      printf 'Read the existing brief and pending steering inbox before continuing.\n'
      printf 'Saved launch metadata:\n'; cat "$saved.tmp" || return 1
      printf '\nProgress at parking:\n'
      [ ! -f "$DATA/$ID/presentation.json" ] || cat "$DATA/$ID/presentation.json" || return 1
      if [ -n "$relay_generation" ]; then
        printf '\nRelay handoff:\n%s\n' "$NOTE"
      fi
    } > "$note.tmp" && mv -f "$note.tmp" "$note" || return 1
  fi
  mv -f "$saved.tmp" "$saved" || return 1
  if [ -e "$DATA/$ID/reproduction.md" ] || [ -e "$DATA/$ID/scratch-recovery.json" ]; then
    FM_HOME="$FM_HOME" FM_DATA_OVERRIDE="$DATA" FM_STATE_OVERRIDE="$STATE" \
      python3 "$SCRIPT_DIR/fm_task_scratch.py" parked "$ID" \
      || echo "warning: $ID scratch is retained without verified recovery" >&2
  fi
}

# Natural-language dispatch selection belongs to Firstmate. A policy whose
# profiles all use one adapter is unambiguous without selecting a rule/model.
# For a mixed policy retain the saved adapter when it remains a candidate.
resume_policy_harness() {
  local config=${FM_CONFIG_OVERRIDE:-$FM_HOME/config}
  if [ -f "$config/crew-dispatch.json" ]; then
    jq -er --arg saved "$HARNESS" '
      [((.rules // [])[] | .use), (.default // empty)] | flatten |
      if length == 0 or any(.[]; type != "object" or (.harness | type) != "string")
      then error("invalid dispatch profiles") else map(.harness) | unique end |
      if length == 1 then .[0] elif index($saved) then $saved else error("resolve the current dispatch profile") end
    ' < <(fm_dispatch_matrix "$config" "$(fm_brief_dispatch_arm "$DATA/$ID/brief.md")") \
      || die 'resolve the current dispatch profile before resume; do not fall back to crew-harness'
  else
    "$SCRIPT_DIR/fm-harness.sh" crew
  fi
}

# The parked copy preserves the launch even if a failed replacement published
# a newer .meta. A recorded generation prevents filling axes from another launch.
resume_resolve_profile() {
  local saved=$1 saved_harness=$2 config=${FM_CONFIG_OVERRIDE:-$FM_HOME/config}
  local policy category profile model effort generation saved_model saved_effort
  [ "$HARNESS_SET" = 0 ] || return 0
  # A recorded decision is scoped to one launch. An explicit choice at
  # resume time wins. Keep the record intact through a failed launch.
  local choice="$STATE/$ID.next-resume" selected extra
  if [ "$MODEL_SET:$EFFORT_SET" = 0:0 ] && [ -f "$choice" ]; then
    [ ! -L "$choice" ] && [ -O "$choice" ] || die "invalid resume record for $ID"
    IFS=$'\t' read -r selected policy model effort extra < "$choice" || die "unreadable resume record for $ID"
    generation=$(fm_backend_meta_exact_value "$saved" spawn_gen) || generation=
    if [ -n "$generation" ] && [ "$selected" = "$generation" ]; then
      [ "$(fm_backend_meta_exact_value "$META" spawn_gen)" = "$generation" ] ||
        die "saved choice is for a different launch of $ID"
      fm_control_harness_supported "$policy" && [ -z "$extra" ] &&
        [[ "$model" =~ ^[A-Za-z0-9][A-Za-z0-9_.:+/-]*$ ]] || die "invalid resume profile for $ID"
      case "$effort" in default|low|medium|high|xhigh|max|ultra) ;; *) die "invalid resume effort" ;; esac
      NEW_HARNESS=$policy; HARNESS_SET=1
      NEW_MODEL=$model; MODEL_SET=1
      NEW_EFFORT=$effort; EFFORT_SET=1
      return 0
    fi
  fi
  saved_model=$(fm_meta_get "$saved" model)
  saved_effort=$(fm_meta_get "$saved" effort)
  if [ -z "$saved_harness" ] || [ -z "$saved_model" ] || [ -z "$saved_effort" ]; then
    generation=$(fm_meta_get "$saved" spawn_gen)
    [ -z "$generation" ] || [ "$generation" = "$(fm_meta_get "$META" spawn_gen)" ] ||
      die "task $ID has an incomplete saved profile from an earlier launch; pass --harness, --model and --effort"
    [ -n "$saved_harness" ] || saved_harness=$RECORDED_HARNESS
    [ -n "$saved_model" ] || saved_model=$(fm_meta_get "$META" model)
    [ -n "$saved_effort" ] || saved_effort=$(fm_meta_get "$META" effort)
  fi
  fm_control_harness_supported "$saved_harness" ||
    die "task $ID has an invalid saved harness; pass --harness to choose a verified adapter"
  case "$saved_effort" in
    ''|default|low|medium|high|xhigh|max|ultra) ;;
    *) [ "$EFFORT_SET" = 1 ] || die "task $ID has an invalid saved effort; pass --effort to choose a valid level" ;;
  esac
  if [ -n "$saved_model" ] && [ -n "$saved_effort" ]; then
    NEW_HARNESS=$saved_harness; HARNESS_SET=1
    if [ "$MODEL_SET" = 0 ]; then NEW_MODEL=$saved_model; MODEL_SET=1; fi
    if [ "$EFFORT_SET" = 0 ]; then NEW_EFFORT=$saved_effort; EFFORT_SET=1; fi
    return 0
  fi

  # Historical records without a complete profile retain the unambiguous
  # policy fallback. Firstmate chooses if more than one candidate matches.
  category=$(sed -n 's/^Dispatch category: //p' "$DATA/$ID/brief.md" 2>/dev/null | head -n 1)
  if [ -n "$category" ] && [ -f "$config/crew-dispatch.json" ]; then
    profile=$(jq -er --arg category "$category" --arg harness "$saved_harness" --arg model "$saved_model" '
      (if $category == "default" then .default else
       [.rules[]? | select(.category == $category) | .use] |
       if length == 1 then .[0] else error("category must select one rule") end end) |
      if type == "array" then
        if length == 1 then .[0] else
          [.[] | select(type == "object" and .harness == $harness and $model != "" and .model == $model)] |
          if length == 1 then .[0] else error("profile selection required") end
        end
      else . end |
      if type == "object" and (.harness | type) == "string" then
        [.harness, (.model // "__unset__"), (.effort // "__unset__")] | @tsv
      else error("invalid dispatch profile") end
    ' < <(fm_dispatch_matrix "$config" "$(fm_brief_dispatch_arm "$DATA/$ID/brief.md")")) || die 'resolve the current dispatch profile before resume'
    IFS=$'\t' read -r policy model effort <<< "$profile"
    [ "$model" != __unset__ ] || model=$(sed -n 's/^Dispatch model: //p' "$DATA/$ID/brief.md" | head -n 1)
    [ "$effort" != __unset__ ] || effort=$(sed -n 's/^Dispatch effort: //p' "$DATA/$ID/brief.md" | head -n 1)
    if [ -n "$model" ] && [ "$MODEL_SET" = 0 ]; then NEW_MODEL=$model; MODEL_SET=1; fi
    if [ -n "$effort" ] && [ "$EFFORT_SET" = 0 ]; then NEW_EFFORT=$effort; EFFORT_SET=1; fi
  else
    policy=$(resume_policy_harness) || return 1
  fi
  fm_control_harness_supported "$policy" || die "unverified current usage policy: $policy"
  [ "$policy" != "$HARNESS" ] || return 0
  NEW_HARNESS=$policy
  HARNESS_SET=1
}

do_resume() {
  fm_diag_flow_step resume-check 2>/dev/null || :
  local saved="$STATE/$ID.parked" reason=native-session saved_harness archive_rc=0 project
  local archive_ref recovery_ref relay_generation
  local FM_CONTROL_QUOTA_RESUME=0
  [ -f "$saved" ] || die "task $ID is not parked; use relaunch for ordinary recovery"
  relay_generation=$(fm_meta_get "$saved" park_relay_generation)
  # Check the exact admission condition before restoring an archived copy.
  [ -z "$relay_generation" ] || control_backlog_preflight || return $?
  if [ "$(fm_meta_get "$saved" park_cause)" = codex-weekly-quota ]; then
    # shellcheck source=bin/fm-dispatch-wait-lib.sh
    . "$SCRIPT_DIR/fm-dispatch-wait-lib.sh"
    fm_codex_weekly_is "$STATE" available || {
      echo "deferred: task $ID waits for a fresh Codex weekly balance above the floor" >&2
      return 75
    }
    FM_CONTROL_QUOTA_RESUME=1
  fi
  case "$(fm_meta_get "$saved" park_phase)" in
    stopping)
      park_record_matches_worker "$saved" || die 'incomplete park belongs to a different or unverified worker'
      [ -n "$relay_generation" ] || control_backlog_preflight || return 1
      # A durable response takes precedence when the original worker never
      # stopped. Resume holds the lifecycle lock, so no park is in flight.
      if [ "$(agent_state)" = alive ] && compgen -G "$STATE/$ID.inbox/*.msg" >/dev/null; then
        rm -f -- "$saved" || return 1
        printf 'retained live worker %s for its pending order\n' "$ID"
        return 0
      fi
      do_park || return 1 ;;
    parked) ;;
    *) die 'parking phase is unrecognized; inspect the saved record' ;;
  esac
  case "$(agent_state)" in
    missing|dead) ;;
    *) die 'parked endpoint is not confirmed agent-free; refusing duplicate worker' ;;
  esac
  saved_harness=$(fm_meta_get "$saved" harness)
  resume_resolve_profile "$saved" "$saved_harness" || return 1
  # Defer before restoring a copy, changing a resume note or claiming a slot.
  fm_quota_admit_replacement "$STATE" "${NEW_HARNESS:-$HARNESS}" "$ID" || return $?
  archive_ref=$(fm_meta_get "${META:-$STATE/$ID.meta}" archive_ref)
  if [ -z "${WT:-}" ] && [ -n "$archive_ref" ]; then
    project=$(fm_meta_get "$META" project)
    [ -n "$CONTROL_ARCHIVE_PROJECT_LOCK" ] &&
      [ "$(fm_treehouse_project_lock_path "$project")" = "$CONTROL_ARCHIVE_PROJECT_LOCK" ] || {
        echo "deferred: the task was archived while resume acquired its locks; retry resume" >&2
        return 75
      }
    fm_diag_flow_step restore 2>/dev/null || :
    WT=$(fm_archive_restore_worktree "$META" "$ID" "${NEW_HARNESS:-}" "${NEW_MODEL:-}" "${NEW_EFFORT:-}") || archive_rc=$?
    fm_lock_release "$CONTROL_ARCHIVE_PROJECT_LOCK" || return 1
    CONTROL_ARCHIVE_PROJECT_LOCK=
    if [ "$archive_rc" = 75 ]; then
      CONTROL_ARCHIVE_RECLAIM=$project
    elif [ "$archive_rc" = 76 ]; then
      archive_rc=75
    fi
    if [ "$archive_rc" = 75 ]; then
      fm_dispatch_wait_record "$ID" capacity treehouse-pool \
        "project $(basename "$project"): Treehouse has no copy available to restore $ID" || return 1
    fi
    [ "$archive_rc" = 0 ] || return "$archive_rc"
    fm_dispatch_wait_clear "$ID" || return 1
  elif [ -n "${CONTROL_ARCHIVE_PROJECT_LOCK:-}" ]; then
    fm_lock_release "$CONTROL_ARCHIVE_PROJECT_LOCK" || return 1
    CONTROL_ARCHIVE_PROJECT_LOCK=
  fi
  saved_harness=${saved_harness:-${RECORDED_HARNESS:-$HARNESS}}
  RESUME_SESSION=
  if [ -n "$relay_generation" ]; then
    reason='saved relay handoff'
  elif [ "${NEW_HARNESS:-$HARNESS}" != "$saved_harness" ]; then
    reason="usage-policy harness takeover: $saved_harness -> ${NEW_HARNESS:-$HARNESS}"
    echo "resume-fallback $ID: $reason; starting fresh with saved progress note" >&2
  elif RESUME_SESSION=$(python3 "$SCRIPT_DIR/fm_task_sessions.py" resume-id "$STATE" "$ID" 2>"$STATE/$ID.resume-reason"); then
    if reason=$(python3 "$SCRIPT_DIR/fm-worker-relay.py" --resume-check "$FM_HOME" "$STATE" "$ID" 2>/dev/null); then
      RESUME_SESSION=
      echo "resume-fallback $ID: $reason; starting fresh with saved progress note" >&2
    else
      reason=native-session
      echo "resume $ID chat=$RESUME_SESSION" >&2
    fi
  else
    reason=$(cat "$STATE/$ID.resume-reason")
    echo "resume-fallback $ID: $reason; starting fresh with saved progress note" >&2
  fi
  NOTE=$(cat "$DATA/$ID/park-note.md")
  if [ -n "$archive_ref" ]; then
    NOTE="$NOTE"$'\n\n'"Restored archive into $WT. Continue in this copy."
    recovery_ref=$(fm_meta_get "$META" archive_return_recovery_ref)
    if [[ "$recovery_ref" == "${archive_ref%/*}/interrupted-return/"* ]]; then
      NOTE="$NOTE"$'\n'"Additional local changes from an interrupted return are preserved at $recovery_ref."
    fi
  fi
  NOTE_SET=1
  do_relaunch || return $?
  rm -f "$saved" "$STATE/$ID.resume-reason" "$STATE/$ID.next-resume"
  if [ -n "$relay_generation" ]; then
    bash "$SCRIPT_DIR/fm-primary-action.sh" resolve "$ID" "primary-wait-relay-$relay_generation" \
      --evidence 'Native work controls admitted the resumed relay.' >/dev/null ||
      printf 'warning: could not resolve the relay alignment action for %s\n' "$ID" >&2
  fi
  if fm_dispatch_wait_read "$ID" && [ "$FM_DISPATCH_WAIT_TRIGGER" = treehouse-slot-available ]; then
    fm_dispatch_wait_clear "$ID" || printf 'warning: could not clear the fulfilled capacity wait for %s\n' "$ID" >&2
  fi
  echo "resumed $ID chat=${RESUME_SESSION:-fresh-with-progress-note} reason=$reason"
}
