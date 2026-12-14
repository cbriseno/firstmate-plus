#!/usr/bin/env bash
# Shared deadline for a condition that an actor must resolve, not merely acknowledge.
# The caller observes the condition on every probe and clears it when resolved.
# STATE and CONFIG name the installation; watch_event_append and wake deliver it.
# Records retain opening epoch, last reminder, condition identity and first deadline.
# Existing three-line records acquire a deadline from their original opening epoch.
# A caller declaring obligation_next_at can reuse a not-yet-due observation
# until that epoch. An empty value requires observing the condition again.

# The diagnostic log records an obligation when it first falls due and then
# once an hour, not on every reminder: a standing backlog of open actions
# otherwise logged a hundred identical events every reminder period, each
# hashing its identity in new processes. Budgets count distinct obligations.
_fm_obligation_overdue_event() {  # <category> <key> <first> <last-reminder> <now>
  declare -F fm_diag_emit >/dev/null || return 0
  [ "$4" -eq "$3" ] || [ $((($5 - $3) / 3600)) -ne $((($4 - $3) / 3600)) ] || return 0
  fm_diag_emit obligation.overdue "category=$1" "obligation=$2" || true
}

# Whether the lock owner is a Codex primary. A live pid keeps its ancestry, so
# the answer is kept for the owner seen last: the watcher asked once per due
# action on every poll, about ten processes each.
_FM_OBLIGATION_CODEX_OWNER='' _FM_OBLIGATION_CODEX_RC=1
_fm_obligation_codex_owner() {  # <owner-pid>
  if [ "$1" != "$_FM_OBLIGATION_CODEX_OWNER" ]; then
    _FM_OBLIGATION_CODEX_RC=1
    [[ $("$SCRIPT_DIR/fm-harness.sh" ancestry "$1" 2>/dev/null) == *' codex' ]] && _FM_OBLIGATION_CODEX_RC=0
    _FM_OBLIGATION_CODEX_OWNER=$1
  fi
  return "$_FM_OBLIGATION_CODEX_RC"
}

fm_obligation_interval() {  # [<config-dir>]
  local config=${1:-$CONFIG} period=${FM_OBLIGATION_SECONDS:-}
  if [ -z "$period" ] && [ -f "$config/obligation-seconds" ]; then
    IFS= read -r period < "$config/obligation-seconds" || :
  fi
  if [[ $period =~ ^[0-9]{1,9}$ ]] && [ "$period" -gt 0 ]; then
    printf '%s\n' "$((10#$period))"
  else
    printf '300\n'
  fi
}

# The longest spacing between reminders of one unchanged obligation.
fm_obligation_max_interval() {  # [<config-dir>]
  local config=${1:-$CONFIG} cap=${FM_OBLIGATION_MAX_SECONDS:-}
  if [ -z "$cap" ] && [ -f "$config/obligation-max-seconds" ]; then
    IFS= read -r cap < "$config/obligation-max-seconds" || :
  fi
  if [[ $cap =~ ^[0-9]{1,9}$ ]] && [ "$cap" -gt 0 ]; then
    printf '%s\n' "$((10#$cap))"
  else
    printf '3600\n'
  fi
}

fm_obligation_write() {  # <record> <opened> <last-reminder> <identity> <deadline> [<queued-message>]
  local path=$1 tmp
  shift
  tmp=$(mktemp "$STATE/.obligation-write.XXXXXX") || return 1
  if ! { printf '%s\n' "$@" > "$tmp" && mv -f -- "$tmp" "$path"; }; then
    rm -f -- "$tmp"
    return 1
  fi
}

# Keep the original deadline and condition while holding an existing reminder.
fm_obligation_defer() ( # <key>
  local key=$1 file="$STATE/.obligation-$1" first last identity deadline=''
  [ -f "$file" ] && [ ! -L "$file" ] || return 0
  fm_wake_obligation_deferred "$key" && return 0
  fm_lock_acquire_wait_max "$FM_WAKE_QUEUE_LOCK" 5 || return 1
  trap 'fm_lock_release "$FM_WAKE_QUEUE_LOCK"' EXIT
  {
    IFS= read -r first && IFS= read -r last && IFS= read -r identity || return 0
    IFS= read -r deadline || :
  } < "$file"
  fm_wake_queue_prune_checks_locked "$STATE" "obligation:$key" exact || return 1
  rm -f -- "$STATE/.deadline-pending-$key" || return 1
  fm_obligation_write "$file" "$first" 0 "$identity" "$deadline"
)

# Hold the wake lock until the reminder is recorded. The drain can finish
# that same receipt if the watcher exits after enqueue and before the write.
fm_obligation_publish_worker() (  # <key> <message> <opened> <now> <identity> <deadline>
  local key=$1 message pending="$STATE/.deadline-pending-$1" saved
  message=$(printf '%s' "$2" | fm_wake_clean_field)
  shift 2
  fm_lock_acquire_wait_max "$FM_WAKE_QUEUE_LOCK" 5 || return 1
  trap 'fm_lock_release "$FM_WAKE_QUEUE_LOCK"' EXIT
  if [ -f "$pending" ] && saved=$(sed -n '5p' "$pending") &&
    fm_wake_queued_carries_locked check "obligation:$key" "$saved"; then
    fm_wake_commit_worker_deadline_locked "obligation:$key" "$saved"
    return
  fi
  if declare -F watch_queued_event_actionable >/dev/null &&
    ! watch_queued_event_actionable check "obligation:$key" "$message"; then return 0; fi
  fm_obligation_write "$pending" "$@" "$message" || return 1
  fm_wake_append_locked check "obligation:$key" "$message" || return 1
  fm_wake_commit_worker_deadline_locked "obligation:$key" "$message" || return 1
  printf '%s\n' "$message"
)

fm_obligation_observe() {  # <key> <category> <identity> <reason> [<prior-file> [<task> [<opened-epoch> [<first-window-seconds> [once]]]]]
  local key=$1 category=$2 identity=$3 reason=$4 prior=${5:-} task=${6:-} opened=${7:-}
  local period window now file first='' last='' old='' deadline='' elapsed message seed reminders=${9:-}
  [ -z "${obligation_next_at+x}" ] || obligation_next_at=''
  case "$key" in ''|*[!a-zA-Z0-9_.-]*) return 1 ;; esac
  if [ -n "$task" ] && [ "${primary_action_hold_already_checked:-0}" != 1 ]; then
    if declare -F fm_wake_obligation_task_held >/dev/null; then
      if fm_wake_obligation_task_held "$key" "$task" backlog; then
        fm_obligation_defer "$key"
        return
      fi
    elif fm_task_notice_paused "$task"; then
      return 0
    fi
  fi
  period=${obligation_interval:-}
  [ -n "$period" ] || period=$(fm_obligation_interval) || return 1
  window=${8:-$period}
  # A caller observing many obligations in one pass reads the clock once and
  # declares it as obligation_now (obligation_status_tick in bin/fm-watch.sh).
  now=${obligation_now:-}
  [ -n "$now" ] || now=$(fm_platform_epoch) || return 1
  file="$STATE/.obligation-$key"
  if [ -f "$file" ]; then
    { IFS= read -r first; IFS= read -r last; IFS= read -r old; IFS= read -r deadline; } < "$file" || true
  fi
  case "$first" in ''|*[!0-9]*) first= ;; esac
  case "$last" in ''|*[!0-9]*) first= ;; esac
  if [ -z "$first" ] || { [ "$old" != "$identity" ] &&
    { [[ $key != status-* ]] || [ "$old" != "$category" ]; }; }; then
    seed=$now
    if [[ $opened =~ ^[0-9]{1,12}$ ]]; then
      seed=$opened
    elif [ -z "$first" ] && [ -n "$prior" ] && [ -f "$prior" ] && [ ! -L "$prior" ]; then
      seed=$(fm_platform_mtime "$prior" 2>/dev/null) || seed=$now
      case "$seed" in ''|*[!0-9]*) seed=$now ;; esac
    fi
    [ "$seed" -le "$now" ] || seed=$now
    first=$seed; last=$seed
    deadline=''
  fi
  if ! [[ $deadline =~ ^[0-9]{1,12}$ ]]; then
    deadline=$((first + window))
    fm_obligation_write "$file" "$first" "$last" "$identity" "$deadline" || return 1
  fi
  if [ "$last" -eq 0 ] || [ "$last" -eq "$first" ]; then
    if [ "$now" -lt "$deadline" ]; then
      [ -z "${obligation_next_at+x}" ] || obligation_next_at=$deadline
      return 0
    fi
    # Only a verified job-only wait gets this extra window. The watcher
    # keeps checking the jobs and delivers completion independently. Keep
    # the original deadline on disk so a lost owner is immediately due.
    local primary
    if [ "$category" = worker-wait ] && [ "$reminders" = once ] &&
      [[ $identity = *'[wait-job='* && $identity != *'[wait-task='* ]] &&
      [ "$last" = "$first" ] && [ "$deadline" -eq "$((first + 300))" ] &&
      [ "$now" -lt "$((first + 600))" ] && [ -z "${8:-}" ] &&
      [ ! -e "$STATE/.afk" ] && [ ! -e "$STATE/.afk-contract" ] &&
      [ -z "${FM_OBLIGATION_SECONDS:-}" ] && [ ! -e "$CONFIG/obligation-seconds" ] &&
      { read -r primary < "$STATE/.lock"; } 2>/dev/null && [[ "$primary" =~ ^[1-9][0-9]*$ ]] &&
      _fm_obligation_codex_owner "$primary"; then
      [ -z "${obligation_next_at+x}" ] || obligation_next_at=$((first + 600))
      return 0
    fi
  else
    [ "$reminders" != once ] || return 0
    [ "$category" != active-work ] || period=$window
    # An unchanged obligation backs off: each later reminder waits as long as
    # the obligation had been open at the previous one, so the spacing doubles
    # up to fm_obligation_max_interval. A condition the primary cannot settle
    # (another task's wait, a blocked worker) otherwise woke the primary every
    # period, and each wake re-read every open obligation. A changed condition
    # restarts the cycle through the identity check above; clearing ends it.
    local gap
    # Read once per process: the watcher checks every open obligation per pass.
    [ -n "${_FM_OBLIGATION_CAP:-}" ] || _FM_OBLIGATION_CAP=$(fm_obligation_max_interval) || return 1
    gap=$((last - first))
    [ "$gap" -le "$_FM_OBLIGATION_CAP" ] || gap=$_FM_OBLIGATION_CAP
    [ "$gap" -ge "$period" ] || gap=$period
    if [ "$((now - last))" -lt "$gap" ]; then
      [ -z "${obligation_next_at+x}" ] || obligation_next_at=$((last + gap))
      return 0
    fi
  fi
  # A new action and its first overdue reminder keep their normal deadlines.
  # Space later reminders for an unchanged action on a Codex primary.
  if [ "$category" = primary-action ] && [ "$task" != relay ] && [ "$last" -gt "$first" ] &&
    [ -r "$CONFIG/codex-primary-action-repeat-seconds" ]; then
    local repeat owner
    if read -r repeat < "$CONFIG/codex-primary-action-repeat-seconds" &&
      [[ $repeat =~ ^[1-9][0-9]{0,8}$ ]] && [ "$((now - last))" -lt "$repeat" ] &&
      read -r owner < "$STATE/.lock" && [[ $owner =~ ^[1-9][0-9]*$ ]] &&
      _fm_obligation_codex_owner "$owner"; then
      return 0
    fi
  fi
  elapsed=$(((now - first) / 60))
  message="check: still unattended for ${elapsed} min: $reason"
  # A caller that declares obligation_collect posts its due reminders as one
  # digest instead of one row each (primary_action_tick in bin/fm-watch.sh).
  if [ -n "${obligation_collect+x}" ]; then
    obligation_collect+="$elapsed"$'\t'"$reason"$'\n'
    obligation_due+=("$key"$'\t'"$first"$'\t'"$last"$'\t'"$now"$'\t'"$identity"$'\t'"$deadline")
    return 0
  fi
  case "$category" in
    active-work|worker-wait)
      message=$(fm_obligation_publish_worker "$key" "$message" "$first" "$now" "$identity" "$deadline") || return 1
      [ -n "$message" ] || return 0
      _fm_obligation_overdue_event "$category" "$key" "$first" "$last" "$now"
      fm_obligation_wake "$message"
      return ;;
  esac
  # Make a released legacy row eligible before the publication check. Its
  # original deadline still makes it due if publication is interrupted.
  if [ "$last" -eq 0 ]; then
    fm_obligation_write "$file" "$first" "$first" "$identity" "$deadline" || return 1
  fi
  watch_event_append check "obligation:$key" "$message" || return 1
  fm_obligation_write "$file" "$first" "$now" "$identity" "$deadline" || return 1
  _fm_obligation_overdue_event "$category" "$key" "$first" "$last" "$now"
  if declare -F watch_queued_event_actionable >/dev/null \
    && ! watch_queued_event_actionable check "obligation:$key" "$message"; then
    return 0
  fi
  fm_obligation_wake "$message"
}

# The watcher can collect notices in a dynamically scoped batch before waking.
fm_obligation_wake() {
  if [ -n "${obligation_batch_reason+x}" ]; then
    obligation_batch_reason=$1
  else
    wake "$1"
  fi
}

fm_obligation_clear() {  # <key>
  case "$1" in ''|*[!a-zA-Z0-9_.-]*) return 1 ;; esac
  local file="$STATE/.obligation-$1" pending="$STATE/.deadline-pending-$1"
  [ -e "$file" ] || [ -L "$file" ] || [ -e "$pending" ] || return 0
  rm -f -- "$file" "$pending"
}
