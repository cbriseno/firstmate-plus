#!/usr/bin/env bash
# Shared durable wake queue and portable lock helpers.
# docs/watcher-continuity.md owns the recovery-episode state contract.

FM_WAKE_LIB_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)"
FM_WAKE_DEFAULT_ROOT="$(cd "$FM_WAKE_LIB_DIR/.." && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-${FM_ROOT:-$FM_WAKE_DEFAULT_ROOT}}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-${STATE:-$FM_HOME/state}}"
FM_WAKE_QUEUE="${FM_WAKE_QUEUE:-$STATE/.wake-queue}"
FM_WAKE_QUEUE_LOCK="${FM_WAKE_QUEUE_LOCK:-$STATE/.wake-queue.lock}"
FM_WAKE_PRESENTED_FILE="$STATE/.wake-presented"
FM_LOCK_STALE_AFTER="${FM_LOCK_STALE_AFTER:-2}"
# Ready-work selection owns dispatch and due dated holds.
FM_WAKE_RETIRED_CHECK_PATTERN='^(ready-work:primary:brief:|obligation:ready-brief-|future-hold-|obligation:future-)'
# shellcheck source=bin/fm-path-lib.sh
. "$FM_WAKE_LIB_DIR/fm-path-lib.sh"
# Resolved once at source time: fm_pid_identity and fm_path_mtime run inside 0.2s
# confirm and 0.5s attach polls, and forking uname per call is a measurable cost on
# the platform (Git Bash/MSYS) that already pays the highest fork price.
# Bash already names the two common kernels, so only another platform forks.
case "${OSTYPE:-}" in
  linux*) _FM_UNAME=Linux ;;
  darwin*) _FM_UNAME=Darwin ;;
  *) _FM_UNAME=$(uname 2>/dev/null || echo unknown) ;;
esac
[ -d "$STATE" ] || mkdir -p "$STATE"

# New primary deliveries share this verdict. Receipt and acknowledgement paths
# must keep their original authority when protection starts after presentation.
fm_wake_quota_mode() {  # <actor> [verified harness]; sets FM_WAKE_QUOTA_MODE
  FM_WAKE_QUOTA_MODE=all
  [ "$1" = main ] && [ -f "$STATE/.codex-weekly-quota" ] || return 0
  if ! declare -F fm_quota_floor_quiets_primary >/dev/null; then
    # shellcheck source=bin/fm-quota-axi-lib.sh
    . "$FM_WAKE_LIB_DIR/fm-quota-axi-lib.sh"
  fi
  if ! declare -F fm_platform_epoch >/dev/null; then
    # shellcheck source=bin/fm-platform-lib.sh
    . "$FM_WAKE_LIB_DIR/fm-platform-lib.sh"
  fi
  if fm_quota_floor_quiets_primary "$STATE" "${2:-}"; then FM_WAKE_QUOTA_MODE=notice; fi
}

fm_wake_quota_row_allowed() {  # <mode> <kind> <key>
  [ "$1" = all ] || [[ "$2:$3" =~ ^check:codex-weekly-quota:quiet:[0-9]{1,11}:[0-9]{1,11}$ ]]
}

# Delivery and drain both discard results whose integration owner has changed,
# primary actions already resolved, and obligations already cleared: no actor
# can consume them, and kept rows were re-evaluated on every poll forever.
# A test attempt whose probe failed returns 2: keep it for revalidation.
fm_wake_result_retired() { # <check-key> [<payload> [ack [epoch sequence]]]
  local task rest meta marker identity current verb head='' rc=0 epoch=${4:-} sequence=${5:-} stamp
  if [[ "$1" =~ $FM_WAKE_RETIRED_CHECK_PATTERN ]]; then
    [ "${3:-}" != ack ]
    return
  fi
  case "$1" in
    budget:operational-progress)
      [ "${3:-}" != ack ] || return 1
      fm_wake_operational_state "${2:-}" current
      [ "$current" = retired ]; return ;;
    worker-message:*)
      [ "${3:-}" != ack ] || return 1
      task=${1#worker-message:}
      case "$task" in ''|.*|*[!A-Za-z0-9._-]*) return 1 ;; esac
      case "$epoch:$sequence" in *[!0-9:]*|:*|*:) return 1 ;; esac
      case "$epoch" in 0[0-9]*) return 1 ;; esac
      [ "${#epoch}" -le 12 ] || return 1
      case "${2:-}" in "check: worker $task stopped without declared status; last message: "*) ;; *) return 1 ;; esac
      # A native snapshot can already be in flight even before its receipt is
      # confirmed. Its exact row remains available for that confirmation.
      marker="$STATE/.wake-worker-offers"
      [ ! -L "$marker" ] || return 1
      if [ -e "$marker" ]; then
        [ -f "$marker" ] && [ -r "$marker" ] || return 1
        grep -Fxq -- "$epoch-$sequence" "$marker" && return 1 || rc=$?
        [ "$rc" -eq 1 ] || return 1
      fi
      # A row already presented or without a trustworthy clock may still have
      # a receipt in flight. Only a known unpresented row can be retired.
      [ -f "$FM_WAKE_PRESENTED_FILE" ] && [ ! -L "$FM_WAKE_PRESENTED_FILE" ] || return 1
      awk -v id="$epoch-$sequence" '$1 == id { count++; if ($2 == "0") unshown=1 } END { exit !(count == 1 && unshown) }' "$FM_WAKE_PRESENTED_FILE" || return 1
      [ -f "$STATE/$task.status" ] && [ -r "$STATE/$task.status" ] && [ ! -L "$STATE/$task.status" ] || return 1
      _fm_wake_require_classify
      current=$(last_status_line "$STATE/$task.status") || return 1
      status_line_verb "$current" verb
      case "$verb" in working|paused) ;; *) return 1 ;; esac
      stamp=$(status_line_at_epoch "$current") || return 1
      [ "$stamp" -gt "$epoch" ]; return ;;
    test-run-stall:*)
      [ "${3:-}" != ack ] || return 1
      python3 -B "$FM_WAKE_LIB_DIR/fm_test_progress.py" "$STATE" "${FM_TEST_LOCK_DIR:-/tmp}" eligible "$1" || rc=$?
      case "$rc" in 0) return 1 ;; 1) return 0 ;; *) return 2 ;; esac ;;
    procevent:remote-reply-*)
      # Leave a deferred or explicitly acknowledged row to its drain owner.
      [ "${3:-}" != ack ] || return 1
      fm_wake_pause_held check "$1" '' && return 1
      fm_wake_remote_reply_handled "$1"; return ;;
    primary-action:*)
      # Resolving an action can remove its source before the reader
      # returns its receipt. Leave an explicitly named sequence for the
      # normal claim check instead of retiring it ahead of that check.
      [ "${3:-}" != ack ] || return 1
      rest=${1#*:}; task=${rest%%:*}; rest=${rest#*:}
      case "$task:$rest" in *[!A-Za-z0-9._:-]*|:*|*:) return 1 ;; esac
      meta="$STATE/primary-actions/$task/$rest"
      [ -f "$meta" ] && [ ! -f "${meta%/*}/.orphan-$rest" ] || return 0
      # Older producers can carry opaque payloads. The canonical notice must
      # describe the current action; a replacement gets its own queue row.
      case "${2:-}" in
        "check: action for the primary: $task ($rest): "*)
          fm_primary_action_description "$meta" current || return 1
          [ "$2" != "check: action for the primary: $task ($rest): $current" ]; return ;;
      esac
      return 1 ;;
    primary-action-orphan:*)
      rest=${1#*:}; task=${rest%%:*}; rest=${rest#*:}
      case "$task:$rest" in *[!A-Za-z0-9._:-]*|:*|*:) return 1 ;; esac
      [ ! -e "$STATE/primary-actions/$task/$rest" ]; return ;;
    primary-work:continue:*)
      task=${1#primary-work:continue:}
      [ -f "$STATE/.primary-backlog-next" ] && [ ! -L "$STATE/.primary-backlog-next" ] || return 0
      [ "$(cat "$STATE/.primary-backlog-next")" != "$task" ]; return ;;
    ready-work:primary:result:*|obligation:ready-result-*)
      # Both rows are one obligation, .obligation-ready-result-<task>, whose
      # third line is the current result identity. The watcher clears it when
      # the task leaves flight and replaces it for a new head, so a row whose
      # identity is gone was already handled (rows 29598, 12 Dec, 17 min).
      if [[ $1 == obligation:* ]]; then
        task=${1#obligation:ready-result-}
      else
        rest=${1#ready-work:primary:result:}; task=${rest%%:*}
      fi
      [[ "$task" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]] || return 1
      marker="$STATE/.obligation-ready-result-$task"
      [ -e "$marker" ] || [ -L "$marker" ] || return 0
      [ -f "$marker" ] && [ ! -L "$marker" ] &&
        { IFS= read -r; IFS= read -r; IFS= read -r identity; } < "$marker" || return 1
      [[ $1 == obligation:* ]] || [ "${1#ready-work:primary:}" = "$identity" ] || return 0
      rest=${identity#result:"$task":}; head=${rest%%:*} ;;
    obligation:wait-*|obligation:work-*)
      rest=${1#obligation:}; task=${rest#*-}; marker="$STATE/.obligation-$rest"
      case "$task" in ''|.*|*[!A-Za-z0-9._-]*) return 1 ;; esac
      [ -f "$marker" ] && [ -f "$STATE/$task.meta" ] || return 0
      { IFS= read -r; IFS= read -r; IFS= read -r identity; } < "$marker" || return 1
      _fm_wake_require_classify
      case "$rest" in
        wait-*)
          status_declared_wait_line "$STATE/$task.status" current
          status_is_paused "$current" || return 0 ;;
        work-*)
          current=$(status_last_phase_line "$STATE/$task.status")
          status_line_verb "$current" verb
          case "$verb" in working|resolved) ;; '') current=launch ;; *) return 0 ;; esac ;;
      esac
      [ "$identity" = "$current" ] || return 0
      identity=${identity//$'\t'/ }
      identity=${identity//$'\r'/ }
      [ "$#" -gt 1 ] && [[ $2 != *": $identity" ]]
      return ;;
    obligation:*)
      rest=${1#obligation:}
      case "$rest" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
      [ ! -f "$STATE/.obligation-$rest" ] || fm_wake_obligation_deferred "$rest"; return ;;
    *) return 1 ;;
  esac
  [[ "$task" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]] || return 1
  if [[ "$head" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] && [ -d "$STATE/local-reviews" ]; then
    # shellcheck source=bin/fm-local-review-lib.sh
    declare -F fm_local_review_landing_check >/dev/null || . "$FM_WAKE_LIB_DIR/fm-local-review-lib.sh"
    fm_local_review_landing_check "$FM_WAKE_LIB_DIR" "$STATE" "$task" "$head" >/dev/null 2>&1 || return 0
  fi
  [ -f "$FM_HOME/.fm-secondmate-home" ] || return 1
  meta="$STATE/$task.meta"
  [ -f "$meta" ] || return 0
  # shellcheck source=/dev/null # Canonical lint roots.
  declare -F fm_meta_get >/dev/null || . "$FM_WAKE_LIB_DIR/fm-backend.sh"
  # shellcheck source=bin/fm-secondmate-parent-lib.sh
  . "$FM_WAKE_LIB_DIR/fm-secondmate-parent-lib.sh"
  fm_secondmate_parent_returns_project "$FM_HOME" "$(fm_meta_get "$meta" project)"
}

# Both the process-event runner and the wake queue use the capture receipt.
fm_procevent_inbox_dir() { printf '%s\n' "$1/procevent-inbox"; }

fm_procevent_handled_marker() { # <state> <source-id> <sequence>
  if [ "${FM_PROCEVENT_CAPTURE_PINNED_INBOX:-}" = 1 ]; then
    printf './%s.%s.handled\n' "$2" "$3"
    return
  fi
  printf '%s/%s.%s.handled\n' "$(fm_procevent_inbox_dir "$1")" "$2" "$3"
}

fm_procevent_is_handled() { # <state> <source-id> <sequence>
  local marker; marker=$(fm_procevent_handled_marker "$1" "$2" "$3")
  [ -f "$marker" ] && [ ! -L "$marker" ]
}

fm_wake_remote_reply_handled() { # <check-key>
  local key=$1 id seq
  case "$key" in procevent:remote-reply-*) ;; *) return 1 ;; esac
  key=${key#procevent:}
  id=${key%:*}; seq=${key##*:}
  case "$id" in *[!A-Za-z0-9._-]*|remote-reply-) return 1 ;; esac
  case "$seq" in ''|*[!0-9]*) return 1 ;; esac
  fm_procevent_is_handled "$STATE" "$id" "$seq"
}

# Most wake-library consumers need only queue and lock primitives, including
# deliberately minimal recovery fixtures and remote installations.
# Load the classifier only when a status presentation helper is actually used.
_fm_wake_require_classify() {
  command -v status_observed_signature >/dev/null 2>&1 && return 0
  # shellcheck source=bin/fm-classify-lib.sh
  . "$FM_WAKE_LIB_DIR/fm-classify-lib.sh"
}

# A captain's individual pause and a general pause both hold task notices.
# A caller that declares fm_task_notice_paused_seen (a dynamically scoped
# local, initially one space) asks once per task for that pass: the watcher's
# primary-action pass asks for every action, and one task can own dozens.
fm_task_notice_paused() { # <task> [reminder: include a worker-declared pause]
  local rc=0 cache_key="$1:${2:-}"
  if [ -n "${fm_task_notice_paused_seen+x}" ]; then
    case "$fm_task_notice_paused_seen" in
      *" $cache_key=0 "*) return 0 ;;
      *" $cache_key=1 "*) return 1 ;;
    esac
    _fm_task_notice_paused_read "$@" || rc=$?
    fm_task_notice_paused_seen+="$cache_key=$rc "
    return "$rc"
  fi
  _fm_task_notice_paused_read "$@"
}

_fm_task_notice_paused_read() { # <task>
  local task=$1 line verb key
  # Asked for every queued row of every poll: load once and read without
  # subshells until the line is a pause.
  # shellcheck source=bin/fm-autodispatch-pause-lib.sh
  declare -F fm_general_pause_applies >/dev/null || . "$FM_WAKE_LIB_DIR/fm-autodispatch-pause-lib.sh"
  fm_general_pause_applies "$STATE" "$task" && return 0
  [ -f "$STATE/$task.status" ] || return 1
  _fm_wake_require_classify
  status_declared_wait_line "$STATE/$task.status" line
  status_line_verb "$line" verb
  [ "$verb" = paused ] || return 1
  [ "${2:-}" != reminder ] || return 0
  key=$(_fm_decision_key "$line") || return 1
  [ "$key" = pausa-capitan ]
}

# Presentation is scoped independently of the underlying job. A worker
# cannot clear a backlog hold by writing another status or changing panes.
# Cache only inside a single producer or receiver pass.
fm_notice_operator_held() {  # <task>
  local task=$1 data=${FM_DATA_OVERRIDE:-${FM_HOME:-${STATE%/*}}/data} names
  case "$task" in ''|.*|*[!a-zA-Z0-9_.-]*) return 1 ;; esac
  fm_task_notice_paused "$task" && return 0
  if [ -n "${fm_notice_scope:-}" ]; then
    names=$fm_notice_scope
  else
    names=' '
    if [ -s "${FM_HOME:-${STATE%/*}}/.tasks.toml" ] ||
      { [ -f "$data/backlog.md" ] && LC_ALL=C grep -qi 'hold-kind:' "$data/backlog.md"; }; then
      _fm_wake_require_timeout
      names=$(fm_run_timed 3 python3 -B "$FM_WAKE_LIB_DIR/fm-overseer-observations.py" \
        notice-holds "$STATE" </dev/null 2>/dev/null) || names=''
      names=" $names "
    fi
    if [ -n "${fm_notice_scope+x}" ]; then fm_notice_scope=$names; fi
  fi
  case "$names" in *" $task "*) return 0 ;; esac
  return 1
}

# A committed, unchanged parking receipt is enough to group an old worker
# in a start digest, never to acknowledge status or steer the endpoint.
# Preserve visibility of in-progress parking, incoming work, new results
# and registrations whose launch, window or worktree no longer matches.
fm_notice_deferred_record() {  # <task> [notice]
  local task=$1 receipt="$STATE/$1.parked" meta="$STATE/$1.meta" field expected saved
  case "$task" in ''|.*|*[!A-Za-z0-9_.-]*) return 1 ;; esac
  if [ -e "$receipt" ] || [ -L "$receipt" ]; then
    if [ "${2:-}" = notice ] && fm_notice_operator_held "$task"; then return 0; fi
    [ -f "$receipt" ] && [ ! -L "$receipt" ] && [ -f "$meta" ] && [ ! -L "$meta" ] || return 1
    # shellcheck source=/dev/null # The backend has its own lint root.
    declare -F fm_task_parking_confirmed >/dev/null || . "$FM_WAKE_LIB_DIR/fm-backend.sh"
    fm_task_parking_confirmed "$receipt" || return 1
    for field in spawn_gen window worktree; do
      fm_meta_get "$meta" "$field" expected
      fm_meta_get "$receipt" "$field" saved
      [ -n "$expected" ] && [ "$expected" = "$saved" ] || return 1
    done
    [ ! "$STATE/$task.status" -nt "$receipt" ] && ! compgen -G "$STATE/$task.inbox/*.msg" >/dev/null
    return
  fi
  fm_notice_operator_held "$task"
}

fm_notice_budget_held() {  # <metric>
  local names
  case "$1" in ''|*[!a-z0-9_]*) return 1 ;; esac
  if [ -n "${fm_notice_budget_scope:-}" ]; then
    names=$fm_notice_budget_scope
  else
    _fm_wake_require_timeout
    names=$(FM_STATE_OVERRIDE="$STATE" FM_HOME="${FM_HOME:-${STATE%/*}}" fm_run_timed 3 \
      python3 -B "$FM_WAKE_LIB_DIR/fm-budgets.py" held-alarms </dev/null 2>/dev/null) || names=''
    names=" $names "
    if [ -n "${fm_notice_budget_scope+x}" ]; then fm_notice_budget_scope=$names; fi
  fi
  case "$names" in *" $1 "*) return 0 ;; esac
  return 1
}

# Status, control and terminal failures retain their own evidence. An
# ordinary redraw or another possible-wedge timer for completed work is
# neither a new result nor an instruction to take over the endpoint.
fm_wake_quiet_pane() {  # <window> <bare|wedge>
  local meta task log status boundary generation busy owner
  local FM_BACKEND_VALIDATED_BACKEND FM_BACKEND_VALIDATED_TARGET
  # shellcheck source=/dev/null # Canonical backend root.
  declare -F fm_backend_meta_for_window >/dev/null || . "$FM_WAKE_LIB_DIR/fm-backend.sh"
  fm_backend_meta_for_window "$1" "$STATE" meta || return 1
  task=${meta##*/}; task=${task%.meta}
  fm_notice_deferred_record "$task" notice && return 0
  log="$STATE/$task.status"
  [ -f "$log" ] && [ ! -L "$log" ] && ! compgen -G "$STATE/$task.inbox/*.msg" >/dev/null || return 1
  _fm_wake_require_classify
  status=$(status_last_phase_line "$log") || return 1
  if [ "$(status_line_verb "$status")" != 'done' ]; then
    if [ "$2" = wedge ]; then
      [ -f "$STATE/worker-inventory/$task" ] && fm_wake_idle_wait "$1" wedge
      return
    fi
    [ "$2" = bare ] && [ -f "$STATE/$task.busy-state" ] || return 1
    [ ! -L "$STATE/$task.busy-state" ] && [ ! -L "$STATE/$task.busy-gen" ] || return 1
    # shellcheck source=/dev/null # Separate activity classifier.
    declare -F fm_busy_record_read >/dev/null || . "$FM_WAKE_LIB_DIR/fm-busy-lib.sh"
    busy=$(fm_busy_record_read "$STATE" "$task" 2>/dev/null) || return 1
    case "$busy" in 'busy claude-hook '*|'busy codex-hook '*) ;; *) return 1 ;; esac
    generation=$(fm_backend_meta_exact_value "$meta" busy_gen) || return 1
    owner=$(cksum "$meta" "$log" "$STATE/$task.busy-gen" "$STATE/$task.busy-state") || return 1
    [ -n "$generation" ] && [ "$(fm_busy_current_gen "$STATE" "$task")" = "$generation" ] &&
      fm_backend_validate_task_endpoint "$meta" "$task" 2>/dev/null &&
      [ "$FM_BACKEND_VALIDATED_TARGET" = "$1" ] &&
      _fm_wake_idle_probe "busy:$owner" "$FM_BACKEND_VALIDATED_BACKEND" "$1" "$meta" "$task" "$generation" busy &&
      [ "$owner" = "$(cksum "$meta" "$log" "$STATE/$task.busy-gen" "$STATE/$task.busy-state")" ] &&
      ! compgen -G "$STATE/$task.inbox/*.msg" >/dev/null
    return
  fi
  case "$(fm_backend_meta_exact_value "$meta" kind)" in ship|scout|host) ;; *) return 1 ;; esac
  generation=$(fm_backend_meta_exact_value "$meta" spawn_gen) || return 1
  boundary=$(fm_backend_meta_exact_value "$meta" status_start_bytes) || return 1
  [ -n "$generation" ] && [[ "$boundary" =~ ^[0-9]{1,15}$ ]] || return 1
  LC_ALL=C FM_PHASE="$status" awk -v start="$boundary" '
    { if (offset >= start && $0 == ENVIRON["FM_PHASE"]) found = 1; offset += length($0) + 1 }
    END {exit !found}
  ' "$log"
}

fm_wake_obligation_deferred() { # <obligation-id>
  local marker="$STATE/.obligation-$1" last
  [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
  { IFS= read -r _ && IFS= read -r last; } < "$marker" || return 1
  [ "$last" = 0 ]
}

fm_wake_obligation_task_held() { # <obligation-id> <task> [backlog: producer only]
  local key=$1 task=$2
  fm_notice_operator_held "$task" && return 0
  # Checks of a wait itself or an incomplete park remain eligible during a
  # worker's declared wait. An explicit captain or fleet pause still holds them.
  case "$key" in future-*|pause-*|wait-*|park-*|parked-pane-*|ready-plan-*) fm_task_notice_paused "$task"; return ;; esac
  case "$key" in
    action-*) fm_primary_action_held "$task"; return ;;
  esac
  # A blocker the worker addressed to the primary stays the primary's while
  # the worker waits on something of its own; a wait for the blocker itself
  # supersedes the blocker line and settles this obligation. On 10 Dec a
  # worker's own lint waits held such a blocker unanswered for 151 minutes.
  case "$key" in
    status-*) fm_task_notice_paused "$task" && return 0 ;;
    *) fm_task_notice_paused "$task" reminder && return 0 ;;
  esac
  # Parking the worker endpoint stops its work without settling its decisions.
  # A refused close is the primary's to settle, and the watcher parks the
  # worker because of that refusal, so the park cannot hold its reminder:
  # on 8 Dec eight scouts' follow-up inventories had waited up to 12 days.
  if [[ $key != status-* && $key != close-* ]] && [ -f "$STATE/$task.parked" ]; then
    # shellcheck source=/dev/null # Canonical lint roots.
    declare -F fm_task_parking_confirmed >/dev/null || . "$FM_WAKE_LIB_DIR/fm-backend.sh"
    fm_task_parking_confirmed "$STATE/$task.parked" && return 0
  fi
  [ "${3:-}" = backlog ] && declare -F watch_obligation_task_waiting >/dev/null &&
    watch_obligation_task_waiting "$task" "$key"
}

# Old action descriptions could end on a partial UTF-8 character. The key
# stays actionable even when read cannot decode its description.
fm_primary_action_description() { # <path> <out-var>
  local action_text='' repair=0
  { IFS= read -r action_text < "$1"; } 2>/dev/null || repair=1
  case "${LC_ALL:-${LC_CTYPE:-${LANG:-C}}}" in
    *[Uu][Tt][Ff]-8*|*[Uu][Tt][Ff]8*) ;;
    *)
      local LC_ALL=C
      if [[ "$action_text" == *[$'\200'-$'\377']* ]]; then repair=1; fi ;;
  esac
  if [ "$repair" = 1 ]; then
    action_text=$(python3 -c '
import sys
with open(sys.argv[1], "rb") as stream:
    line = stream.readline().rstrip(b"\n")
sys.stdout.buffer.write(line.decode("utf-8", "replace").encode("utf-8"))
' "$1" 2>/dev/null) || return 1
  fi
  printf -v "$2" '%s' "$action_text"
}

# An open primary action remains due while a worker waits on its own work.
# A pause ordered by the captain explicitly covers the task's primary notices.
fm_primary_action_held() { # <task>
  fm_task_notice_paused "$1"
}

# A test-slot alarm has no ship target. Integration alarms name the exact
# next task even when multiple ships belong to the same request.
fm_wake_operational_task() { # <payload> <out-var>
  local _target=''
  case "$1" in *'next task '*'; owner primary:'*)
    _target=${1#*next task }; _target=${_target%%;*} ;;
  esac
  case "$_target" in ''|[!a-zA-Z0-9]*|*[!a-zA-Z0-9_.-]*) _target='' ;; esac
  printf -v "$2" '%s' "$_target"
}

fm_wake_operational_state() { # <payload> <out-var>
  local _ship _result=due
  fm_wake_operational_task "$1" _ship
  if [ -n "$_ship" ]; then
    if fm_task_notice_paused "$_ship"; then
      _result=held
    else
      # A queue reader may be holding the append lock. On a slow or
      # unavailable backlog, defer this one row and retry on the next poll.
      _fm_wake_require_timeout
      _result=$(fm_run_timed 5 env FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
        python3 -B "$FM_WAKE_LIB_DIR/fm_integration.py" --wake-state "$_ship" 2>/dev/null) || _result=held
      case "$_result" in due|retired) ;; *) _result=held ;; esac
    fi
  fi
  printf -v "$2" '%s' "$_result"
}

# Keep task notices in the queue during a general pause so they can be
# presented after resume, and remote replies while local operation defers
# fleet traffic (config/local-operation), so they are presented when it ends.
# Other notices remain eligible for the actor.
fm_wake_pause_held() { # <kind> <key> <payload>
  local kind=$1 key=$2 payload=$3 task='' rest length config
  if [ "$kind" = signal ] && fm_wake_status_key_map "$key"; then
    fm_notice_deferred_record "${FM_WAKE_STATUS_KEY%.status}" notice
    return
  fi
  if [ "$kind" = stale ] || [ "$kind" = check ]; then
    case "$payload" in
      "stale: $key") fm_wake_quiet_pane "$key" bare; return ;;
      "stale: $key (idle "*"s, possible wedge, escalation "*) fm_wake_quiet_pane "$key" wedge; return ;;
    esac
  fi
  [ "$kind" = check ] || return 1
  case "$key" in
    procevent:remote-reply-*)
      config=${FM_CONFIG_OVERRIDE:-${FM_HOME:-${STATE%/*}}/config}
      [ -e "$config/local-operation" ] || [ -L "$config/local-operation" ]
      return ;;
    obligation:action-*)
      rest=${key#obligation:action-}; length=${rest%%-*}; rest=${rest#*-}
      case "$length" in ''|*[!0-9]*) return 1 ;; esac
      task=${rest:0:length} ;;
    obligation:ready-result-*) task=${key#obligation:ready-result-} ;;
    obligation:ready-failed-*) task=${key#obligation:ready-failed-} ;;
    obligation:ready-plan-*) task=${key#obligation:ready-plan-} ;;
    obligation:status-*|obligation:progress-*|obligation:relay-*|obligation:stale-*|obligation:pause-*|obligation:close-*|obligation:wait-*|obligation:work-*)
      rest=${key#obligation:}; task=${rest#*-} ;;
    primary-action:*|primary-action-orphan:*|test-run-stall:*) rest=${key#*:}; task=${rest%%:*} ;;
    worker-close:*|worker-idle:*|idle-review:*) task=${key#*:} ;;
    ready-work:primary:result:*) rest=${key#ready-work:primary:result:}; task=${rest%%:*} ;;
    budget:operational-progress)
      fm_wake_operational_state "$payload" rest
      [ "$rest" != due ]; return ;;
    budget:*) fm_notice_budget_held "${key#budget:}"; return ;;
    *) return 1 ;;
  esac
  case "$task" in ''|*[!a-zA-Z0-9_.-]*) return 1 ;; esac
  case "$key" in obligation:*) fm_wake_obligation_task_held "${key#obligation:}" "$task"; return ;; esac
  fm_notice_operator_held "$task"
}

# A queue reader can own the append lock. Spend at most one probe budget
# across a pass and sample each unchanged worker only once, including
# failed probes. The cache is local to each reader, never to a watcher
# lifetime. The caller separately rechecks deadlines and instructions.
_fm_wake_idle_probe() {  # <input signature> <backend> <window> <meta> <task> <generation> [mode]
  local seconds=5 verdict=idle
  case "${fm_wake_idle_samples:-}" in
    *"$1"$'\tidle\n'*) return 0 ;;
    *"$1"$'\tdue\n'*) return 1 ;;
  esac
  if [ -n "${fm_wake_idle_samples+x}" ]; then
    [ -n "${fm_wake_idle_deadline:-}" ] || fm_wake_idle_deadline=$((SECONDS + seconds))
    seconds=$((fm_wake_idle_deadline - SECONDS))
    [ "$seconds" -gt 0 ] || return 1
  fi
  # Probe the endpoint and worker activity directly. Neither needs a
  # nested queue read, a claim on a branch row or a supervisor command.
  # shellcheck disable=SC2016 # Arguments expand in the bounded child.
  fm_run_timed "$seconds" bash -c '
    . "$1/fm-backend.sh" && . "$1/fm-busy-lib.sh" &&
      [ "$(fm_backend_agent_state "$2" "$3")" = alive ] &&
      fm_busy_pane_observation "$4" "$5" "$6" "$7" "$8"
  ' _ "$FM_WAKE_LIB_DIR" "$2" "$3" "$4" "$5" "$STATE" "$6" "${7:-stop}" </dev/null 2>/dev/null || verdict=due
  if [ -n "${fm_wake_idle_samples+x}" ]; then fm_wake_idle_samples+="$1"$'\t'"$verdict"$'\n'; fi
  [ "$verdict" = idle ]
}

# A pane observation adds nothing to an already classified worker wait.
# A timer escalation or inconclusive Codex activity also needs a fresh
# bound sample from the watcher. A fault, dialog or status is separate.
# Recheck at every offer, including native Stop delivery before a watcher
# runs. A held row keeps its sequence for receipts and becomes eligible
# again if the proof lapses.
fm_wake_idle_wait() {  # <window> [wedge]
  local window=$1 meta task log line generation boundary since now due until bytes owner file
  local entry sample observed launch target presence verb terminal extra expected mode=stop
  local -a inputs
  local FM_BACKEND_VALIDATED_BACKEND FM_BACKEND_VALIDATED_TARGET
  local interval=${FM_PAUSE_RESURFACE_SECS:-}
  [ -n "$window" ] && [ -f "$FM_WAKE_LIB_DIR/fm-backend.sh" ] || return 1
  # shellcheck source=/dev/null # Separate canonical lint root.
  declare -F fm_backend_meta_for_window >/dev/null || . "$FM_WAKE_LIB_DIR/fm-backend.sh"
  fm_backend_meta_for_window "$window" "$STATE" meta || return 1
  task=${meta##*/}; task=${task%.meta}
  log="$STATE/$task.status"
  inputs=("$meta" "$log" "$STATE/$task.busy-gen")
  # A native Codex observation does not require a stored hook record.
  [ ! -e "$STATE/$task.busy-state" ] || inputs+=("$STATE/$task.busy-state")
  for file in "${inputs[@]}"; do
    [ -f "$file" ] && [ -r "$file" ] && [ ! -L "$file" ] || return 1
  done
  _fm_wake_require_classify || return 1
  # A reported status read error is not a classified declaration.
  entry="$STATE/worker-inventory/$task"
  if [ -f "$entry" ] && [ ! -L "$entry" ] && [ ! -L "$STATE/worker-inventory" ]; then
    inputs+=("$entry")
  else
    entry=''
  fi
  owner=$(cksum "${inputs[@]}") || return 1
  bytes=$(_fm_status_file_size "$log") || return 1
  [ "$bytes" -gt 0 ] && [ "$(fm_wake_signal_seen_size "$STATE" "$log")" = "$bytes" ] || return 1
  status_declared_wait_line "$log" line
  if [ -z "$line" ]; then
    status_worker_wait_verb "$log" >/dev/null || return 1
    line=$(last_status_line "$log") || return 1
  fi
  since=$(status_line_at_epoch "$line") || since=$(fm_path_mtime "$log") || return 1
  interval=${interval:-$FM_PAUSE_RESURFACE_SECS_DEFAULT}
  [[ "$interval" =~ ^[0-9]{1,12}$ && "$since" =~ ^[0-9]{1,12}$ ]] || return 1
  due=$((10#$since + 10#$interval))
  if status_paused_until "$line" until && [ "$until" -lt "$due" ]; then due=$until; fi
  fm_epoch_seconds_to now
  [ "$since" -le "$now" ] || return 1
  fm_backend_validate_task_endpoint "$meta" "$task" 2>/dev/null &&
    [ "$FM_BACKEND_VALIDATED_TARGET" = "$window" ] || return 1
  case "$(fm_backend_meta_exact_value "$meta" kind)" in ship|scout|host) ;; *) return 1 ;; esac
  launch=$(fm_backend_meta_exact_value "$meta" spawn_gen) || return 1
  [ -n "$launch" ] || return 1
  if [ -n "$entry" ] && [ "$FM_BACKEND_VALIDATED_BACKEND" = herdr ]; then
    status_line_verb "$line" expected
    if { IFS=$'\t' read -r sample observed target presence verb terminal extra && ! IFS= read -r extra; } < "$entry" &&
      [[ "$sample" =~ ^[0-9]{1,12}$ && "$terminal" =~ ^[a-zA-Z0-9_.:-]+$ ]] &&
      [ "$terminal" != - ] && [ -z "$extra" ] && [ "$observed" = "$launch" ] &&
      [ "$target" = "$window" ] && [ "$presence" = present ] && [ "$verb" = "$expected" ] &&
      [ "$sample" -ge "$since" ] && [ "$sample" -le "$now" ] && [ "$((now - 10#$sample))" -lt 900 ]; then
      mode='bound-wait'
      # A declared date or configured recheck still owns its deadline.
      # The default age of the pane alone is not a new obligation.
      if [ -z "${FM_PAUSE_RESURFACE_SECS:-}" ] && ! status_paused_until "$line" until; then
        due=$((10#$sample + 900))
      fi
    fi
  fi
  [ "${2:-}" != wedge ] || [ "$mode" = bound-wait ] || return 1
  [ "$now" -lt "$due" ] || return 1
  generation=$(fm_backend_meta_exact_value "$meta" busy_gen) || return 1
  boundary=$(fm_backend_meta_exact_value "$meta" status_start_bytes) || return 1
  [[ "$boundary" =~ ^[0-9]{1,15}$ ]] || return 1
  # A relaunch keeps the status history, even in the same clock second.
  # A later note cannot make a predecessor's declaration current again.
  if [ "$boundary" != 0 ]; then
    LC_ALL=C FM_WAIT_LINE="$line" awk -v start="$boundary" '
      { offset += length($0) + 1
        if (aligned && $0 == ENVIRON["FM_WAIT_LINE"]) found=1
        if (offset == start) aligned=1 }
      END { exit !found }
    ' "$log" || return 1
  fi
  _fm_wake_idle_probe "$mode:$owner" "$FM_BACKEND_VALIDATED_BACKEND" "$window" "$meta" "$task" "$generation" "$mode" || return 1
  fm_epoch_seconds_to now
  [ "$now" -lt "$due" ] && [ "$owner" = "$(cksum "${inputs[@]}")" ] &&
    ! compgen -G "$STATE/$task.inbox/*.msg" >/dev/null
}

# One eligibility decision for queue consumers. A batch member can be
# presented with due work without requesting a turn of its own.
fm_wake_row_decide() { # <kind> <key> <payload> [ack [epoch sequence]]; sets FM_WAKE_ROW_STATE
  local kind=$1 key=$2 payload=$3 mode=${4:-} retired=0
  FM_WAKE_ROW_STATE=due
  if [ "$kind:$key" = check:budget:operational-progress ]; then
    fm_wake_operational_state "$payload" FM_WAKE_ROW_STATE
    if [ "$mode:$FM_WAKE_ROW_STATE" = ack:retired ]; then FM_WAKE_ROW_STATE=due; fi
    return 0
  fi
  if [ "$kind" = stale ] && [ "$payload" = "stale: $key" ] && [ "$mode" != ack ] && fm_wake_idle_wait "$key"; then
    FM_WAKE_ROW_STATE=held
  elif fm_wake_pause_held "$kind" "$key" "$payload"; then
    FM_WAKE_ROW_STATE=held
  elif [ "$kind" = check ]; then
    fm_wake_result_retired "$key" "$payload" "$mode" "${5:-}" "${6:-}" || retired=$?
    if [ "$retired" -eq 0 ]; then
      FM_WAKE_ROW_STATE=retired
    else
      case "$retired:$key" in
        2:test-run-stall:*) FM_WAKE_ROW_STATE=held ;;
        *:informational-summary) FM_WAKE_ROW_STATE=summary ;;
        *:obligation:progress-*) FM_WAKE_ROW_STATE=companion ;;
      esac
    fi
  fi
}

fm_wake_notice_presentable() { # <kind> <key> <payload> [ack]
  fm_wake_row_decide "$@"
  case "$FM_WAKE_ROW_STATE" in due|summary|companion) return 0 ;; *) return 1 ;; esac
}

fm_wake_print_presentable_notices() { # <queue-file> [<clock-observations>]
  local fm_wake_idle_samples='' fm_wake_idle_deadline='' fm_notice_scope='' fm_notice_budget_scope=''
  local line epoch seq kind key payload observations=${2:-/dev/null}
  while IFS= read -r line || [ -n "$line" ]; do
    IFS=$'\t' read -r epoch seq kind key payload <<< "$line"
    if fm_wake_notice_presentable "$kind" "$key" "$payload" '' "$epoch" "$seq"; then
      printf '%s\n' "$line" || return 1
    fi
    [ "$observations" = /dev/null ] ||
      printf '%s-%s %s\n' "$epoch" "$seq" "$FM_WAKE_ROW_STATE" 2>/dev/null >> "$observations" || true
  done < "$1"
}

# The queue lock serializes this view with producers and receivers. The first
# two fields in .wake-presented retain their original identity and meaning.
# The optional third field is the verified start of eligibility, zero for a
# row awaiting its first verified due observation, or "-" for companions.
# A legacy two-field row cannot establish when it first became eligible.
fm_wake_clock_locked() { # <eligibility-observations> <presented-rows> [<presentation-epoch>]
  [ "${FM_DIAGNOSTICS:-1}" != 0 ] && [ -s "$FM_WAKE_QUEUE" ] || return 0
  local clock_tmp now old=/dev/null
  if [ -e "$FM_WAKE_PRESENTED_FILE" ] || [ -L "$FM_WAKE_PRESENTED_FILE" ]; then
    [ -f "$FM_WAKE_PRESENTED_FILE" ] && [ -r "$FM_WAKE_PRESENTED_FILE" ] &&
      [ ! -L "$FM_WAKE_PRESENTED_FILE" ] || return 1
    old=$FM_WAKE_PRESENTED_FILE
  fi
  now=$(date +%s) || return 1
  clock_tmp=$(mktemp "$STATE/.wake-queue.actor-view.XXXXXX") || return 1
  if LC_ALL=C awk -F '\t' -v old="$old" -v observations="$1" \
    -v out="$clock_tmp" -v now="$now" -v shown="${3:-0}" '
    BEGIN {
      while ((read_rc = (getline line < old)) > 0) {
        split(line, fields, " "); id = fields[1]
        first[id] = fields[2]; eligible[id] = fields[3]
      }
      if (read_rc < 0) exit 1
      while ((read_rc = (getline line < observations)) > 0) {
        split(line, fields, " "); state[fields[1]] = fields[2]
      }
      if (read_rc < 0) exit 1
    }
    FILENAME == ARGV[1] {
      if (NF < 5 || $1 !~ /^[0-9]+$/ || $2 !~ /^[0-9]+$/) next
      id = $1 "-" $2
      queued[id] = $0
      if (first[id] > 0 || eligible[id] == "" || eligible[id] == "-") next
      if (state[id] == "held") eligible[id] = 0
      if (state[id] == "due" && eligible[id] == 0) eligible[id] = now
      next
    }
    $1 ~ /^[0-9]+$/ && shown >= $1 && shown <= now {
      id = $1 "-" $2
      if (!(id in queued) || queued[id] != $0 || (first[id] > 0 && first[id] <= shown)) next
      first[id] = shown
      if (eligible[id] == "") eligible[id] = "-"
      print id, $3, shown - $1, (eligible[id] > 0 && eligible[id] != "-" && eligible[id] <= shown ? shown - eligible[id] : "-")
    }
    END {
      for (id in queued) if (id in first) print id, first[id] (eligible[id] == "" ? "" : " " eligible[id]) > out
    }
  ' "$FM_WAKE_QUEUE" "$2" && _fm_atomic_replace "$clock_tmp" "$FM_WAKE_PRESENTED_FILE"; then
    return 0
  fi
  rm -f -- "$clock_tmp"
  return 1
}

# The watcher records a transition it actually observed without holding up an
# offer for a busy queue writer. The receiver revalidates under the queue lock.
fm_wake_clock_observe() (
  [ "${FM_DIAGNOSTICS:-1}" != 0 ] && [ -n "$1" ] || exit 0
  fm_lock_try_acquire "$FM_WAKE_QUEUE_LOCK" || exit 0
  trap 'fm_lock_release "$FM_WAKE_QUEUE_LOCK"' EXIT
  fm_wake_clock_locked <(printf '%s\n' "$1") /dev/null
)

fm_wake_diag_home() {
  [ "${FM_DIAGNOSTICS:-1}" != 0 ] || return 1
  # shellcheck source=/dev/null # Separate lint root.
  . "$FM_WAKE_LIB_DIR/fm-diag.sh"
  local path
  path=$(cd -- "$FM_HOME" && pwd -P) || return 1
  fm_diag_id "home:$path"
}

fm_wake_emit_presentations() { # <actor> <first-presentation-rows> <epoch> <proof>
  local home row kind age eligible_age
  [ -n "$2" ] && home=$(fm_wake_diag_home) || return 0
  # shellcheck source=/dev/null # The home lookup runs in a subshell.
  . "$FM_WAKE_LIB_DIR/fm-diag.sh"
  while read -r row kind age eligible_age; do
    fm_diag_emit wake.present home="$home" actor="$1" row="$row" kind="$kind" age_s="$age" \
      presented_at="$3" eligible_age_s="${eligible_age#-}" proof="$4"
  done <<< "$2"
}

# Load the bounded-execution owner only for callers that need a deadline.
_fm_wake_require_timeout() {
  command -v fm_run_timed >/dev/null 2>&1 && return 0
  # shellcheck source=bin/fm-timeout-lib.sh
  . "$FM_WAKE_LIB_DIR/fm-timeout-lib.sh"
}

# Load the session-lock identity owner only for the auto-arm claim helpers,
# which read the trusted session id beside state/.lock. Sourcing it eagerly
# would pull harness identity machinery into every wake-library consumer.
_fm_wake_require_session_lock() {
  command -v fm_session_lock_recorded_session_id >/dev/null 2>&1 && return 0
  # shellcheck source=/dev/null # Separate lint root; it sources this library in a subshell.
  . "$FM_WAKE_LIB_DIR/fm-session-lock-lib.sh"
}

# Pass a variable name to capture this frame's pid without forking it in $().
# On Bash 3.2, exec a child shell so its PPID identifies this frame, unlike $$.
fm_current_pid() {  # [output-variable]
  local fm_pid
  fm_pid=${BASHPID:-$(exec sh -c 'printf "%s\n" "$PPID"')} || return 1
  case "$fm_pid" in ''|*[!0-9]*|0) return 1 ;; esac
  if [ "$#" -gt 0 ]; then
    printf -v "$1" '%s' "$fm_pid"
  else
    printf '%s\n' "$fm_pid"
  fi
}

# Fork-free stand-in for `$(date +%s)` on the watcher, drain, and lock paths
# that read the clock every cycle.
# printf's %(...)T is a bash 4.2 builtin; stock macOS Bash 3.2 still forks date.
if [ "${BASH_VERSINFO[0]}" -gt 4 ] || { [ "${BASH_VERSINFO[0]}" -eq 4 ] && [ "${BASH_VERSINFO[1]}" -ge 2 ]; }; then
  fm_epoch_seconds_to() { printf -v "$1" '%(%s)T' -1; }
else
  fm_epoch_seconds_to() { printf -v "$1" '%s' "$(date +%s)"; }
fi

# A zombie retains its PID but cannot hold a lock or run a listener. Treat only
# positively observed exit states as dead; an unreadable state stays uncertain.
fm_pid_alive() {
  local pid=$1 stat proc_root
  case "$pid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  kill -0 "$pid" 2>/dev/null || return 1
  proc_root=${FM_PROC_ROOT_OVERRIDE:-/proc}
  if [ -r "$proc_root/$pid/stat" ] && IFS= read -r stat < "$proc_root/$pid/stat"; then
    stat=${stat##*)}
  else
    stat=$(ps -o stat= -p "$pid" 2>/dev/null) || stat=
  fi
  stat=${stat#"${stat%%[![:space:]]*}"}
  case "$stat" in Z*|X*) return 1 ;; esac
  return 0
}

fm_pid_identity() {  # <pid> [<output-variable>]
  local pid=$1 out proc_root stat_line starttime cmdline_hex identity_key _fmpi_result
  local -a stat_fields
  case "$pid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  proc_root=${FM_PROC_ROOT_OVERRIDE:-/proc}
  # Prefer a Linux-compatible /proc when present: stat field 22 (starttime, clock ticks since boot) is
  # immune to the wall-clock steps that re-render the ps lstart fallback's date
  # (observed as WSL2 btime drift) and would evict a live watcher; combining the
  # full NUL-separated cmdline keeps PID reuse a mismatch even on a tick collision.
  # Git Bash/MSYS exposes these compatible files but its Cygwin ps rejects the
  # portable fallback's -o fields, so capability detection must not key on uname.
  if [ -r "$proc_root/$pid/stat" ] && [ -r "$proc_root/$pid/cmdline" ]; then
    IFS= read -r stat_line < "$proc_root/$pid/stat" 2>/dev/null || return 1
    # After the final comm delimiter, array index 19 is proc stat field 22.
    read -r -a stat_fields <<< "${stat_line##*)}"
    [ "${#stat_fields[@]}" -ge 20 ] || return 1
    starttime=${stat_fields[19]}
    case "$starttime" in
      ''|*[!0-9]*) return 1 ;;
    esac
    cmdline_hex=$(exec perl -e '
      open my $input, "<:raw", $ARGV[0] or exit 1;
      local $/;
      my $bytes = <$input>;
      exit 1 unless defined $bytes;
      print unpack("H*", $bytes);
    ' -- "$proc_root/$pid/cmdline" 2>/dev/null) || return 1
    [ -n "$cmdline_hex" ] || return 1
    identity_key='proc-starttime'
    [ "$_FM_UNAME" != Linux ] || identity_key='linux-starttime'
    _fmpi_result="$identity_key=$starttime cmdline-hex=$cmdline_hex"
    if [ -n "${2:-}" ]; then printf -v "$2" '%s' "$_fmpi_result"; else printf '%s\n' "$_fmpi_result"; fi
    return 0
  fi
  # Pin LC_ALL=C so lstart's date format is locale-invariant: the identity is
  # written under one locale but re-read under the machine's ambient locale, which
  # would otherwise mismatch on a non-C locale (e.g. ko_KR) and reject a live watcher.
  # Pin COLUMNS wide so the command column is never cut to the ambient terminal
  # width: the identity is written from a wide shell but re-read inside a
  # narrow-COLUMNS hook, where a truncated command would likewise reject a live
  # watcher (issue #799). This mirrors fm_pending_reply_pid_identity, which pins the
  # same width for the same reason.
  out=$(COLUMNS=10000 LC_ALL=C ps -p "$pid" -o lstart= -o command= 2>/dev/null) || return 1
  [ -n "$out" ] || return 1
  if [ -n "${2:-}" ]; then
    _fmpi_result=$(printf '%s\n' "$out" | sed 's/^[[:space:]]*//') || return 1
    printf -v "$2" '%s' "$_fmpi_result"
  else
    printf '%s\n' "$out" | sed 's/^[[:space:]]*//'
  fi
}

fm_path_mtime() {
  if [ "$_FM_UNAME" = Darwin ]; then
    /usr/bin/stat -f %m "$1" 2>/dev/null
  else
    stat -c %Y "$1" 2>/dev/null
  fi
}

fm_path_age() {
  local path=$1 m now
  m=$(fm_path_mtime "$path") || { echo 999999; return; }
  fm_epoch_seconds_to now
  echo $(( now - m ))
}

# fm_poll_derived_grace [poll-seconds]
# Default guard-grace derivation: max(300, poll + 60). A watcher touches its
# liveness beacon once per poll cycle, so a fixed 300s grace stops correctly
# bounding staleness once the poll cadence reaches or exceeds it; growing the
# default with the cadence while keeping the historical 300s floor for the
# common short-poll case fixes that without a caller-specific constant.
# Defaults to $FM_POLL (fm-watch.sh's own poll env var) when no argument is
# given, so a caller with no independent notion of the poll cadence still
# derives the same default fm-watch.sh itself would use.
# docs/turnend-guard.md "Guard grace and the poll cadence" is the single owner
# of the rationale; every FM_GUARD_GRACE default should derive from this.
fm_poll_derived_grace() {
  local poll=${1:-${FM_POLL:-15}} margin=60 derived
  case "$poll" in ''|*[!0-9]*) poll=15 ;; esac
  derived=$((poll + margin))
  [ "$derived" -ge 300 ] || derived=300
  printf '%s\n' "$derived"
}

# fm_watcher_stall_bound [poll-seconds]
# Hard bound on a live watcher holder's beacon age: FM_WATCHER_STALL_BOUND,
# defaulting to 3x the watcher's stale grace (FM_WATCHER_STALE_GRACE, else
# FM_GUARD_GRACE, else fm_poll_derived_grace). Under it a live holder with a
# stale beacon is a slow cycle; at or past it bin/fm-watch.sh evicts that holder
# and bin/fm-watch-arm.sh stops following it, so both read this one definition.
fm_watcher_stall_bound() {
  local poll=${1:-${FM_POLL:-15}} grace
  grace=${FM_WATCHER_STALE_GRACE:-${FM_GUARD_GRACE:-$(fm_poll_derived_grace "$poll")}}
  printf '%s\n' "${FM_WATCHER_STALL_BOUND:-$((grace * 3))}"
}

# fm_watcher_lock_unheld <state>
# True when the watcher lock or its symlinked owner directory is absent, or when
# the existing lock records no pid at all. Any non-empty pid remains held here;
# its syntax, liveness, ownership metadata, and identity are health concerns.
fm_watcher_lock_unheld() {
  local state=$1 lockdir pid
  lockdir="$state/.watch.lock"
  [ ! -e "$lockdir" ] && return 0
  [ ! -e "$lockdir/pid" ] && return 0
  pid=$(cat "$lockdir/pid" 2>/dev/null) || return 1
  [ -z "$pid" ]
}

FM_WATCHER_MATCHED_IDENTITY=
fm_watcher_lock_matches_pid() {
  local state=$1 watch_path=$2 pid=$3 home=${4:-$FM_HOME} lockdir lock_home lock_path lock_identity current_identity
  FM_WATCHER_MATCHED_IDENTITY=
  lockdir="$state/.watch.lock"
  lock_home=$(cat "$lockdir/fm-home" 2>/dev/null || true)
  lock_path=$(cat "$lockdir/watcher-path" 2>/dev/null || true)
  lock_identity=$(cat "$lockdir/pid-identity" 2>/dev/null || true)
  [ "$lock_home" = "$home" ] || return 1
  [ "$lock_path" = "$watch_path" ] || return 1
  [ -n "$lock_identity" ] || return 1
  current_identity=$(fm_pid_identity "$pid") || return 1
  [ "$current_identity" = "$lock_identity" ] || return 1
  FM_WATCHER_MATCHED_IDENTITY=$lock_identity
}

FM_WATCHER_HEALTHY_PID=
FM_WATCHER_HEALTHY_IDENTITY=
fm_watcher_healthy() {
  local state=$1 watch_path=$2 grace=${3:-${FM_GUARD_GRACE:-300}} home=${4:-$FM_HOME} lockdir beat pid identity age
  FM_WATCHER_HEALTHY_PID=
  FM_WATCHER_HEALTHY_IDENTITY=
  lockdir="$state/.watch.lock"
  beat="$state/.last-watcher-beat"
  pid=$(cat "$lockdir/pid" 2>/dev/null || true)
  fm_pid_alive "$pid" || return 1
  fm_watcher_lock_matches_pid "$state" "$watch_path" "$pid" "$home" || return 1
  identity=$FM_WATCHER_MATCHED_IDENTITY
  age=$(fm_path_age "$beat")
  [ "$age" -lt "$grace" ] || return 1
  # shellcheck disable=SC2034 # Read by callers after fm_watcher_healthy returns.
  FM_WATCHER_HEALTHY_PID=$pid
  # shellcheck disable=SC2034 # Read by callers after fm_watcher_healthy returns.
  FM_WATCHER_HEALTHY_IDENTITY=$identity
  return 0
}

# fm_watcher_healthy above is the PID-STRICT primitive: true only when a live,
# identity-matched watcher PROCESS holds this home's lock with a fresh beacon. The
# arm layer (bin/fm-watch-arm.sh, bin/fm-claude-stop-autoarm.sh) needs exactly
# that - it decides whether to start, attach to, or replace a real watcher
# process, so a leftover beacon must never satisfy it. bin/fm-turnend-guard.sh
# also keeps this strict check because it fires at the turn boundary where the
# auto-arm brings a fresh watcher up. The pull warning (bin/fm-guard.sh) fires
# mid-turn, where the auto-arm model runs no watcher at all, so it wants a
# different, model-aware question:

# fm_supervision_model
# Print the supervision model of this home's PRIMARY harness:
#   autoarm     Claude's Stop-hook auto-arm and Cursor's stop-hook park: the
#               watcher is armed at each turn end and exits on its wake, so it
#               runs only BETWEEN turns. Mid-turn a fresh beacon with no live
#               watcher process is healthy, and a stale beacon is still healthy
#               while a Claude auto-arm generation explains the gap
#               (fm_autoarm_midturn_healthy).
#   extension   Pi (and): .pi/extensions/fm-primary-pi-watch.ts owns
#               continuity. It tears the watcher down on every actionable wake and
#               spawns the replacement itself, so a genuinely unheld singleton lock
#               is healthy during that hand-off only with extension ownership and a
#               fresh beacon. Any held but unhealthy lock remains down.
#   persistent  every other harness (codex foreground checkpoint, opencode/grok
#               background arm, tmux, unknown): the watcher runs as a tracked live
#               process, so a live identity-matched pid is the real liveness signal.
# FM_SUPERVISION_MODEL overrides detection (tests, and callers that already know
# the harness). Otherwise bin/fm-harness.sh is the single detection owner, so this
# stays consistent with the harness-specific repair line the guards already emit.
fm_supervision_model() {
  fm_supervision_model_set
  printf '%s\n' "$FM_SUPERVISION_MODEL_VALUE"
}

# The same answer in FM_SUPERVISION_MODEL_VALUE, without a subshell. A process
# keeps its harness for life, so the detection runs once per process: guards
# and watcher-health polls ask on every check, and each detection walks the
# process ancestry.
FM_SUPERVISION_MODEL_VALUE=
FM_SUPERVISION_MODEL_DETECTED=
fm_supervision_model_set() {
  local harness
  case "${FM_SUPERVISION_MODEL:-}" in
    autoarm|persistent) FM_SUPERVISION_MODEL_VALUE=$FM_SUPERVISION_MODEL; return 0 ;;
  esac
  if [ -z "$FM_SUPERVISION_MODEL_DETECTED" ]; then
    harness=$("$FM_WAKE_LIB_DIR/fm-harness.sh" 2>/dev/null || printf unknown)
    case "$harness" in
      claude) FM_SUPERVISION_MODEL_DETECTED=autoarm ;;
      *) FM_SUPERVISION_MODEL_DETECTED=persistent ;;
    esac
  fi
  FM_SUPERVISION_MODEL_VALUE=$FM_SUPERVISION_MODEL_DETECTED
}

# Away-mode supervision evidence. While state/.afk exists the away-mode daemon
# (bin/fm-supervise-daemon.sh) owns supervision: it runs bin/fm-watch.sh
# one-shot, so the watcher exits on EVERY wake and the daemon starts its
# replacement. Between those cycles no watcher process holds the watch lock,
# with nothing at all wrong - the supervisor is the daemon, and the watcher is
# its restarting child.
#
# fm_afk_daemon_owns_supervision <state>
# True when away mode is active AND a live, identity-matched daemon holds this
# home's singleton daemon lock. The identity match is the same discipline the
# watcher lock uses (fm_watcher_lock_matches_pid): a recycled pid, a lock left
# by a killed daemon, or a daemon that never recorded its identity all fail it,
# so only a daemon process that is genuinely still running counts as ownership.
# This proves an OWNER, never freshness: callers keep their own beacon test, so
# a daemon that stops restarting its watcher still fails supervision once the
# beacon passes grace.
fm_afk_daemon_owns_supervision() {
  local state=$1 lockdir pid recorded current
  [ -e "$state/.afk" ] || return 1
  lockdir="$state/.supervise-daemon.lock"
  pid=$(cat "$lockdir/pid" 2>/dev/null) || return 1
  fm_pid_alive "$pid" || return 1
  recorded=$(cat "$lockdir/pid-identity" 2>/dev/null) || return 1
  [ -n "$recorded" ] || return 1
  current=$(fm_pid_identity "$pid" 2>/dev/null) || return 1
  [ -n "$current" ] || return 1
  [ "$current" = "$recorded" ]
}

# fm_afk_mode <state>
# The single owner of reading state/.afk's declared mode. Always prints
# exactly one of "away" or "quiet" and always succeeds - every caller gets a
# definitive answer, never an error to handle. Presence/liveness stays owned
# by fm_afk_daemon_owns_supervision and the raw `-e "$state/.afk"` checks
# throughout the tree; this is the mode of an ALREADY-present flag.
# "away" (today's return-on-any-unmarked-message behavior) is the safe
# default: missing, empty, unreadable, or unrecognized content, and the
# legacy bare-epoch-timestamp content written before mode existed, all read
# as "away". Only an exact first-line "quiet" ever reads as "quiet" -
# kunchenguid/firstmate#2356's standing captain-present quiet mode, entered
# only through /quiet and exited only through an explicit /quiet off
# (SUPERVISOR.md section 8's away-mode stub).
fm_afk_mode() {
  local state=$1 mode
  mode=$(head -n 1 "$state/.afk" 2>/dev/null) || { printf '%s\n' away; return 0; }
  case "$mode" in
    quiet) printf '%s\n' quiet ;;
    *) printf '%s\n' away ;;
  esac
}

# fm_watcher_supervision_verdict <state> <watch-path> [grace] [home] [root]
# Model-aware "is supervision healthy right now" verdict for the pull warning
# guard (bin/fm-guard.sh), NOT the arm layer or the turn-end guard. Sets:
#   FM_WATCHER_VERDICT_OK      true when supervision is healthy for this model
#   FM_WATCHER_VERDICT_REASON  when not ok, the true failing condition:
#                              no-watcher   - a live watcher process is the real
#                                             signal for this model but none holds
#                                             the lock (the beacon is still fresh)
#                              stale-beacon - the beacon is stale beyond grace or
#                                             absent (a genuine supervision lapse)
# autoarm: a fresh beacon within grace is healthy even with no live watcher,
# because the watcher only runs between turns. A stale beacon is still healthy
# while fm_autoarm_midturn_healthy proves a Claude auto-arm generation
# explains the gap (a rewake bound to the current recovery generation and
# live session lock), because turn-end re-arms.
# Without that proof a stale or absent beacon is a genuine lapse.
# extension: a live identity-matched watcher is the ordinary healthy state, but a
# genuinely unheld lock is also healthy while the beacon is fresh AND a live Pi
# session provably owns continuity (fm_extension_owns_supervision: the Pi or the
# omp extension pair, whichever the lock-owning session recorded) - that is the
# extension's own tear-down-and-respawn hand-off, which it retries and escalates
# itself. A lock with any recorded pid remains down if the strict health check fails.
# Without ownership proof an unheld lock is down exactly as before, so an unloaded,
# version-drifted, or exited Pi session still alarms immediately, and a cycle the
# extension never restores still alarms once the beacon passes grace.
# persistent: require a live identity-matched watcher with a fresh beacon
# (fm_watcher_healthy); a fresh leftover beacon with no live watcher is still down.
# shellcheck disable=SC2034 # Read by callers after the function returns.
FM_WATCHER_VERDICT_OK=false
# shellcheck disable=SC2034 # Read by callers after the function returns.
FM_WATCHER_VERDICT_REASON=stale-beacon
fm_watcher_supervision_verdict() {
  local state=$1 watch=$2 grace=${3:-${FM_GUARD_GRACE:-300}} home=${4:-$FM_HOME}
  local root=${5:-$FM_ROOT}
  local beat age fresh=false model
  FM_WATCHER_VERDICT_OK=false
  FM_WATCHER_VERDICT_REASON=stale-beacon
  beat="$state/.last-watcher-beat"
  age=$(fm_path_age "$beat")
  case "$age" in
    ''|*[!0-9]*) ;;
    *) [ "$age" -lt "$grace" ] && fresh=true ;;
  esac
  fm_supervision_model_set
  model=$FM_SUPERVISION_MODEL_VALUE
  if [ "$model" = autoarm ]; then
    if [ "$fresh" = true ] || fm_autoarm_midturn_healthy "$state" "$grace"; then
      FM_WATCHER_VERDICT_OK=true
    fi
    return 0
  fi
  if fm_watcher_healthy "$state" "$watch" "$grace" "$home"; then
    # shellcheck disable=SC2034 # Read by callers after the function returns.
    FM_WATCHER_VERDICT_OK=true
  elif [ "$model" = persistent ] \
    && FM_HOME="$home" FM_ROOT_OVERRIDE="$root" FM_STATE_OVERRIDE="$state" \
      "$FM_WAKE_LIB_DIR/fm-codex-stop-autoarm.sh" --handling >/dev/null 2>&1; then
    # Only the opt-in Codex binding can explain this queue-to-handling gap.
    # No receipt ever acknowledges the durable events on the model's behalf.
    # shellcheck disable=SC2034 # Read by callers after the function returns.
    FM_WATCHER_VERDICT_OK=true
  elif [ "$fresh" = true ]; then
    # shellcheck disable=SC2034 # Read by callers after the function returns.
    FM_WATCHER_VERDICT_REASON=no-watcher
  fi
  return 0
}

# Generic link locks keep pid numeric for older readers. A separate birth
# record follows each PID, so an atomic pid rename also selects the successor's
# already published identity. Never use a command line here: exec can change
# it while a lock remains owned. The watcher has its own pid-identity contract.
# Return 0 with a birth, 1 for a proven exit and 2 for uncertain evidence.
fm_lock_process_birth() {  # <pid> -> FM_LOCK_PROCESS_BIRTH
  local pid=$1 root=${FM_PROC_ROOT_OVERRIDE:-/proc} raw boot observed state weekday month day clock year extra
  local -a fields
  FM_LOCK_PROCESS_BIRTH=
  [[ $pid =~ ^[1-9][0-9]{0,9}$ ]] || return 2
  if [ -r "$root/$pid/stat" ]; then
    # Field 22 is stable across exec and clock changes. The command name
    # can itself contain spaces and closing parentheses.
    IFS= read -r raw 2>/dev/null < "$root/$pid/stat" || return 2
    [[ "$raw" = "$pid ("*") "* ]] || return 2
    IFS=' ' read -r -a fields <<< "${raw##*) }"
    [ "${#fields[@]}" -ge 20 ] || return 2
    case "${fields[0]}" in Z|X) return 1 ;; esac
    IFS= read -r boot 2>/dev/null < "$root/sys/kernel/random/boot_id" || return 2
    FM_LOCK_PROCESS_BIRTH=linux:$boot:${fields[19]}
  else
    # Stock macOS ps supplies the absolute start time to one second. A
    # same-second collision is indistinguishable and stays held.
    raw=$(LC_ALL=C TZ=UTC0 COLUMNS=256 ps -p "$pid" -o pid= -o stat= -o lstart= 2>/dev/null) || return 2
    [[ "$raw" != *$'\n'* ]] || return 2
    IFS=$' \t' read -r observed state weekday month day clock year extra <<< "$raw"
    [ "$observed" = "$pid" ] && [ -z "$extra" ] || return 2
    case "$state" in Z*|X*) return 1 ;; esac
    day=${day#0}
    FM_LOCK_PROCESS_BIRTH="ps:$weekday $month $day $clock $year"
  fi
  fm_lock_birth_valid "$FM_LOCK_PROCESS_BIRTH" || return 2
}

fm_lock_birth_valid() {
  local linux='^linux:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}:[0-9]{1,20}$'
  local civil='^ps:(Mon|Tue|Wed|Thu|Fri|Sat|Sun) (Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) ([1-9]|[12][0-9]|3[01]) ([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9] [0-9]{4}$'
  [[ "$1" =~ $linux || "$1" =~ $civil ]]
}

fm_lock_publish_birth() {  # <owner-directory> <pid>
  local file="$1/pid-birth.$2" birth=unknown
  [ ! -L "$file" ] && { [ ! -e "$file" ] || [ -f "$file" ]; } || return 1
  if fm_lock_process_birth "$2"; then birth=$FM_LOCK_PROCESS_BIRTH; fi
  printf '%s\n' "$birth" > "$file"
}

# The PID check alone must not let a late release, role assignment or
# handoff act for a different process. Legacy records have no companion.
fm_lock_birth_matches() {  # <owner-directory> <pid>
  local file="$1/pid-birth.$2" stored
  [ -e "$file" ] || [ -L "$file" ] || return 0
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  fm_lock_read_value stored "$file"
  [ "$stored" != unknown ] || return 0
  fm_lock_process_birth "$2" && [ "$stored" = "$FM_LOCK_PROCESS_BIRTH" ]
}

# PID-only locks predate the birth record. Only a start clearly later than
# publication proves reuse. Allow for whole-second clocks and rounded uptime.
# This slower conversion is never needed for a new lock.
fm_lock_legacy_reused() {  # <pid-file> <pid> <current birth>
  LC_ALL=C python3 -B - "$1" "$2" "$3" "${FM_PROC_ROOT_OVERRIDE:-/proc}" 2>/dev/null <<'PY'
import calendar, os, stat, sys, time
path, pid, birth, root = sys.argv[1:]
info = os.lstat(path)
if not stat.S_ISREG(info.st_mode) or info.st_mtime <= 0:
    sys.exit(1)
if birth.startswith("linux:"):
    with open(root + "/stat") as source:
        boot = int(next(line for line in source if line.startswith("btime ")).split()[1])
    started = boot + int(birth.rsplit(":", 1)[1]) / os.sysconf("SC_CLK_TCK")
else:
    started = calendar.timegm(time.strptime(birth[3:], "%a %b %d %H:%M:%S %Y"))
with open(path) as source:
    sys.exit(0 if info.st_mtime + 2 < started <= time.time() and
             os.path.samestat(info, os.fstat(source.fileno())) and source.read().strip() == pid else 1)
PY
}

fm_lock_owner_gone() {  # <lock-directory> <recorded pid>
  local dir=$1 pid=$2 file="$1/pid-birth.$2" stored rc=0 diagnostic
  if [ -z "$pid" ]; then
    # Only an absent or truly empty PID may age out as an interrupted
    # acquisition. A failed read or an invalid record proves no exit.
    [ ! -L "$dir/pid" ] || return 1
    [ ! -d "$dir" ] || [ -x "$dir" ] || return 1
    [ ! -e "$dir/pid" ] || { [ -f "$dir/pid" ] && [ -r "$dir/pid" ] && [ ! -s "$dir/pid" ]; }
    return
  fi
  [[ "$pid" =~ ^[1-9][0-9]{0,9}$ ]] || return 1
  # A different user's service can deny a zero-signal probe. Only ESRCH
  # proves absence. No signal is sent to the occupant of a reused PID.
  if ! kill -0 "$pid" 2>/dev/null; then
    diagnostic=$(LC_ALL=C kill -0 "$pid" 2>&1) || :
    case "$diagnostic" in *'No such process'*) return 0 ;; esac
  fi
  fm_lock_process_birth "$pid" || rc=$?
  case "$rc" in 1) return 0 ;; 0) ;; *) return 1 ;; esac
  if [ ! -e "$file" ] && [ ! -L "$file" ]; then
    fm_lock_legacy_reused "$dir/pid" "$pid" "$FM_LOCK_PROCESS_BIRTH"
    return
  fi
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  fm_lock_read_value stored "$file"
  fm_lock_birth_valid "$stored" &&
    [ "${stored%%:*}" = "${FM_LOCK_PROCESS_BIRTH%%:*}" ] &&
    [ "$stored" != "$FM_LOCK_PROCESS_BIRTH" ]
}

# Unlink the recorded files and any selected stray links, then try to remove
# the empty directory in the same process.
fm_lock_remove_known_dir() {  # <lockdir> [<stray-link> ...]
  local lockdir=$1
  shift
  perl -e '
    my $directory = shift;
    if (opendir(my $dh, $directory)) {
      unlink map { "$directory/$_" } grep { /^pid-birth\.[0-9]+\z/ } readdir($dh);
      closedir($dh);
    }
    unlink @ARGV;
    exit(rmdir($directory) ? 0 : 1);
  ' -- "$lockdir" \
    "$lockdir/pid" \
    "$lockdir/pid.next" \
    "$lockdir/fm-home" \
    "$lockdir/pid-identity" \
    "$lockdir/session-identity" \
    "$lockdir/role" \
    "$lockdir/watcher-path" \
    "$@" 2>/dev/null
}

fm_lock_set_role() {
  local lockdir=$1 role=$2 current pid back
  case "$role" in
    autoarm|terminal-check|task-spawn|forced-teardown) : ;;
    *) return 1 ;;
  esac
  fm_current_pid current || return 1
  fm_lock_read_value pid "$lockdir/pid"
  [ "$pid" = "$current" ] || return 1
  fm_lock_birth_matches "$lockdir" "$current" || return 1
  printf '%s\n' "$role" > "$lockdir/role" 2>/dev/null || return 1
  back=$(cat "$lockdir/role" 2>/dev/null || true)
  [ "$back" = "$role" ]
}

fm_lock_role() {
  cat "$1/role" 2>/dev/null
}

# The lock and owner-link helpers below come in pairs: a *_to form assigns its
# result to <output-variable>, so the acquire and release paths that every
# watcher cycle runs pay no command-substitution subshell around it, and the
# plain form prints the same value for callers that want it on stdout.
fm_lock_abs_path_to() {  # <output-variable> <path>
  local fm_lock_abs_dir fm_lock_abs_base
  fm_dirname_to fm_lock_abs_dir "$2"
  fm_basename_to fm_lock_abs_base "$2"
  fm_lock_abs_dir=$(cd "$fm_lock_abs_dir" 2>/dev/null && pwd -P) || return 1
  printf -v "$1" '%s/%s' "$fm_lock_abs_dir" "$fm_lock_abs_base"
}

fm_lock_abs_path() {
  local path
  fm_lock_abs_path_to path "$1" || return 1
  printf '%s\n' "$path"
}

fm_lock_owner_dir_to() {  # <output-variable> <lockdir>
  local fm_lock_owner_abs fm_lock_owner_made
  fm_lock_abs_path_to fm_lock_owner_abs "$2" || return 1
  fm_lock_owner_made=$(mktemp -d "${fm_lock_owner_abs}.owner.XXXXXX" 2>/dev/null) || return 1
  printf -v "$1" '%s' "$fm_lock_owner_made"
}

fm_lock_owner_dir() {
  local ownerdir
  fm_lock_owner_dir_to ownerdir "$1" || return 1
  printf '%s\n' "$ownerdir"
}

# Read a lock value without letting a disappearing file terminate an errexit shell.
# Preserve embedded newlines and trim trailing newlines, like command substitution.
fm_lock_read_value() {  # <output-variable> <path>
  local fm_lock_output=$1 fm_lock_file=$2 fm_lock_value=
  if [ -f "$fm_lock_file" ] && [ ! -L "$fm_lock_file" ] &&
    IFS= read -r -d '' fm_lock_value 2>/dev/null < "$fm_lock_file"; then
    fm_lock_value=
  fi
  while [[ "$fm_lock_value" == *$'\n' ]]; do fm_lock_value=${fm_lock_value%$'\n'}; done
  printf -v "$fm_lock_output" '%s' "$fm_lock_value"
}

fm_lock_prepare_owner() {
  local ownerdir=$1 mypid back
  fm_current_pid mypid || return 1
  fm_lock_publish_birth "$ownerdir" "$mypid" || return 1
  printf '%s\n' "$mypid" > "$ownerdir/pid" 2>/dev/null || return 1
  fm_lock_read_value back "$ownerdir/pid"
  [ "$back" = "$mypid" ]
}

fm_lock_link_owner_to() {  # <output-variable> <lockdir>
  local fm_lock_link_target fm_lock_link_dir
  fm_lock_link_target=$(readlink "$2" 2>/dev/null) || return 1
  [ -n "$fm_lock_link_target" ] || return 1
  case "$fm_lock_link_target" in
    /*) ;;
    *)
      fm_dirname_to fm_lock_link_dir "$2"
      fm_lock_link_target="$fm_lock_link_dir/$fm_lock_link_target"
      ;;
  esac
  printf -v "$1" '%s' "$fm_lock_link_target"
}

fm_lock_link_owner() {
  local owner
  fm_lock_link_owner_to owner "$1" || return 1
  printf '%s\n' "$owner"
}

# True when the link <lockdir> names <ownerdir>. A link that resolves to the
# very directory <ownerdir> names answers yes without forking readlink, which
# the acquire and release paths ask several times a cycle; only a link that
# does not resolve there, such as one whose owner a reaper renamed to its
# tombstone, falls back to comparing the recorded target text.
fm_lock_points_to_owner() {
  local lockdir=$1 ownerdir=$2 actual
  [ -L "$lockdir" ] || return 1
  if [ -n "$ownerdir" ] && [ -d "$ownerdir" ] && [ ! -L "$ownerdir" ] \
    && [ "$lockdir" -ef "$ownerdir" ]; then
    return 0
  fi
  actual=$(readlink "$lockdir" 2>/dev/null) || return 1
  [ "$actual" = "$ownerdir" ]
}

fm_lock_discard_owner() {
  local ownerdir=$1 stray
  [ -n "$ownerdir" ] || return 0
  # A losing acquirer's ln -s once followed the lock link and left its own link
  # in here. rmdir then failed, and every later acquisition walked the leftover
  # again with several forks, so clear such links before removing the directory.
  for stray in "$ownerdir"/.*.owner.* "$ownerdir"/*.owner.*; do
    [ -L "$stray" ] && set -- "$@" "$stray"
  done
  fm_lock_remove_known_dir "$@" || true
}

fm_lock_remove_stray_owner_link() {
  local lockdir=$1 ownerdir=$2 stray
  stray="$lockdir/$(basename "$ownerdir")"
  if [ -L "$stray" ] && [ "$(readlink "$stray" 2>/dev/null || true)" = "$ownerdir" ]; then
    rm -f "$stray" 2>/dev/null || true
  fi
}

fm_lock_claim_blocked_by_steal() {
  local lockdir=$1 allowed_steal_owner=${2:-} steal
  steal="$lockdir.steal"
  [ -e "$steal" ] || [ -L "$steal" ] || return 1
  if [ -n "$allowed_steal_owner" ] && fm_lock_points_to_owner "$steal" "$allowed_steal_owner"; then
    return 1
  fi
  return 0
}

fm_lock_claim() {
  local lockdir=$1 ownerdir=$2 allowed_steal_owner=${3:-} mypid back
  fm_current_pid mypid || return 1
  # The complete owner record was published before linking. Never truncate
  # the visible PID while another process is checking the claim.
  [ -e "$ownerdir/pid" ] || fm_lock_prepare_owner "$ownerdir" || return 1
  fm_lock_read_value back "$ownerdir/pid"
  if [ "$back" != "$mypid" ]; then
    fm_lock_discard_owner "$ownerdir"
    return 1
  fi
  if ! fm_lock_points_to_owner "$lockdir" "$ownerdir"; then
    fm_lock_discard_owner "$ownerdir"
    return 1
  fi
  if fm_lock_claim_blocked_by_steal "$lockdir" "$allowed_steal_owner"; then
    if fm_lock_points_to_owner "$lockdir" "$ownerdir"; then
      rm -f "$lockdir" 2>/dev/null || true
    fi
    fm_lock_discard_owner "$ownerdir"
    return 1
  fi
  return 0
}

# fm_lock_reap_abandoned_owners <lockdir> <own-ownerdir>
# Run by a process that has just won <lockdir>. A process killed between
# creating its owner directory and linking or discarding it (a bounded startup
# sweep stopped mid-acquire, say) leaves an unlinked <lockdir>.owner.* behind
# that no claim or release path ever names again. Remove only a directory the
# lock link does not name whose recorded pid is dead and which is not a fresh
# mid-acquire, the same evidence fm_lock_recheck_stale_owner demands of a
# linked owner, and only a fm_lock_reap_dead_link tombstone whose reaper is dead
# and whose original owner the link no longer names, since a tombstone the link
# still needs is how a later reaper re-elects itself. A potentially live
# original owner always keeps its directory.
fm_lock_reap_abandoned_owners() {
  local lockdir=$1 own=$2 candidate pid
  for candidate in "${own%.owner.*}".owner.*; do
    [ "$candidate" != "$own" ] || continue
    [ -d "$candidate" ] && [ ! -L "$candidate" ] || continue
    fm_lock_points_to_owner "$lockdir" "$candidate" && continue
    case "$candidate" in
      *.reaped.*)
        pid=${candidate##*.reaped.}
        case "$pid" in ''|*[!0-9]*) continue ;; esac
        fm_pid_alive "$pid" && continue
        fm_lock_points_to_owner "$lockdir" "${candidate%.reaped.*}" && continue
        ;;
      *)
        fm_lock_read_value pid "$candidate/pid"
        fm_lock_owner_gone "$candidate" "$pid" || continue
        fm_lock_mid_acquire_is_fresh "$candidate" "$pid" && continue
        ;;
    esac
    fm_lock_discard_owner "$candidate"
  done
}

fm_lock_try_create() {
  local lockdir=$1 allowed_steal_owner=${2:-} ownerdir
  FM_LOCK_OWNER_DIR=
  if [ -e "$lockdir" ] || [ -L "$lockdir" ]; then
    return 1
  fi
  fm_lock_owner_dir_to ownerdir "$lockdir" || return 1
  if ! fm_lock_prepare_owner "$ownerdir"; then
    fm_lock_discard_owner "$ownerdir"
    return 1
  fi
  # -n: when another acquirer linked the lock after the check above, fail
  # instead of following its link and creating ours inside its owner directory.
  if ln -sn "$ownerdir" "$lockdir" 2>/dev/null && fm_lock_points_to_owner "$lockdir" "$ownerdir"; then
    if fm_lock_claim "$lockdir" "$ownerdir" "$allowed_steal_owner"; then
      FM_LOCK_OWNER_DIR=$ownerdir
      fm_lock_reap_abandoned_owners "$lockdir" "$ownerdir"
      return 0
    fi
    if fm_lock_points_to_owner "$lockdir" "$ownerdir"; then
      rm -f "$lockdir" 2>/dev/null || true
    fi
  else
    fm_lock_remove_stray_owner_link "$lockdir" "$ownerdir"
  fi
  fm_lock_discard_owner "$ownerdir"
  return 1
}

fm_lock_remove_path() {  # <lockdir> [<expected-owner> <expected-pid>]
  local lockdir=$1 ownerdir pid
  if [ -L "$lockdir" ]; then
    fm_lock_link_owner_to ownerdir "$lockdir" 2>/dev/null || ownerdir=
    if [ "$#" -ge 3 ]; then
      [ -n "$ownerdir" ] && [ "$ownerdir" = "$2" ] || return 1
      fm_lock_read_value pid "$ownerdir/pid"
      [ "$pid" = "$3" ] && fm_lock_points_to_owner "$lockdir" "$ownerdir" || return 1
    fi
    rm -f "$lockdir" 2>/dev/null || return 1
    [ -n "$ownerdir" ] && fm_lock_discard_owner "$ownerdir"
    return 0
  fi
  if [ "$#" -ge 3 ]; then
    [ -z "$2" ] || return 1
    fm_lock_read_value pid "$lockdir/pid"
    [ "$pid" = "$3" ] && [ ! -L "$lockdir" ] || return 1
  fi
  fm_lock_remove_known_dir "$lockdir"
}

fm_lock_mid_acquire_is_fresh() {
  local lockdir=$1 pid=$2 mid_acquire_stale
  case "$pid" in
    ''|*[!0-9]*)
      mid_acquire_stale=$FM_LOCK_STALE_AFTER
      [ "$mid_acquire_stale" -lt 2 ] && mid_acquire_stale=2
      [ "$(fm_path_age "$lockdir")" -lt "$mid_acquire_stale" ]
      return
      ;;
  esac
  return 1
}

fm_lock_recheck_stale_owner() {
  local lockdir=$1 expected_owner=$2 expected_pid=$3 actual_pid
  if [ -n "$expected_owner" ]; then
    fm_lock_points_to_owner "$lockdir" "$expected_owner" || return 1
  elif [ -e "$lockdir" ] || [ -L "$lockdir" ]; then
    [ -d "$lockdir" ] && [ ! -L "$lockdir" ] || return 1
  fi
  fm_lock_read_value actual_pid "$lockdir/pid"
  [ "$actual_pid" = "$expected_pid" ] || return 1
  fm_lock_owner_gone "$lockdir" "$actual_pid" || return 1
  [ -z "$expected_owner" ] || fm_lock_points_to_owner "$lockdir" "$expected_owner" || return 1
  fm_lock_read_value actual_pid "$lockdir/pid"
  [ "$actual_pid" = "$expected_pid" ] || return 1
  if fm_lock_mid_acquire_is_fresh "$lockdir" "$actual_pid"; then
    return 1
  fi
  return 0
}

FM_RECOVERY_MARKER_TOKEN=
FM_RECOVERY_MARKER_ACTION='none'
FM_RECOVERY_MARKER_UNREADABLE=0
FM_RECOVERY_MARKER_WRITTEN_TOKEN=
FM_WAKE_APPEND_RECOVERY_PREVIOUS_TOKEN=
FM_WAKE_APPEND_RECOVERY_PUBLISHED_TOKEN=

# Token grammar (one owner): <pending|announced|acked>:<handling|downtime>:<generation>
# docs/watcher-continuity.md owns the recovery-episode contract, including the
# once-per-generation announcement rule for unacknowledged downtime.
fm_recovery_marker_read() {
  local marker=$1 line extra
  FM_RECOVERY_MARKER_TOKEN=
  [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
  # Exactly one newline byte: the first line is terminated and no second is.
  { IFS= read -r line && ! IFS= read -r extra; } < "$marker" || return 1
  case "$line" in
    pending:handling:*|pending:downtime:*|announced:handling:*|announced:downtime:*|acked:handling:*|acked:downtime:*) ;;
    *) return 1 ;;
  esac
  case "${line##*:}" in
    ''|*[!A-Za-z0-9._-]*) return 1 ;;
  esac
  FM_RECOVERY_MARKER_TOKEN=$line
}

_fm_atomic_replace() {
  mv -f -- "$1" "$2"
}

_fm_recovery_marker_write_locked() {
  # Mint and write with sequential assignments only: two sibling $() on one
  # command is a bash 5.2 parse-error landmine when a CHLD trap is set
  # (regression: test_recovery_mint_and_delivery_log_avoid_sibling_subst in
  # tests/fm-wake-queue.test.sh).
  # Pid/date failures stay unchecked like the pre-fix sibling assignment so a
  # grammar-valid token is still minted and the durable wake row still appends.
  local marker=$1 kind=$2 generation=${3:-} status=${4:-pending} tmp pid epoch token
  FM_RECOVERY_MARKER_WRITTEN_TOKEN=
  case "$kind" in handling|downtime) ;; *) return 1 ;; esac
  case "$status" in pending|announced|acked) ;; *) return 1 ;; esac
  fm_current_pid pid || return 1
  tmp=$(mktemp "${marker}.tmp.${pid}.XXXXXX") || return 1
  if [ -z "$generation" ]; then
    epoch=$(date +%s)
    generation="${pid}.${epoch}.${tmp##*.}"
  fi
  token="$status:$kind:$generation"
  if ! printf '%s\n' "$token" > "$tmp" \
    || ! chmod 0600 "$tmp" \
    || ! _fm_atomic_replace "$tmp" "$marker"; then
    rm -f -- "$tmp"
    return 1
  fi
  FM_RECOVERY_MARKER_WRITTEN_TOKEN=$token
}

# Apply the downtime republication states owned by docs/watcher-continuity.md
# while preserving an outstanding generation-bound acknowledgement. A handback
# source republishes the current episode as already announced: the close it
# hands to main is that episode's delivery.
_fm_recovery_marker_publish() {
  local marker=$1 kind=${2:-downtime} bound=${3:-} source=${4:-watcher}
  local lock saved_token generation='' status=pending previous_append_token=''
  case "$kind" in handling|downtime) ;; *) return 1 ;; esac
  case "$source" in watcher|append|handback) ;; *) return 1 ;; esac
  if [ "$source" = append ]; then
    FM_WAKE_APPEND_RECOVERY_PREVIOUS_TOKEN=
    FM_WAKE_APPEND_RECOVERY_PUBLISHED_TOKEN=
  fi
  lock="${marker}.lock"
  case "$bound" in
    try) fm_lock_try_acquire "$lock" || return 75 ;;
    '') fm_lock_acquire_wait "$lock" || return 1 ;;
    *) fm_lock_acquire_wait_max "$lock" "$bound" || return 1 ;;
  esac
  if [ -d "$marker" ] && [ ! -L "$marker" ]; then
    fm_lock_release "$lock"
    return 1
  fi
  if [ "$kind" = downtime ]; then
    # Read inline rather than in a command substitution: this runs inside the
    # marker-lock critical section, so it must not add a subshell fork there.
    # The token is restored because publishing owns no snapshot of its own.
    saved_token=$FM_RECOVERY_MARKER_TOKEN
    if fm_recovery_marker_read "$marker"; then
      if [ "$source" = append ]; then
        previous_append_token=$FM_RECOVERY_MARKER_TOKEN
      fi
      case "$FM_RECOVERY_MARKER_TOKEN" in
        pending:handling:*|pending:downtime:*)
          generation=${FM_RECOVERY_MARKER_TOKEN##*:}
          status=pending
          ;;
        announced:handling:*)
          generation=${FM_RECOVERY_MARKER_TOKEN##*:}
          status=pending
          ;;
        announced:downtime:*)
          if [ "$source" != append ]; then
            generation=${FM_RECOVERY_MARKER_TOKEN##*:}
            status=announced
          fi
          ;;
      esac
    fi
    FM_RECOVERY_MARKER_TOKEN=$saved_token
    [ "$source" != handback ] || status=announced
  fi
  if ! _fm_recovery_marker_write_locked "$marker" "$kind" "$generation" "$status"; then
    fm_lock_release "$lock"
    return 1
  fi
  if [ -n "$previous_append_token" ] \
    && [ "$previous_append_token" != "$FM_RECOVERY_MARKER_WRITTEN_TOKEN" ]; then
    FM_WAKE_APPEND_RECOVERY_PREVIOUS_TOKEN=$previous_append_token
    FM_WAKE_APPEND_RECOVERY_PUBLISHED_TOKEN=$FM_RECOVERY_MARKER_WRITTEN_TOKEN
  fi
  fm_lock_release "$lock"
}

_fm_recovery_marker_restore_token_locked() {
  local marker=$1 token=$2 status kind_and_generation kind generation
  status=${token%%:*}
  kind_and_generation=${token#*:}
  kind=${kind_and_generation%%:*}
  generation=${token##*:}
  _fm_recovery_marker_write_locked "$marker" "$kind" "$generation" "$status"
}

_fm_wake_append_recovery_restore_locked() {
  local marker="$STATE/.watcher-down" lock previous=$FM_WAKE_APPEND_RECOVERY_PREVIOUS_TOKEN
  [ -n "$previous" ] || return 0
  lock="${marker}.lock"
  if [ "${1:-}" = try ]; then
    fm_lock_try_acquire "$lock" || return 75
  else
    fm_lock_acquire_wait "$lock" || return 1
  fi
  if ! fm_recovery_marker_read "$marker" \
    || [ "$FM_RECOVERY_MARKER_TOKEN" != "$FM_WAKE_APPEND_RECOVERY_PUBLISHED_TOKEN" ]; then
    fm_lock_release "$lock"
    return 1
  fi
  if ! _fm_recovery_marker_restore_token_locked "$marker" "$previous"; then
    fm_lock_release "$lock"
    return 1
  fi
  FM_WAKE_APPEND_RECOVERY_PREVIOUS_TOKEN=
  FM_WAKE_APPEND_RECOVERY_PUBLISHED_TOKEN=
  fm_lock_release "$lock"
}

_fm_recovery_marker_begin_handling() {
  local marker=$1 expected_generation=${2:-} lock line generation
  lock="${marker}.lock"
  fm_lock_acquire_wait "$lock" || return 1
  if ! fm_recovery_marker_read "$marker"; then
    fm_lock_release "$lock"
    return 1
  fi
  line=$FM_RECOVERY_MARKER_TOKEN
  generation=${line##*:}
  if [ -n "$expected_generation" ] && [ "$generation" != "$expected_generation" ]; then
    fm_lock_release "$lock"
    return 3
  fi
  case "$line" in
    pending:handling:*|announced:handling:*) ;;
    acked:handling:*|acked:downtime:*)
      # An already-retired episode confirms as a no-op when the caller names
      # its generation: the drain acknowledged it after the successor started
      # but before the delivery confirmation ran. Without a named generation
      # there is nothing to match, so keep the rejection.
      # docs/watcher-continuity.md owns the recovery-episode contract.
      if [ -z "$expected_generation" ]; then
        fm_lock_release "$lock"
        return 1
      fi
      ;;
    pending:downtime:*)
      if ! _fm_recovery_marker_write_locked "$marker" handling "$generation"; then
        fm_lock_release "$lock"
        return 1
      fi
      FM_RECOVERY_MARKER_TOKEN="pending:handling:$generation"
      ;;
    announced:downtime:*)
      if ! _fm_recovery_marker_write_locked "$marker" handling "$generation" announced; then
        fm_lock_release "$lock"
        return 1
      fi
      FM_RECOVERY_MARKER_TOKEN="announced:handling:$generation"
      ;;
    *) fm_lock_release "$lock"; return 1 ;;
  esac
  fm_lock_release "$lock"
}

fm_recovery_marker_snapshot() {
  local marker=$1 lock
  FM_RECOVERY_MARKER_TOKEN=
  lock="${marker}.lock"
  fm_lock_acquire_wait "$lock" || return 1
  fm_recovery_marker_read "$marker" || true
  fm_lock_release "$lock"
}

# The host passes interrupted only after stopping an unfinished turn's owned
# processes. A consumed downtime close then needs a fresh recovery generation;
# normal settlement never re-announces downtime, and an empty queue never does.
_fm_recovery_marker_handling_settled() {
  local marker=$1 interrupted=${2:-} lock line recover=0 generation=''
  lock="${marker}.lock"
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || return 1
  if ! fm_lock_acquire_wait "$lock"; then
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    return 1
  fi
  if [ -s "$FM_WAKE_QUEUE" ]; then
    if ! fm_recovery_marker_read "$marker"; then
      fm_lock_release "$lock"
      fm_lock_release "$FM_WAKE_QUEUE_LOCK"
      return 1
    fi
    line=$FM_RECOVERY_MARKER_TOKEN
    case "$line" in
      pending:handling:*|announced:handling:*)
        recover=1
        generation=${line##*:}
        ;;
      announced:downtime:*)
        [ "$interrupted" != interrupted ] || recover=1
        ;;
    esac
    if [ "$recover" -eq 1 ] && ! _fm_recovery_marker_write_locked "$marker" downtime "$generation"; then
      fm_lock_release "$lock"
      fm_lock_release "$FM_WAKE_QUEUE_LOCK"
      return 1
    fi
  fi
  fm_lock_release "$lock"
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
}

_fm_recovery_marker_ack() {
  local marker=$1 expected_generation=$2 lock tmp line
  [ -n "$expected_generation" ] || return 2
  lock="${marker}.lock"
  fm_lock_acquire_wait "$lock" || return 1
  if ! fm_recovery_marker_read "$marker" \
    || [ "${FM_RECOVERY_MARKER_TOKEN##*:}" != "$expected_generation" ]; then
    fm_lock_release "$lock"
    return 3
  fi
  line=$FM_RECOVERY_MARKER_TOKEN
  case "$line" in
    pending:*|announced:*) line="acked:${line#*:}" ;;
    acked:*) fm_lock_release "$lock"; return 0 ;;
    *) fm_lock_release "$lock"; return 1 ;;
  esac
  tmp=$(mktemp "${marker}.tmp.XXXXXX") || { fm_lock_release "$lock"; return 1; }
  if ! printf '%s\n' "$line" > "$tmp" \
    || ! chmod 0600 "$tmp" \
    || ! mv -f -- "$tmp" "$marker"; then
    rm -f -- "$tmp"
    fm_lock_release "$lock"
    return 1
  fi
  fm_lock_release "$lock"
}

_fm_recovery_marker_arm_check() {
  local marker=$1 lock line quarantine acquire=fm_lock_acquire_wait busy=1
  if [ "${2:-}" = try ]; then
    acquire=fm_lock_try_acquire
    busy=75
  fi
  FM_RECOVERY_MARKER_ACTION='none'
  FM_RECOVERY_MARKER_UNREADABLE=0
  lock="${marker}.lock"
  "$acquire" "$FM_WAKE_QUEUE_LOCK" || return "$busy"
  if ! "$acquire" "$lock"; then
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    return "$busy"
  fi
  if [ ! -e "$marker" ] && [ ! -L "$marker" ]; then
    if [ -s "$FM_WAKE_QUEUE" ]; then
      if ! _fm_recovery_marker_write_locked "$marker" downtime "" announced; then
        fm_lock_release "$lock"
        fm_lock_release "$FM_WAKE_QUEUE_LOCK"
        return 1
      fi
      FM_RECOVERY_MARKER_ACTION='recover'
    fi
    fm_lock_release "$lock"
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    return 0
  fi
  if ! fm_recovery_marker_read "$marker"; then
    quarantine=$(mktemp -d "${marker}.invalid.XXXXXX") \
      || {
        fm_lock_release "$lock"
        fm_lock_release "$FM_WAKE_QUEUE_LOCK"
        return 1
      }
    if ! mv -- "$marker" "$quarantine/marker" \
      || ! _fm_recovery_marker_write_locked "$marker" downtime "" announced; then
      rmdir "$quarantine" 2>/dev/null || true
      fm_lock_release "$lock"
      fm_lock_release "$FM_WAKE_QUEUE_LOCK"
      return 1
    fi
    FM_RECOVERY_MARKER_ACTION='recover'
    # Publication refuses while the marker is unreadable, so the queue cannot
    # show what the downtime lost: the caller wakes the primary to reconcile.
    # shellcheck disable=SC2034 # Output read by callers after this function returns.
    FM_RECOVERY_MARKER_UNREADABLE=1
    fm_lock_release "$lock"
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    return 0
  fi
  line=$FM_RECOVERY_MARKER_TOKEN
  case "$line" in
    pending:handling:*|announced:handling:*|announced:downtime:*)
      FM_RECOVERY_MARKER_ACTION='wait'
      fm_lock_release "$lock"
      fm_lock_release "$FM_WAKE_QUEUE_LOCK"
      return 0
      ;;
    pending:downtime:*)
      if ! _fm_recovery_marker_write_locked "$marker" downtime "${line##*:}" announced; then
        fm_lock_release "$lock"
        fm_lock_release "$FM_WAKE_QUEUE_LOCK"
        return 1
      fi
      FM_RECOVERY_MARKER_TOKEN="announced:downtime:${line##*:}"
      FM_RECOVERY_MARKER_ACTION='recover'
      ;;
    acked:*)
      if [ -s "$FM_WAKE_QUEUE" ]; then
        if ! _fm_recovery_marker_write_locked "$marker" downtime "" announced; then
          fm_lock_release "$lock"
          fm_lock_release "$FM_WAKE_QUEUE_LOCK"
          return 1
        fi
        # shellcheck disable=SC2034 # Output read by callers after this function returns.
        FM_RECOVERY_MARKER_ACTION='recover'
      fi
      ;;
  esac
  fm_lock_release "$lock"
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
}

# Apply the owner-documented announced-episode arm transition atomically with
# the queue read. Handling successors and foreground checkpoints must not call
# this transition.
_fm_recovery_marker_reopen_announced() {
  local marker=$1 lock
  lock="${marker}.lock"
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || return 1
  if ! fm_lock_acquire_wait "$lock"; then
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    return 1
  fi
  if ! fm_recovery_marker_read "$marker"; then
    fm_lock_release "$lock"
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    return 0
  fi
  case "$FM_RECOVERY_MARKER_TOKEN" in
    announced:handling:*)
      # A restarted handling turn may have been interrupted. Downtime rows were
      # already announced; only a durable append makes that episode pending again.
      if [ -s "$FM_WAKE_QUEUE" ] \
        && ! _fm_recovery_marker_write_locked "$marker" downtime ""; then
        fm_lock_release "$lock"
        fm_lock_release "$FM_WAKE_QUEUE_LOCK"
        return 1
      fi
      ;;
  esac
  fm_lock_release "$lock"
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
}

# The handover rule for a watcher stopped by bin/fm-watch-arm.sh --take-over
# (docs/watcher-continuity.md "Generation reuse" owns it). The snapshot reads
# the marker token and the queue's append sequence under both locks before the
# stop; handover-restore puts an acknowledged token back only while that
# sequence is unchanged and the marker reads the fresh pending downtime the
# stopped watcher's own close published.
FM_RECOVERY_HANDOVER_TOKEN=
FM_RECOVERY_HANDOVER_SEQ=
fm_recovery_marker_handover_snapshot() {  # <marker>
  local marker=$1 lock
  FM_RECOVERY_HANDOVER_TOKEN=
  FM_RECOVERY_HANDOVER_SEQ=
  lock="${marker}.lock"
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || return 1
  if ! fm_lock_acquire_wait "$lock"; then
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    return 1
  fi
  if fm_recovery_marker_read "$marker"; then
    # shellcheck disable=SC2034 # Read by callers after this function returns.
    FM_RECOVERY_HANDOVER_TOKEN=$FM_RECOVERY_MARKER_TOKEN
  fi
  # shellcheck disable=SC2034 # Read by callers after this function returns.
  FM_RECOVERY_HANDOVER_SEQ=$(cat "$STATE/.wake-queue.seq" 2>/dev/null || true)
  fm_lock_release "$lock"
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
}

_fm_recovery_marker_handover_restore() {
  local marker=$1 token=$2 seq=$3 lock status=0
  case "$token" in acked:*) ;; *) return 0 ;; esac
  lock="${marker}.lock"
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || return 1
  if ! fm_lock_acquire_wait "$lock"; then
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    return 1
  fi
  if [ "$(cat "$STATE/.wake-queue.seq" 2>/dev/null || true)" = "$seq" ] \
    && fm_recovery_marker_read "$marker"; then
    case "$FM_RECOVERY_MARKER_TOKEN" in
      pending:downtime:*)
        if [ "${FM_RECOVERY_MARKER_TOKEN##*:}" != "${token##*:}" ]; then
          _fm_recovery_marker_restore_token_locked "$marker" "$token" || status=1
        fi
        ;;
    esac
  fi
  fm_lock_release "$lock"
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  return "$status"
}

fm_recovery_transition() {
  local marker=$1 action=$2 target=${3:-} value=${4:-} bound=${5:-}
  case "$action" in
    handover-restore)
      _fm_recovery_marker_handover_restore "$marker" "$target" "$value"
      ;;
    publish)
      _fm_recovery_marker_publish "$marker" "${target:-downtime}" "$bound"
      ;;
    acknowledge)
      _fm_recovery_marker_ack "$marker" "$target"
      ;;
    arm-check)
      _fm_recovery_marker_arm_check "$marker" "$target"
      ;;
    reopen-announced)
      _fm_recovery_marker_reopen_announced "$marker"
      ;;
    handling-settled)
      _fm_recovery_marker_handling_settled "$marker" "$target"
      ;;
    handback)
      _fm_recovery_marker_publish "$marker" downtime "" handback
      ;;
    release-lock)
      [ -n "$target" ] || return 1
      _fm_recovery_marker_publish "$marker" "${value:-downtime}" "$bound" || return 1
      fm_lock_release "$target"
      ;;
    release-lock-existing)
      [ -n "$target" ] || return 1
      local lock="${marker}.lock"
      if [ -n "$bound" ]; then
        fm_lock_acquire_wait_max "$lock" "$bound" || return 1
      else
        fm_lock_acquire_wait "$lock" || return 1
      fi
      if ! fm_recovery_marker_read "$marker"; then
        fm_lock_release "$lock"
        return 1
      fi
      fm_lock_release "$target"
      fm_lock_release "$lock"
      ;;
    clear-stale-lock)
      [ -n "$target" ] || return 1
      _fm_recovery_marker_publish "$marker" "${value:-downtime}" "$bound" || return 1
      fm_lock_remove_path "$target"
      ;;
    *) return 2 ;;
  esac
}

fm_recovery_marker_publish() {
  fm_recovery_transition "$1" publish "${2:-downtime}"
}

fm_recovery_marker_handback() {
  fm_recovery_transition "$1" handback
}

fm_recovery_marker_ack() {
  fm_recovery_transition "$1" acknowledge "$2"
}

fm_recovery_marker_handling_settled() {
  fm_recovery_transition "$1" handling-settled "${2:-}"
}

fm_recovery_marker_begin_handling() {
  _fm_recovery_marker_begin_handling "$1" "${2:-}"
}

fm_recovery_marker_arm_check() {
  fm_recovery_transition "$1" arm-check "${2:-}"
}

fm_recovery_marker_reopen_announced() {
  fm_recovery_transition "$1" reopen-announced
}

fm_recovery_marker_handover_restore() {  # <marker> <snapshot-token> <snapshot-seq>
  fm_recovery_transition "$1" handover-restore "$2" "$3"
}

# fm_lock_reap_dead_link <lockdir>
# Remove a link lock whose owner is dead without a nested mutex. Renaming the
# dead owner directory to this process's tombstone elects exactly one reaper,
# so a competing reaper that verified the same dead owner cannot remove a
# successor's link. A reaper that died after winning leaves its tombstone; a
# later reaper re-elects itself by renaming that dead reaper's tombstone, and a
# reaper whose own election a trap interrupted resumes it from its tombstone.
fm_lock_reap_dead_link() {
  local lockdir=$1 owner pid token tomb current
  [ -L "$lockdir" ] || return 1
  fm_lock_link_owner_to owner "$lockdir" 2>/dev/null || return 1
  fm_current_pid current || return 1
  if [ -d "$owner" ]; then
    fm_lock_read_value pid "$owner/pid"
    fm_lock_recheck_stale_owner "$lockdir" "$owner" "$pid" || return 1
    token=$owner
  else
    token=
    for tomb in "$owner".reaped.*; do
      [ -d "$tomb" ] || continue
      if [ "${tomb##*.reaped.}" != "$current" ]; then
        fm_pid_alive "${tomb##*.reaped.}" && return 1
      fi
      token=$tomb
    done
    [ -n "$token" ] || return 1
  fi
  tomb="$owner.reaped.$current"
  if [ "$token" != "$tomb" ]; then
    mv -- "$token" "$tomb" 2>/dev/null || return 1
  fi
  if fm_lock_points_to_owner "$lockdir" "$owner"; then
    rm -f "$lockdir" 2>/dev/null || true
  fi
  fm_lock_discard_owner "$tomb"
}

# Acquire the short-lived steal mutex without recursively creating another
# steal mutex. A dead holder is reaped once; a dead nested steal marker left by
# the former recursive reclaim is reaped too so it cannot block the claim. A
# hold abandoned by this very process (a trap interrupted its critical section)
# is reclaimed like fm_lock_try_acquire's self-held branch.
fm_lock_try_acquire_steal_mutex() {  # <steal-lock>
  local lockdir=$1 current pid
  FM_LOCK_OWNER_DIR=
  fm_lock_try_create "$lockdir" && return 0
  fm_current_pid current || return 1
  fm_lock_reap_dead_link "$lockdir.steal" || true
  fm_lock_read_value pid "$lockdir/pid"
  if [ "$pid" = "$current" ] && fm_lock_birth_matches "$lockdir" "$current"; then
    fm_lock_remove_path "$lockdir" || true
  elif [ -e "$lockdir" ] || [ -L "$lockdir" ]; then
    fm_lock_reap_dead_link "$lockdir" || return 1
  fi
  fm_lock_try_create "$lockdir"
}

fm_lock_try_acquire() {
  local lockdir=$1 pid steal cur rc steal_owner primary_owner current
  FM_LOCK_HELD_PID=
  FM_LOCK_OWNER_DIR=
  FM_LOCK_RECOVERED_PID=

  if fm_lock_try_create "$lockdir"; then
    return 0
  fi

  fm_lock_read_value pid "$lockdir/pid"
  # A wait may reuse only a refusal, for less than one second. Do not
  # fork ps or a Bash 3.2 PID helper on every retry. A release still
  # wakes the next poll through try_create above.
  if [ -n "$pid" ] && [ "${fm_lock_wait_pid:-}" = "$pid" ] &&
    [ "$SECONDS" -lt "${fm_lock_wait_after:-0}" ]; then
    FM_LOCK_HELD_PID=$pid
    return 1
  fi
  fm_current_pid current || return 1
  if [ -n "$pid" ] && [ "$pid" = "$current" ] && fm_lock_birth_matches "$lockdir" "$pid"; then
    # The recorded holder is THIS very process. Single-threaded bash can only
    # observe that when an interrupting trap abandoned the frame that held the
    # lock mid-critical-section (e.g. TERM inside a recovery-marker section,
    # with the EXIT path then re-acquiring the same lock), and every
    # lock-taking trap path in this repo exits rather than resuming the
    # interrupted frame. Spinning here deadlocks the exit path against itself
    # - the hang reproduced by the self-held reclaim regression in
    # tests/fm-wake-queue.test.sh - so reclaim the abandoned hold instead.
    fm_lock_remove_path "$lockdir" || true
    if fm_lock_try_create "$lockdir"; then
      return 0
    fi
    fm_lock_read_value FM_LOCK_HELD_PID "$lockdir/pid"
    return 1
  fi
  if ! fm_lock_owner_gone "$lockdir" "$pid"; then
    if [ -n "${fm_lock_wait_pid+x}" ]; then
      fm_lock_wait_pid=$pid fm_lock_wait_after=$((SECONDS + 1))
    fi
    FM_LOCK_HELD_PID=$pid
    return 1
  fi
  primary_owner=
  if [ -L "$lockdir" ]; then
    fm_lock_link_owner_to primary_owner "$lockdir" 2>/dev/null || return 1
  fi
  if fm_lock_mid_acquire_is_fresh "$lockdir" "$pid"; then
    FM_LOCK_HELD_PID=$pid
    return 1
  fi

  steal="$lockdir.steal"
  if ! fm_lock_try_acquire_steal_mutex "$steal"; then
    fm_lock_read_value FM_LOCK_HELD_PID "$lockdir/pid"
    FM_LOCK_OWNER_DIR=
    return 1
  fi
  steal_owner=${FM_LOCK_OWNER_DIR:-}

  fm_lock_read_value cur "$lockdir/pid"
  if [ "$cur" != "$pid" ]; then
    fm_lock_release "$steal"
    FM_LOCK_HELD_PID=$cur
    FM_LOCK_OWNER_DIR=
    return 1
  fi
  if fm_lock_mid_acquire_is_fresh "$lockdir" "$cur"; then
    fm_lock_release "$steal"
    FM_LOCK_HELD_PID=$cur
    FM_LOCK_OWNER_DIR=
    return 1
  fi
  if ! fm_lock_points_to_owner "$steal" "$steal_owner"; then
    fm_lock_release "$steal"
    fm_lock_read_value FM_LOCK_HELD_PID "$lockdir/pid"
    FM_LOCK_OWNER_DIR=
    return 1
  fi

  if ! fm_lock_recheck_stale_owner "$lockdir" "$primary_owner" "$cur"; then
    fm_lock_release "$steal"
    fm_lock_read_value FM_LOCK_HELD_PID "$lockdir/pid"
    FM_LOCK_OWNER_DIR=
    return 1
  fi

  if [ "$lockdir" = "$STATE/.watch.lock" ] \
    && ! _fm_recovery_marker_publish "$STATE/.watcher-down" downtime; then
    fm_lock_release "$steal"
    FM_LOCK_HELD_PID=$cur
    FM_LOCK_OWNER_DIR=
    return 1
  fi
  fm_lock_remove_path "$lockdir" "$primary_owner" "$cur" || true
  rc=1
  if fm_lock_try_create "$lockdir" "$steal_owner"; then
    rc=0
    # shellcheck disable=SC2034 # Read by sourcing callers after lock acquisition.
    FM_LOCK_RECOVERED_PID=$cur
  fi
  if [ "$rc" -ne 0 ]; then
    # shellcheck disable=SC2034 # Read by callers after fm_lock_try_acquire returns.
    fm_lock_read_value FM_LOCK_HELD_PID "$lockdir/pid"
    FM_LOCK_OWNER_DIR=
  fi
  fm_lock_release "$steal"
  return "$rc"
}

# A lock is created inside its parent directory, so once that directory is gone
# (a removed home, state directory, or temporary test root) no retry can ever
# succeed. Succeeds only when the parent is still missing after a 0.1s recheck,
# so a directory being renamed into place is not mistaken for a removal.
fm_lock_parent_gone() {  # <lockdir>
  local parent
  case "$1" in
    */*) parent=${1%/*} ;;
    *) parent=. ;;
  esac
  [ -n "$parent" ] || parent=/
  [ -d "$parent" ] && return 1
  sleep 0.1
  [ ! -d "$parent" ]
}

# Wait for a lock. The 0.1s retry serves live contention on short critical
# sections, where a wider interval would delay every handoff between the
# watcher and its writers. The wait is unbounded only while the lock can still
# be taken: it returns 1 within 0.2s of its parent directory's removal
# (fm_lock_parent_gone) instead of polling for a lock that can never exist.
# Next poll pause of the lock waits below, kept in the caller's local
# fm_lock_pause. Each poll forks a sleep from a process that loaded the
# libraries, so a queue of waiters behind a long hold cost about ten forks a
# second each. Back off to half a second; a brief hold is still taken within
# 0.1 s.
_fm_lock_wait_backoff() {
  case "$fm_lock_pause" in
    0.1) fm_lock_pause=0.2 ;;
    0.2) fm_lock_pause=0.4 ;;
    *) fm_lock_pause=0.5 ;;
  esac
}

fm_lock_acquire_wait() {
  local fm_lock_wait_pid='' fm_lock_wait_after=0
  local lockdir=$1 fm_lock_pause=0.1
  while ! fm_lock_try_acquire "$lockdir"; do
    ! fm_lock_parent_gone "$lockdir" || return 1
    sleep "$fm_lock_pause"
    _fm_lock_wait_backoff
  done
}

# Bounded in-process variant of fm_lock_acquire_wait for the watcher's EXIT
# cleanup: a live foreign holder must not let one TERM strand the watcher in
# its trap, so the wait gives up after <seconds> and leaves the ordinary
# stale-owner evidence for the next acquirer to reclaim.
fm_lock_acquire_wait_max() {  # <lockdir> <max-seconds>
  local fm_lock_wait_pid='' fm_lock_wait_after=0
  local lockdir=$1 seconds=$2 deadline fm_lock_pause=0.1
  deadline=$((SECONDS + seconds))
  while ! fm_lock_try_acquire "$lockdir"; do
    [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep "$fm_lock_pause"
    _fm_lock_wait_backoff
  done
}

# Transfer a held lock between cooperating live processes without releasing it.
# Callers must serialize the handoff with both processes' release paths.
fm_lock_handoff() {  # <lockdir> <owner-pid> <successor-pid>
  local lockdir=$1 owner_pid=$2 successor_pid=$3 ownerdir observed
  fm_pid_alive "$owner_pid" && fm_pid_alive "$successor_pid" || return 1
  if [ -L "$lockdir" ]; then
    fm_lock_link_owner_to ownerdir "$lockdir" 2>/dev/null || return 1
    fm_lock_points_to_owner "$lockdir" "$ownerdir" || return 1
  else
    ownerdir=$lockdir
  fi
  fm_lock_read_value observed "$ownerdir/pid"
  [ "$observed" = "$owner_pid" ] || return 1
  fm_lock_birth_matches "$ownerdir" "$owner_pid" || return 1
  fm_lock_publish_birth "$ownerdir" "$successor_pid" || return 1
  fm_lock_read_value observed "$ownerdir/pid"
  [ "$observed" = "$owner_pid" ] && [ "$lockdir" -ef "$ownerdir" ] || return 1
  # Keep a complete live owner record visible throughout the transfer.
  printf '%s\n' "$successor_pid" > "$ownerdir/pid.next" 2>/dev/null &&
    mv -f -- "$ownerdir/pid.next" "$ownerdir/pid" 2>/dev/null
}

# Acquire in the timed helper and hand the lock to its waiting caller.
_fm_lock_acquire_wait_handoff() {  # <lockdir> <caller-pid>
  local lockdir=$1 caller_pid=$2 current
  fm_pid_alive "$caller_pid" || return 1
  trap 'fm_lock_release "$lockdir"; exit 143' TERM INT
  fm_lock_acquire_wait "$lockdir" || return 1
  if ! fm_current_pid current || ! fm_lock_handoff "$lockdir" "$current" "$caller_pid"; then
    fm_lock_release "$lockdir"
    return 1
  fi
  trap - TERM INT
}

# fm_lock_acquire_wait_bounded <lockdir> <positive-seconds>
#
# Bounded acquire variant. It preserves the ordinary wait/reclaim behavior
# until fm-timeout-lib.sh's hard deadline, returns 124 when a live holder still
# owns the lock, and leaves FM_LOCK_HELD_PID naming that holder.
# Use it where a caller must refuse rather than block: wake presentation, and
# the guarded remote link clear, whose whole contract is to return a
# reconciliation refusal instead of wedging an unattended close.
# Mutation-critical callers that can safely block keep fm_lock_acquire_wait.
fm_lock_acquire_wait_bounded() {
  local lockdir=$1 seconds=$2 caller_pid rc owner_pid
  case "$seconds" in ''|*[!0-9]*|0) return 2 ;; esac
  _fm_wake_require_timeout || return 1
  if fm_lock_try_acquire "$lockdir"; then
    return 0
  fi

  fm_current_pid caller_pid || return 1
  # shellcheck disable=SC2016 # Positional parameters expand in the child shell.
  if fm_run_timed "$seconds" env \
    "FM_STATE_OVERRIDE=$STATE" \
    "FM_ROOT_OVERRIDE=$FM_ROOT" \
    "FM_LOCK_STALE_AFTER=$FM_LOCK_STALE_AFTER" \
    bash -c '. "$1"; _fm_lock_acquire_wait_handoff "$2" "$3"' \
      _ "$FM_WAKE_LIB_DIR/fm-wake-lib.sh" "$lockdir" "$caller_pid" \
      </dev/null >/dev/null 2>&1; then
    rc=0
  else
    rc=$?
  fi

  fm_lock_read_value owner_pid "$lockdir/pid"
  if [ "$owner_pid" = "$caller_pid" ] && fm_lock_birth_matches "$lockdir" "$caller_pid"; then
    return 0
  fi
  [ "$rc" -ne 0 ] || rc=1
  # A deadline can kill the helper just after it acquired and before handoff.
  # Give ordinary stale-owner recovery one final non-blocking chance so that
  # helper cleanup cannot manufacture a false contention advisory.
  if fm_lock_try_acquire "$lockdir"; then
    return 0
  fi
  if [ "$rc" -eq 124 ]; then
    fm_lock_read_value owner_pid "$lockdir/pid"
    case "$owner_pid" in
      ''|*[!0-9]*|0) ;;
      *)
        if [ "$owner_pid" -gt 0 ] 2>/dev/null && fm_pid_alive "$owner_pid"; then
          FM_LOCK_HELD_PID=$owner_pid
          return 124
        fi
        ;;
    esac
    # shellcheck disable=SC2034 # Output read by callers after bounded acquisition.
    FM_LOCK_HELD_PID=
    return 1
  fi
  return "$rc"
}

fm_lock_release() {
  local lockdir=$1 pid current ownerdir
  fm_current_pid current || return 1
  if [ -L "$lockdir" ]; then
    # The owner this process linked at acquisition, when the link still
    # resolves to it, saves reading the link back.
    ownerdir=${FM_LOCK_OWNER_DIR:-}
    if [ -z "$ownerdir" ] || ! fm_lock_points_to_owner "$lockdir" "$ownerdir"; then
      fm_lock_link_owner_to ownerdir "$lockdir" 2>/dev/null || ownerdir=
    fi
    [ -n "$ownerdir" ] || return 0
    fm_lock_read_value pid "$ownerdir/pid"
    [ "$pid" = "$current" ] || return 0
    fm_lock_birth_matches "$ownerdir" "$current" || return 0
    fm_lock_points_to_owner "$lockdir" "$ownerdir" || return 0
    rm -f "$lockdir" 2>/dev/null || return 0
    fm_lock_discard_owner "$ownerdir"
    return 0
  fi
  fm_lock_read_value pid "$lockdir/pid"
  [ "$pid" = "$current" ] || return 0
  fm_lock_birth_matches "$lockdir" "$current" || return 0
  fm_lock_remove_known_dir "$lockdir" || true
}

fm_meta_lock_path() {
  local meta=$1 dir base id
  dir=${meta%/*}
  base=${meta##*/}
  [ "$dir" != "$meta" ] || dir=.
  case "$base" in
    *.meta) id=${base%.meta} ;;
    *) return 1 ;;
  esac
  case "$id" in
    ''|*[!A-Za-z0-9._-]*) return 1 ;;
  esac
  printf '%s/.meta-%s.lock\n' "$dir" "$id"
}

# fm_task_set_lock_path: the per-home lock guarding WHICH tasks exist in a home,
# as opposed to fm_meta_lock_path, which guards one task's record.
#
# A per-task lock cannot protect a task that does not exist yet. Forced
# secondmate teardown enumerates a home's task set, locks what it found, and
# then re-enumerates while removing; a fresh spawn publishing a record inside
# that window is invisible to the first enumeration and visible to the second,
# so it gets destructively processed while never lifecycle-locked (reproduced
# with real agents: a record published 0.249s after teardown began was removed
# and its worktree returned to the pool, with both commands reporting success).
# Holding this lock from enumeration through cleanup makes the two operations
# serialize: either the spawn publishes first and the teardown's preflight
# covers it, or the teardown owns the set and the spawn refuses. Both directions
# fail closed.
fm_task_set_lock_path() {  # <state-dir>
  local state=$1
  [ -n "$state" ] || return 1
  case "$state" in *[$'\n\r\t']*) return 1 ;; esac
  printf '%s/.task-set.lock\n' "$state"
}

# The top-most firstmate home reachable from this one on THIS machine, used as
# the single anchor every local home agrees on for machine-local shared state.
#
# A local parent binding is followed upward. A remote parent binding terminates
# the walk at the current home, which is the correct answer rather than an
# error: the parent lives on another machine, so its filesystem can neither hold
# nor be observed by a lock taken here, and a remote-seeded home is itself the
# top of the local tree that fm_local_firstmate_state_dirs below enumerates
# (that walk already skips remote registry entries for the same reason).
# Refusing a remote binding instead made every operation anchored here fail
# closed inside a remote secondmate home and its local descendants.
#
# Everything else still fails closed: an unreadable or malformed binding, an
# unreachable local parent, a cycle, and a chain deeper than the bound.
fm_firstmate_root_home() {
  local home=${1:-$FM_HOME} marker parent seen="|" depth=0
  home=$(CDPATH='' cd -- "$home" 2>/dev/null && pwd -P) || return 1
  while [ -e "$home/.fm-secondmate-parent" ] || [ -L "$home/.fm-secondmate-parent" ]; do
    marker="$home/.fm-secondmate-parent"
    if ! command -v fm_secondmate_parent_record_parse >/dev/null 2>&1; then
      # shellcheck source=bin/fm-secondmate-parent-lib.sh
      . "$FM_WAKE_LIB_DIR/fm-secondmate-parent-lib.sh"
    fi
    fm_secondmate_parent_record_parse "$marker" || return 1
    case "$FM_SECONDMATE_PARENT_ROUTE" in
      local) ;;
      remote) break ;;
      *) return 1 ;;
    esac
    parent=$(CDPATH='' cd -- "$FM_SECONDMATE_PARENT_HOME" 2>/dev/null && pwd -P) || return 1
    case "$seen" in *"|$parent|"*) return 1 ;; esac
    seen="$seen$home|"
    home=$parent
    depth=$((depth + 1))
    [ "$depth" -le 64 ] || return 1
  done
  printf '%s\n' "$home"
}

# Every Firstmate state directory on THIS machine whose task records can share a
# machine-local resource with <first-state>: <first-state> itself, then the local
# root home and each local secondmate home registered below it, walked through
# every data/secondmates.md breadth-first. Remote registry entries are skipped,
# because their workers run on another machine.
#
# Sets FM_LOCAL_FIRSTMATE_STATES to that list, <first-state> first and without
# duplicates however each directory is spelled. Returns 1 with
# FM_LOCAL_FIRSTMATE_ERROR naming what could not be proved - an unresolvable
# root, an unsafe or malformed registry, or an unavailable registered local
# home - so a caller refuses rather than treating an unreadable home as one
# with no tasks. Requires bin/fm-secondmate-registry-lib.sh to be sourced first.
# shellcheck disable=SC2034 # FM_LOCAL_FIRSTMATE_ERROR is read by callers.
fm_local_firstmate_state_dirs() {  # <first-state>
  local first=$1 root home reg line child known existing i=0
  local -a homes
  FM_LOCAL_FIRSTMATE_STATES=("$first")
  FM_LOCAL_FIRSTMATE_ERROR=
  root=$(fm_firstmate_root_home "$FM_HOME") || {
    FM_LOCAL_FIRSTMATE_ERROR="cannot resolve the root Firstmate home"
    return 1
  }
  homes=("$root")
  while [ "$i" -lt "${#homes[@]}" ]; do
    home=${homes[$i]}
    i=$((i + 1))
    known=0
    for existing in "${FM_LOCAL_FIRSTMATE_STATES[@]}"; do
      if [ "$existing" = "$home/state" ] || [ "$existing" -ef "$home/state" ]; then
        known=1
      fi
    done
    [ "$known" = 1 ] || FM_LOCAL_FIRSTMATE_STATES+=("$home/state")
    reg="$home/data/secondmates.md"
    [ ! -e "$reg" ] && [ ! -L "$reg" ] && continue
    [ -f "$reg" ] && [ ! -L "$reg" ] || {
      FM_LOCAL_FIRSTMATE_ERROR="local Firstmate registry is unsafe at $reg"
      return 1
    }
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in
        "- "*)
          secondmate_registry_parse_line "$line" || {
            FM_LOCAL_FIRSTMATE_ERROR="malformed local Firstmate registry entry in $reg"
            return 1
          }
          [ "$SECONDMATE_REGISTRY_REMOTE" -eq 0 ] || continue
          child=$([ -d "$SECONDMATE_REGISTRY_HOME" ] &&
            CDPATH='' cd -- "$SECONDMATE_REGISTRY_HOME" 2>/dev/null && pwd -P) || {
            FM_LOCAL_FIRSTMATE_ERROR="registered local Firstmate home is unavailable: $SECONDMATE_REGISTRY_HOME"
            return 1
          }
          known=0
          for existing in "${homes[@]}"; do
            [ "$existing" != "$child" ] || known=1
          done
          [ "$known" = 1 ] || homes+=("$child")
          ;;
      esac
    done < "$reg"
  done
}

# The one lock serializing Treehouse slot allocation and return for a project,
# and project capacity admission (bin/fm-project-capacity-lib.sh), which a
# fresh spawn evaluates under it on every backend.
#
# It is anchored in the local root home's state directory so that every home on
# this machine that can reach the same pool - the root, and each secondmate home
# below it, including a remote-seeded home and its own local descendants -
# derives the identical path. Its identity is the project's resolved origin, so
# separate clones of one origin share a single lock; an origin-less local-only
# project falls back to its own worktree top instead of failing to resolve.
fm_treehouse_project_lock_path() {  # <project-dir>
  local project=$1 root origin identity hash top
  [ -d "$project" ] || return 1
  root=$(fm_firstmate_root_home "$FM_HOME") || return 1
  origin=$(git -C "$project" remote get-url origin 2>/dev/null || true)
  if [ -n "$origin" ]; then
    case "$origin" in
      /*) [ ! -d "$origin" ] || origin=$(CDPATH='' cd -- "$origin" 2>/dev/null && pwd -P) || return 1 ;;
      *://*|*:* ) ;;
      *) [ ! -d "$project/$origin" ] || origin=$(CDPATH='' cd -- "$project/$origin" 2>/dev/null && pwd -P) || return 1 ;;
    esac
    identity=$origin
  else
    top=$(git -C "$project" rev-parse --show-toplevel 2>/dev/null) || return 1
    top=$(CDPATH='' cd -- "$top" 2>/dev/null && pwd -P) || return 1
    identity=$top
  fi
  hash=$(printf '%s' "$identity" | git hash-object --stdin 2>/dev/null) || return 1
  [ -d "$root/state" ] || return 1
  printf '%s/.treehouse-project-%s.lock\n' "$root/state" "$hash"
}

# A Treehouse slot has the managed pool's fixed <pool>/<slot>/<repo> layout.
# Require both its pool state and the same Git common directory as the recorded
# project; an ordinary linked worktree is not evidence that Treehouse owns it.
fm_treehouse_pool_slot() {  # <project-dir> <worktree>
  local project=$1 worktree=$2 slot pool state project_common slot_common
  [ -d "$project" ] && [ -d "$worktree" ] || return 1
  slot=$(CDPATH='' cd -- "$worktree" 2>/dev/null && pwd -P) || return 1
  pool=$(dirname "$(dirname "$slot")")
  state="$pool/treehouse-state.json"
  [ -f "$state" ] && [ ! -L "$state" ] || return 1
  project_common=$(git -C "$project" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
  slot_common=$(git -C "$slot" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
  project_common=$(CDPATH='' cd -- "$project_common" 2>/dev/null && pwd -P) || return 1
  slot_common=$(CDPATH='' cd -- "$slot_common" 2>/dev/null && pwd -P) || return 1
  [ "$project_common" = "$slot_common" ]
}

# Slot-owner claim: which task a Treehouse pool slot currently belongs to.
#
# Firstmate reserves new and existing task slots durably before allocation can
# reuse them. The claim also identifies a slot reassigned before durable task
# reservations existed, so teardown can preserve the newer owner's work. Spawn
# writes it under the project lock; teardown releases it on return.
#
# The claim lives at <pool>/<slot>/.fm-slot-owner - a sibling of the repo
# checkout rather than a file inside it - so claiming a slot can never dirty the
# copy teardown's landed-work checks inspect, and a returned slot carries no
# untracked leftover from it.
fm_treehouse_slot_owner_marker() {  # <worktree>
  local worktree=$1 slot
  slot=$(CDPATH='' cd -- "$worktree" 2>/dev/null && pwd -P) || return 1
  printf '%s/.fm-slot-owner\n' "$(dirname "$slot")"
}

# Claim a pool slot for a task, replacing whatever the previous holder left.
# The rename is atomic, so a reader either sees the old claim or the new one.
fm_treehouse_slot_owner_claim() {  # <worktree> <task-id> <home>
  local worktree=$1 id=$2 home=$3 marker tmp
  [ -n "$id" ] || return 1
  marker=$(fm_treehouse_slot_owner_marker "$worktree") || return 1
  # Only a plain claim file may be replaced: renaming onto a directory would
  # move the new claim inside it and leave the slot reading as unclaimable.
  if { [ -e "$marker" ] || [ -L "$marker" ]; } \
     && { [ ! -f "$marker" ] || [ -L "$marker" ]; }; then
    return 1
  fi
  tmp="$marker.tmp.${BASHPID:-$$}"
  rm -f "$tmp" || return 1
  {
    printf 'task=%s\n' "$id"
    printf 'home=%s\n' "$home"
  } > "$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$marker" 2>/dev/null || { rm -f "$tmp"; return 1; }
}

# Read the claim on a pool slot and compare it with a task id.
# Sets FM_TREEHOUSE_SLOT_OWNER to one of:
#   mine   - the claim names this task
#   other  - the claim names a different task, so the slot was reassigned
#   absent - no claim: the slot was taken before claims existed, or returned since
#   unsafe - a claim file exists but cannot be read as a claim
# FM_TREEHOUSE_SLOT_OWNER_ID and FM_TREEHOUSE_SLOT_OWNER_HOME carry the recorded
# claimant as evidence. A matching task id needs the same home as well; if
# the home cannot be identified, ownership is ambiguous and must be retained.
fm_treehouse_slot_owner_state() {  # <worktree> <task-id> [home]
  local worktree=$1 id=$2 expected_home=${3:-${FM_HOME:-}} marker line owner_id='' owner_home=''
  FM_TREEHOUSE_SLOT_OWNER=unsafe
  FM_TREEHOUSE_SLOT_OWNER_ID=
  FM_TREEHOUSE_SLOT_OWNER_HOME=
  marker=$(fm_treehouse_slot_owner_marker "$worktree") || return 0
  if [ ! -e "$marker" ] && [ ! -L "$marker" ]; then
    FM_TREEHOUSE_SLOT_OWNER=absent
    return 0
  fi
  [ -f "$marker" ] && [ ! -L "$marker" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      task=*) owner_id=${line#task=} ;;
      home=*) owner_home=${line#home=} ;;
    esac
  done < "$marker" || return 0
  [ -n "$owner_id" ] || return 0
  # shellcheck disable=SC2034 # Output globals, read by the sourcing caller.
  FM_TREEHOUSE_SLOT_OWNER_ID=$owner_id
  # shellcheck disable=SC2034 # Output globals, read by the sourcing caller.
  FM_TREEHOUSE_SLOT_OWNER_HOME=$owner_home
  if [ "$owner_id" = "$id" ]; then
    [ -n "$owner_home" ] && [ -n "$expected_home" ] || return 0
    [ "$owner_home" = "$expected_home" ] || [ "$owner_home" -ef "$expected_home" ] || return 0
    FM_TREEHOUSE_SLOT_OWNER=mine
  else
    FM_TREEHOUSE_SLOT_OWNER=other
  fi
}

# Drop a task's own claim once its slot is back in the pool. Never removes
# another task's claim, so a misdirected release cannot strip the evidence that
# protects the slot's real owner.
fm_treehouse_slot_owner_release() {  # <worktree> <task-id> [home]
  local worktree=$1 id=$2 home=${3:-${FM_HOME:-}} marker
  fm_treehouse_slot_owner_state "$worktree" "$id" "$home"
  [ "$FM_TREEHOUSE_SLOT_OWNER" = mine ] || return 0
  marker=$(fm_treehouse_slot_owner_marker "$worktree") || return 0
  rm -f "$marker" 2>/dev/null || true
}

fm_failure_episode_reset() {
  local state=$1 mode=${2:-acquire} lock current pid acquired=0 path
  lock="$state/.turnend-claude-blocks.lock"
  case "$mode" in
    acquire)
      fm_lock_try_acquire "$lock" || return 1
      acquired=1
      ;;
    held)
      fm_current_pid current || return 1
      pid=$(cat "$lock/pid" 2>/dev/null || true)
      [ "$pid" = "$current" ] || return 1
      ;;
    *) return 1 ;;
  esac
  for path in \
    "$state/.turnend-claude-blocks" \
    "$state/.claude-autoarm-failure-notified" \
    "$state/.claude-autoarm-failure-alarmed"
  do
    if [ -d "$path" ] && [ ! -L "$path" ]; then
      [ "$acquired" -eq 0 ] || fm_lock_release "$lock"
      return 1
    fi
  done
  if ! rm -f \
    "$state/.turnend-claude-blocks" \
    "$state/.claude-autoarm-failure-notified" \
    "$state/.claude-autoarm-failure-alarmed" \
    2>/dev/null; then
    [ "$acquired" -eq 0 ] || fm_lock_release "$lock"
    return 1
  fi
  [ "$acquired" -eq 0 ] || fm_lock_release "$lock"
  return 0
}

# --- Claude Stop auto-arm generation claims -----------------------------------
# Both Stop-event participants (bin/fm-claude-stop-autoarm.sh and
# bin/fm-turnend-guard.sh --claude) coordinate through the epoch ledger
# state/.claude-autoarm-epoch, whose monotonic epoch sequence IS the claim
# generation. This is an optimistic, generation-based single-flight design:
#
#   - The CURRENT claim is the ledger's latest entry: line 1 begins with the
#     "epoch=N owner_pid=P outcome=O updated_at=T" record. A "rewake" outcome
#     also records "session_pid=S recovery_generation=G", binding that
#     handling turn to its live session-lock owner and watcher recovery episode.
#     A same-session re-anchor of state/.lock moves S with lock line 1
#     (fm_autoarm_rekey_session).
#     Line 2 is the claiming process's pid-identity, the same identity every other
#     supervision lock in this repo records (fm_pid_identity above). The
#     identity is MANDATORY: a claimant that cannot record it does not claim
#     (continuity falls to the synchronous guard), and the identity is read
#     from the ledger entry alone - never substituted from any lock - so a
#     reused pid can never authenticate someone else's stale entry. Line 3 of an
#     arming entry that recorded owner_session_id is the pid-identity of the
#     session-lock holder the claim was taken under, read the same way.
#   - A claim is OPEN (fm_autoarm_claim_open) while its outcome is "arming",
#     its owner pid is alive, its recorded identity successfully recomputes
#     and matches that pid, its owner is still REACHABLE by its session -
#     either it DESCENDS from the session-lock pid (state/.lock line 1, which
#     must be numeric: a missing or malformed lock means no session can receive
#     a rewake) or its recorded owner_session_id matches the trusted session id
#     beside that lock (state/.lock-session) WHILE the recorded pid-identity of
#     the lock holder it claimed under (entry line 3) still recomputes from the
#     lock's current holder pid. The id signal is the second one
#     the claiming hook's own admission accepts (fm_session_lock_owned_by_self),
#     so a background session whose bridge is recycled mid-cycle keeps its live
#     claim; pinning it to the recorded lock-holder identity is what keeps a
#     resumed session - same conversation id, new process - from reading its own
#     dead predecessor's orphan as open, even when that new process reuses the
#     dead holder's pid number - and it is not STUCK - stuck meaning both the
#     ledger entry and the watcher beacon (state/.last-watcher-beat) are older
#     than the guard grace, which proves the owner hung mid-arm with nothing
#     supervising (every legitimate arming phase with no watcher is bounded in
#     seconds, while a healthy hours-long cycle keeps the beacon beating).
#     The reachability test is what makes a claim deliverable: a hook whose
#     session exited mid-cycle stays alive, reparented to init, with no parent
#     to receive its exit 2, so deferring to it leaves the home deaf until a
#     captain turn (tests/fm-claude-stop-autoarm.test.sh,
#     test_orphaned_claim_from_dead_session_is_superseded_by_replacement). Such
#     an orphan fails both signals: it no longer descends from the replacement's
#     lock pid, and its recorded lock-holder identity is the dead session's,
#     whichever id the sidecar carries after lock recovery. An entry written by
#     a build before these fields existed records neither and falls back to the
#     descent signal alone.
#   - Every firing DEFERS (exits 0) to an open claim; anything else - a
#     terminal outcome, a dead or identity-mismatched owner, a stuck owner, an
#     identityless entry, or no claim at all - lets the next firing take
#     generation N+1 (fm_autoarm_claim_next). Taking a newer generation IS the
#     reclaim: a steady-state predecessor is never signalled or revoked.
#   - NO mutex is ever held across a blocking step. The owner lock
#     state/.claude-autoarm.lock survives only as a micro-mutex serializing
#     individual ledger reads-then-writes (a few non-blocking file
#     operations); a holder that dies inside the hold is reclaimed by
#     fm_lock_try_acquire's ordinary dead-owner steal.
#   - A superseded owner goes COMPLETELY silent - cleanup only. Ownership is
#     re-verified before every side effect: each arm invocation, each
#     episode-state mutation, each ledger write, and each continuation.
#   - The irrevocable commit point of a translation is the EXIT STATUS: the
#     harness delivers the collected stderr banner only on exit 2 and discards
#     it on exit 0. Markerless outcomes commit with the owned terminal ledger
#     write. The once-per-episode failure notice commits only when its marker is
#     created after the winning "failed" write in the same owned critical
#     section. A superseded generation or failed required-marker creation is
#     refused and exits 0 silently even after printing; a later generation
#     supersedes the terminal entry and retries the notice.
#
# This structurally removes the failure classes the lock-held-across-arm
# design produced: a hung owner deferring every later firing forever (observed
# 2026-08-26: a hook hung mid-arm with its ledger frozen at "arming" kept the
# watcher from ever being auto-re-armed again; and 2026-08-14: a finished
# claim whose leftover lock silenced both participants for 40 beacon-less
# minutes), a reclaim mutex held across a blocking banner write recreating the
# same unreclaimable-live-owner shape, and a reclaimed-but-alive owner racing
# its replacement to translate one close twice.
#
# Two bounded residuals are ACCEPTED INTENT, because closing them absolutely
# would require a mutex held across output or steady-state revocation, both
# deliberately rejected: (1) an owner that dies between its owned terminal
# write and its own process exit leaves a committed outcome whose banner was
# never delivered (process-death territory; the durable wake queue retains the
# underlying event), and (2) a hung old-build owner that resumes during the
# one legacy upgrade window may add one duplicate continuation. Each residual
# costs at most one extra exit-2 continuation turn absorbed by the durable
# idempotent wake queue. A claim misread as stuck in a pathological race
# (e.g. a beacon read right at system wake) likewise yields at most one extra
# arm that the watcher singleton dedupes, while the superseded owner still
# goes silent.
#
# fm_autoarm_claim_abandoned / fm_autoarm_release_abandoned below survive as
# the LEGACY shim for a lock-holding claim from a pre-generation build (the
# lock carries a role file only in that legacy shape, and in the guard's own
# short terminal-check hold): a live legacy owner still defers per the legacy
# proof, and a proven-abandoned one is reclaimed once through the steal mutex
# - with an identity-verified live owner retired via TERM first, because old
# code cannot re-check generations - so an upgrade mid-session can neither
# double-arm nor deadlock behind a hung legacy hook.
_fm_autoarm_epoch_field() {  # <epoch-file> <field>
  local file=$1 field=$2 tok
  local -a toks=()
  [ -r "$file" ] || return 1
  # 2> before <: a failed input redirection reports through whatever stderr is
  # current when it runs, so the suppression has to be established first.
  IFS=' ' read -r -a toks 2>/dev/null < "$file" || return 1
  for tok in ${toks[@]+"${toks[@]}"}; do
    case "$tok" in
      "$field="?*) printf '%s\n' "${tok#*=}"; return 0 ;;
    esac
  done
  return 1
}

# Parse the current ledger claim. Sets FM_AUTOARM_GEN, FM_AUTOARM_OWNER,
# FM_AUTOARM_OUTCOME, FM_AUTOARM_SESSION, FM_AUTOARM_RECOVERY,
# FM_AUTOARM_OWNER_SESSION_ID, FM_AUTOARM_OWNER_LOCK_IDENTITY (line 3 of the
# entry: the pid-identity of the session-lock holder as the claim was taken), and
# FM_AUTOARM_IDENTITY (line 2 of the entry, and ONLY
# line 2 - identity is never substituted from a lock, so a transient
# micro-mutex hold or a reused pid can never authenticate a stale entry).
fm_autoarm_ledger_read() {  # <state-dir>
  local state=$1 epoch
  epoch="$state/.claude-autoarm-epoch"
  FM_AUTOARM_GEN=
  FM_AUTOARM_OWNER=
  FM_AUTOARM_OUTCOME=
  FM_AUTOARM_SESSION=
  FM_AUTOARM_RECOVERY=
  FM_AUTOARM_OWNER_SESSION_ID=
  FM_AUTOARM_OWNER_LOCK_IDENTITY=
  FM_AUTOARM_IDENTITY=
  FM_AUTOARM_GEN=$(_fm_autoarm_epoch_field "$epoch" epoch) || return 1
  FM_AUTOARM_OWNER=$(_fm_autoarm_epoch_field "$epoch" owner_pid) || return 1
  FM_AUTOARM_OUTCOME=$(_fm_autoarm_epoch_field "$epoch" outcome) || return 1
  FM_AUTOARM_SESSION=$(_fm_autoarm_epoch_field "$epoch" session_pid 2>/dev/null || true)
  FM_AUTOARM_RECOVERY=$(_fm_autoarm_epoch_field "$epoch" recovery_generation 2>/dev/null || true)
  FM_AUTOARM_OWNER_SESSION_ID=$(_fm_autoarm_epoch_field "$epoch" owner_session_id 2>/dev/null || true)
  case "$FM_AUTOARM_GEN" in
    ''|*[!0-9]*) return 1 ;;
  esac
  FM_AUTOARM_IDENTITY=$(sed -n '2p' "$epoch" 2>/dev/null || true)
  FM_AUTOARM_OWNER_LOCK_IDENTITY=$(sed -n '3p' "$epoch" 2>/dev/null || true)
  return 0
}

# True when <ancestor> is <pid> itself or appears in <pid>'s parent chain,
# walking at most 16 hops up toward init.
fm_pid_descends_from() {  # <pid> <ancestor>
  local pid=$1 ancestor=$2
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16; do
    [ "$pid" = "$ancestor" ] && return 0
    pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
    case "$pid" in ''|*[!0-9]*) return 1 ;; esac
    [ "$pid" -ge 1 ] || return 1
  done
  return 1
}

# True while the CURRENT ledger claim is open and healthy - the defer predicate
# both Stop participants use. The generation-claim contract above owns the full
# predicate and its reachability and stuck proofs. fm_path_age reports an
# absent beacon as ancient, which is exactly right: arming for a full grace
# window without producing a first beat is the same hang. An identityless
# entry is never open: real generation claims always record identity, a legacy
# build's entry gets its deference from its held role-carrying lock through
# the legacy shim, and anything else must not defer.
fm_autoarm_claim_open() {  # <state-dir> [grace]
  local state=$1 grace=${2:-${FM_GUARD_GRACE:-300}} epoch current lock_pid lock_identity recorded
  epoch="$state/.claude-autoarm-epoch"
  case "$grace" in
    ''|*[!0-9]*|0) grace=300 ;;
  esac
  fm_autoarm_ledger_read "$state" || return 1
  [ "$FM_AUTOARM_OUTCOME" = arming ] || return 1
  fm_pid_alive "$FM_AUTOARM_OWNER" || return 1
  [ -n "$FM_AUTOARM_IDENTITY" ] || return 1
  current=$(fm_pid_identity "$FM_AUTOARM_OWNER" 2>/dev/null) || return 1
  [ -n "$current" ] || return 1
  [ "$current" = "$FM_AUTOARM_IDENTITY" ] || return 1
  lock_pid=$(sed -n '1p' "$state/.lock" 2>/dev/null || true)
  case "$lock_pid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  if ! fm_pid_descends_from "$FM_AUTOARM_OWNER" "$lock_pid"; then
    [ -n "$FM_AUTOARM_OWNER_SESSION_ID" ] || return 1
    [ -n "$FM_AUTOARM_OWNER_LOCK_IDENTITY" ] || return 1
    lock_identity=$(fm_pid_identity "$lock_pid" 2>/dev/null) || return 1
    [ "$lock_identity" = "$FM_AUTOARM_OWNER_LOCK_IDENTITY" ] || return 1
    _fm_wake_require_session_lock
    recorded=$(fm_session_lock_recorded_session_id "$state" 2>/dev/null || true)
    [ -n "$recorded" ] && [ "$recorded" = "$FM_AUTOARM_OWNER_SESSION_ID" ] || return 1
  fi
  if [ "$(fm_path_age "$epoch")" -ge "$grace" ] \
    && [ "$(fm_path_age "$state/.last-watcher-beat")" -ge "$grace" ]; then
    return 1
  fi
  return 0
}

# True when a stale mid-turn beacon is explained by a healthy Claude Stop
# auto-arm generation, so the pull guard must not cry supervision-off.
# The watcher runs only between turns; turn-end re-arms.
#
# Healthy means outcome=rewake with no exhausted-failure marker, bound to the
# current session-lock pid and current watcher recovery generation. The rewake
# ledger must also be at least as new as the last watcher beacon: a later beacon
# proves another between-turns watcher cycle has begun, so the rewake belongs to
# an earlier handling turn.
#
# A missing generation, a failed or exhausted episode, an open arming claim, a
# changed or dead session lock, a moved recovery generation, or an absent/later
# beacon all fail it, so a genuine lapse stays loud. Cursor autoarm homes have no
# Claude epoch ledger and fail this, keeping their existing fresh-beacon-only
# pull-guard contract. The rewake and beacon may both be older than grace: a
# legitimate handling turn can outrun grace, which is the false alarm this
# exists to stop.
fm_autoarm_midturn_healthy() {  # <state-dir> [grace]
  local state=$1 lock_pid recovery epoch_mtime beacon_mtime
  [ -e "$state/.claude-autoarm-failure-notified" ] && return 1
  [ -e "$state/.claude-autoarm-failure-alarmed" ] && return 1
  fm_autoarm_ledger_read "$state" || return 1
  [ "$FM_AUTOARM_OUTCOME" = rewake ] || return 1
  lock_pid=$(sed -n '1p' "$state/.lock" 2>/dev/null || true)
  [ -n "$FM_AUTOARM_SESSION" ] && [ "$FM_AUTOARM_SESSION" = "$lock_pid" ] || return 1
  fm_pid_alive "$lock_pid" || return 1
  fm_recovery_marker_read "$state/.watcher-down" || return 1
  recovery=${FM_RECOVERY_MARKER_TOKEN##*:}
  [ -n "$FM_AUTOARM_RECOVERY" ] && [ "$FM_AUTOARM_RECOVERY" = "$recovery" ] || return 1
  epoch_mtime=$(fm_path_mtime "$state/.claude-autoarm-epoch") || return 1
  beacon_mtime=$(fm_path_mtime "$state/.last-watcher-beat") || return 1
  [ "$epoch_mtime" -ge "$beacon_mtime" ]
}

# Atomically publish this process as the owner of generation N+1, under one
# short micro-mutex hold. Returns 0 with FM_AUTOARM_MY_GEN set on success, 2
# when a competing claimant won the race (the ledger holds an open claim), and
# 1 when the micro-mutex is contended, the mandatory identity cannot be
# computed, or the write failed.
fm_autoarm_claim_next() {  # <state-dir> [grace]
  local state=$1 grace=${2:-${FM_GUARD_GRACE:-300}} lock epoch pid gen identity session_id lock_pid lock_identity tmp
  lock="$state/.claude-autoarm.lock"
  epoch="$state/.claude-autoarm-epoch"
  FM_AUTOARM_MY_GEN=
  # Resolve the pid into a variable FIRST: expanding ${BASHPID:-$$} inside a
  # command substitution would resolve it in that subshell, recording the
  # identity of a process that exits immediately.
  pid=${BASHPID:-$$}
  identity=$(fm_pid_identity "$pid" 2>/dev/null) || return 1
  [ -n "$identity" ] || return 1
  _fm_wake_require_session_lock
  session_id=$(fm_session_lock_trusted_session_id 2>/dev/null || true)
  case "$session_id" in
    *[![:alnum:]_.-]*) session_id= ;;
  esac
  lock_pid=$(sed -n '1p' "$state/.lock" 2>/dev/null || true)
  lock_identity=$(fm_pid_identity "$lock_pid" 2>/dev/null || true)
  [ -n "$lock_identity" ] || session_id=
  fm_lock_try_acquire "$lock" || return 1
  if fm_autoarm_claim_open "$state" "$grace"; then
    fm_lock_release "$lock"
    return 2
  fi
  gen=$(_fm_autoarm_epoch_field "$epoch" epoch 2>/dev/null || true)
  case "$gen" in
    ''|*[!0-9]*) gen=0 ;;
  esac
  gen=$((gen + 1))
  tmp="$epoch.tmp.$pid"
  if ! {
      printf 'epoch=%s owner_pid=%s outcome=arming updated_at=%s' \
        "$gen" "$pid" "$(date +%s)"
      [ -z "$session_id" ] || printf ' owner_session_id=%s' "$session_id"
      printf '\n%s\n' "$identity"
      [ -z "$session_id" ] || printf '%s\n' "$lock_identity"
    } > "$tmp" 2>/dev/null || ! mv -f "$tmp" "$epoch" 2>/dev/null; then
    rm -f "$tmp" 2>/dev/null || true
    fm_lock_release "$lock"
    return 1
  fi
  fm_lock_release "$lock"
  # shellcheck disable=SC2034 # Read by callers after the claim succeeds.
  FM_AUTOARM_MY_GEN=$gen
  return 0
}

# Write a new outcome for a generation this process still owns, re-verified
# under the micro-mutex so a superseded owner can never clobber a newer claim.
# With a fourth argument, create that marker after the ledger rename in the same
# owned critical section (the once-per-episode failure notice). A marker failure
# refuses the commit even though its terminal ledger entry remains; marker-first
# ordering could permanently suppress a notice whose ledger write never won.
# Returns 0 committed, 2 refused (superseded or required-marker failure), and 1
# unable (bounded contention or ledger-write failure).
fm_autoarm_write_owned() {  # <state-dir> <gen> <outcome> [marker-file] [session-pid] [recovery-generation]
  local state=$1 gen=$2 outcome=$3 marker=${4:-} session=${5:-} recovery=${6:-} lock epoch pid identity tmp i
  lock="$state/.claude-autoarm.lock"
  epoch="$state/.claude-autoarm-epoch"
  pid=${BASHPID:-$$}
  i=0
  while ! fm_lock_try_acquire "$lock"; do
    [ "$i" -lt 20 ] || return 1
    sleep 0.02
    i=$((i + 1))
  done
  if ! fm_autoarm_ledger_read "$state" \
    || [ "$FM_AUTOARM_GEN" != "$gen" ] || [ "$FM_AUTOARM_OWNER" != "$pid" ]; then
    fm_lock_release "$lock"
    return 2
  fi
  identity=$FM_AUTOARM_IDENTITY
  tmp="$epoch.tmp.$pid"
  if ! {
      printf 'epoch=%s owner_pid=%s outcome=%s updated_at=%s' \
        "$gen" "$pid" "$outcome" "$(date +%s)"
      [ -z "$session" ] || printf ' session_pid=%s' "$session"
      [ -z "$recovery" ] || printf ' recovery_generation=%s' "$recovery"
      printf '\n'
      [ -z "$identity" ] || printf '%s\n' "$identity"
    } > "$tmp" 2>/dev/null || ! mv -f "$tmp" "$epoch" 2>/dev/null; then
    rm -f "$tmp" 2>/dev/null || true
    fm_lock_release "$lock"
    return 1
  fi
  if [ -n "$marker" ] && ! : > "$marker" 2>/dev/null; then
    fm_lock_release "$lock"
    return 2
  fi
  fm_lock_release "$lock"
  return 0
}

# Lockless pre-side-effect ownership check: true while the ledger still names
# <gen> owned by this process. A superseded owner must go silent instead of
# arming, mutating shared state, or emitting.
fm_autoarm_still_owner() {  # <state-dir> <gen>
  local state=$1 gen=$2 pid
  pid=${BASHPID:-$$}
  fm_autoarm_ledger_read "$state" || return 1
  [ "$FM_AUTOARM_GEN" = "$gen" ] && [ "$FM_AUTOARM_OWNER" = "$pid" ]
}

fm_autoarm_reset_owned() {  # <state-dir> <gen>
  local state=$1 gen=$2 lock pid
  lock="$state/.claude-autoarm.lock"
  pid=${BASHPID:-$$}
  fm_lock_try_acquire "$lock" || return 2
  if ! fm_autoarm_ledger_read "$state" \
    || [ "$FM_AUTOARM_GEN" != "$gen" ] || [ "$FM_AUTOARM_OWNER" != "$pid" ]; then
    fm_lock_release "$lock"
    return 2
  fi
  if ! fm_failure_episode_reset "$state"; then
    fm_lock_release "$lock"
    return 1
  fi
  fm_lock_release "$lock"
  return 0
}

# Move the current entry's session_pid from <old-pid> to <new-pid> when
# bin/fm-lock.sh re-anchors a live lock line 1 within the same session, so a
# rewake stays bound to the session-lock owner fm_autoarm_midturn_healthy
# reads. Every other field, the identity line, and the ledger mtime are kept,
# so neither the rewake-versus-beacon order nor the stuck proof's age moves.
# The caller holds state/.claude-autoarm.lock. Returns 0 when the entry records
# another session_pid or none, and 1 when the rewrite failed.
fm_autoarm_rekey_session() {  # <state-dir> <old-pid> <new-pid>
  local state=$1 old=$2 new=$3 epoch tok line='' tmp
  local -a toks=()
  epoch="$state/.claude-autoarm-epoch"
  [ "$(_fm_autoarm_epoch_field "$epoch" session_pid 2>/dev/null)" = "$old" ] || return 0
  IFS=' ' read -r -a toks 2>/dev/null < "$epoch" || return 1
  for tok in ${toks[@]+"${toks[@]}"}; do
    [ "$tok" != "session_pid=$old" ] || tok="session_pid=$new"
    line="${line:+$line }$tok"
  done
  tmp="$epoch.tmp.${BASHPID:-$$}"
  if { printf '%s\n' "$line" && sed '1d' "$epoch"; } > "$tmp" 2>/dev/null \
    && touch -r "$epoch" "$tmp" 2>/dev/null \
    && mv -f "$tmp" "$epoch" 2>/dev/null; then
    return 0
  fi
  rm -f "$tmp" 2>/dev/null || true
  return 1
}

# LEGACY shim (see the contract comment above): the abandonment proof for a
# lock-holding claim from a pre-generation build, recognizable by the role
# file only such claims and the guard's short terminal-check hold publish.
# A live legacy owner defers per this proof; a finished, identity-mismatched,
# or stuck one is abandoned:
#
#   1. the owner lock exists and carries the auto-arm role,
#   2. its recorded pid is numeric,
#   3. a recorded pid-identity that no longer matches the live pid is
#      abandonment on its own (pid reuse after a group kill), and otherwise
#   4. the ledger's owner_pid is exactly that pid and its outcome is present
#      and either is not "arming", or is "arming" while both the ledger entry
#      and the watcher beacon are older than the guard grace (the same stuck
#      proof as fm_autoarm_claim_open).
fm_autoarm_claim_abandoned() {  # <state-dir> [grace]
  local state=$1 grace=${2:-${FM_GUARD_GRACE:-300}} epoch lock role pid owner outcome recorded current
  lock="$state/.claude-autoarm.lock"
  epoch="$state/.claude-autoarm-epoch"
  case "$grace" in
    ''|*[!0-9]*|0) grace=300 ;;
  esac
  [ -e "$lock" ] || [ -L "$lock" ] || return 1
  role=$(fm_lock_role "$lock")
  [ "$role" = autoarm ] || return 1
  pid=$(cat "$lock/pid" 2>/dev/null || true)
  case "$pid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  recorded=$(cat "$lock/pid-identity" 2>/dev/null || true)
  if [ -n "$recorded" ] && current=$(fm_pid_identity "$pid" 2>/dev/null) \
    && [ -n "$current" ] && [ "$current" != "$recorded" ]; then
    return 0
  fi
  owner=$(_fm_autoarm_epoch_field "$epoch" owner_pid) || return 1
  [ "$owner" = "$pid" ] || return 1
  outcome=$(_fm_autoarm_epoch_field "$epoch" outcome) || return 1
  case "$outcome" in
    '') return 1 ;;
    arming)
      [ "$(fm_path_age "$epoch")" -ge "$grace" ] || return 1
      [ "$(fm_path_age "$state/.last-watcher-beat")" -ge "$grace" ] || return 1
      return 0
      ;;
  esac
  return 0
}

# Remove a proven-abandoned legacy claim so the next claimant can arm. The
# proof is re-verified while holding the lock's steal mutex, the same
# serialization fm_lock_try_acquire uses for stale-owner reclaim: while it is
# held no other process can publish the primary lock, so the window between
# proving abandonment and removing the lock cannot swallow a genuine new
# claim.
#
# Old-build code cannot re-check generations, so a LIVE proven-abandoned
# legacy owner whose recorded identity is verified to match its pid is retired
# with TERM before the lock is removed: once the TERM is successfully queued
# the process can never resume normal execution (delivery precedes any further
# user code when it continues), so a short bounded wait for observed exit is a
# courtesy, not a requirement. A pid is never signalled without a verified
# matching identity; when the kill itself fails or the identity stops matching
# mid-procedure (pid reuse), the reclaim refuses. Missing identity evidence
# never blocks the reclaim of a proven-abandoned claim - it only disables the
# TERM and the ledger graft below, keeping the documented bounded
# upgrade-window residual instead of the deadlock.
fm_autoarm_release_abandoned() {  # <state-dir> [grace]
  local state=$1 grace=${2:-${FM_GUARD_GRACE:-300}} lock steal epoch lock_pid recorded current owner line1 tmp i
  lock="$state/.claude-autoarm.lock"
  steal="$lock.steal"
  epoch="$state/.claude-autoarm-epoch"
  fm_autoarm_claim_abandoned "$state" "$grace" || return 1
  fm_lock_try_acquire_steal_mutex "$steal" || return 1
  if ! fm_autoarm_claim_abandoned "$state" "$grace"; then
    fm_lock_release "$steal"
    return 1
  fi
  lock_pid=$(cat "$lock/pid" 2>/dev/null || true)
  recorded=$(cat "$lock/pid-identity" 2>/dev/null || true)
  if [ -n "$recorded" ] && fm_pid_alive "$lock_pid" \
    && current=$(fm_pid_identity "$lock_pid" 2>/dev/null) \
    && [ -n "$current" ] && [ "$current" = "$recorded" ]; then
    # A live pid still answering to the recorded identity IS the genuine
    # legacy owner (proven stuck or blocked after a terminal write): retire it
    # before removing its lock, because old-build code cannot re-check
    # generations. A pid the recorded identity does NOT verify - reused,
    # unverifiable, or never recorded - is NEVER signalled; those shapes are
    # reclaimed as-is, which is safe exactly because the recorded owner is
    # gone or was never provably this process.
    if ! kill -TERM "$lock_pid" 2>/dev/null; then
      fm_lock_release "$steal"
      return 1
    fi
    i=0
    while [ "$i" -lt 20 ] && fm_pid_alive "$lock_pid"; do
      sleep 0.05
      i=$((i + 1))
    done
  fi
  # Preserve the legacy lock's identity evidence in the ledger before the lock
  # disappears, keeping the ledger's original mtime so the stuck proof's age
  # window is not silently reopened. Best effort.
  if [ -n "$recorded" ] && [ -n "$lock_pid" ] \
    && owner=$(_fm_autoarm_epoch_field "$epoch" owner_pid 2>/dev/null) \
    && [ "$owner" = "$lock_pid" ] \
    && [ -z "$(sed -n '2p' "$epoch" 2>/dev/null)" ]; then
    line1=$(sed -n '1p' "$epoch" 2>/dev/null || true)
    tmp="$epoch.tmp.${BASHPID:-$$}"
    if [ -n "$line1" ] \
      && printf '%s\n%s\n' "$line1" "$recorded" > "$tmp" 2>/dev/null \
      && touch -r "$epoch" "$tmp" 2>/dev/null \
      && mv -f "$tmp" "$epoch" 2>/dev/null; then
      :
    fi
    rm -f "$tmp" 2>/dev/null || true
  fi
  fm_lock_remove_path "$lock" || true
  fm_lock_release "$steal"
  [ -e "$lock" ] || [ -L "$lock" ] || return 0
  return 1
}

fm_wake_clean_field() {
  LC_ALL=C tr '\t\r\n' '   '
}

fm_wake_append() {
  local status=0
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || return 1
  fm_wake_append_locked "$@" || status=$?
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  return "$status"
}

# Polling readers must retain their input and retry if another process owns
# the queue. Keep the contention result distinct from a publication failure.
fm_wake_append_try() {
  local status=0
  fm_lock_try_acquire "$FM_WAKE_QUEUE_LOCK" || return 75
  fm_wake_append_locked "$1" "$2" "$3" try || status=$?
  fm_lock_release "$FM_WAKE_QUEUE_LOCK" || return 1
  return "$status"
}

# fm_wake_append_locked <kind> <key> <payload> [try]
# Locked core of fm_wake_append: appends the wake row under an already-held
# FM_WAKE_QUEUE_LOCK. Callers that must commit another durable record atomically
# with the append (holding this lock excludes the drain's acknowledgement, which
# deletes consumed rows under the same lock) acquire the lock once, run this and
# their own write, then release. FM_WAKE_APPENDED distinguishes an idempotent
# success from one that created a new row.
fm_wake_append_locked() {
  local kind=$1 key=$2 payload=$3 bound=${4:-} clean_key clean_payload status_text='' epoch seq seq_file status
  local recovery_marker destination replacement='' ship
  FM_WAKE_APPENDED=0
  case "$kind" in
    signal|stale|check|heartbeat) ;;
    *) printf 'fm_wake_append: invalid wake kind: %s\n' "$kind" >&2; return 2 ;;
  esac

  clean_key=$(printf '%s' "$key" | fm_wake_clean_field)
  clean_payload=$(printf '%s' "$payload" | fm_wake_clean_field)
  # A held diagnosis can be released while a previous alarm is still
  # pending. Preserve that row and sequence across the producer retry.
  if [ "$kind" = check ] && [[ "$clean_key" =~ ^budget:[a-z0-9_]+$ ]] &&
    [[ "$clean_payload" = "check: behavior budget exceeded: ${clean_key#budget:}="* ]] &&
    fm_wake_queued_carries_locked check "$clean_key" "check: behavior budget exceeded: ${clean_key#budget:}="; then
    return 0
  fi
  if [ "$kind" = check ] && { [ "$clean_key" = budget:operational-progress ] || [ "$clean_key" = budget:operational-slots ]; }; then
    # Deduplicate under the same lock as append. A held ship retains its
    # exact sequence while other deliveries and test pressure remain due.
    fm_wake_operational_task "$clean_payload" ship
    if [ -n "$ship" ]; then
      fm_wake_queued_carries_locked check "$clean_key" "next task $ship; owner primary:" && return 0
    elif awk -F '\t' '$3 == "check" && $4 ~ /^budget:operational-(progress|slots)$/ && !index($5, "next task ") { found=1 }
                      END { exit !found }' "$FM_WAKE_QUEUE" 2>/dev/null; then
      return 0
    fi
  fi
  if [ "$kind" = check ] && [[ "$clean_key" = procevent:* ]] &&
    fm_wake_queued_carries_locked check "$clean_key"; then
    return 0
  fi
  if [ "$kind" = signal ] && fm_wake_status_key_map "$clean_key"; then
    status_text=$(fm_wake_status_preview "$STATE/$FM_WAKE_STATUS_KEY") || status_text=''
  fi
  epoch=$(date +%s)
  seq_file="$STATE/.wake-queue.seq"
  recovery_marker="$STATE/.watcher-down"
  status=0

  _fm_recovery_marker_publish "$recovery_marker" downtime "$bound" append || status=$?
  [ "$status" -ne 75 ] || return 75
  if [ "$status" -eq 0 ]; then
    seq=$(cat "$seq_file" 2>/dev/null || echo 0)
    case "$seq" in
      ''|*[!0-9]*) seq=0 ;;
    esac
    # A lost or unreadable counter must not reuse a queued row's sequence: an
    # outstanding sequence-bound acknowledgement would consume the new row.
    # Compare and print the decimal text, never an awk number: awk floats lose
    # exactness and may format large values in scientific notation.
    seq=$(awk -F '\t' -v n="$seq" '
      function digits(v) { sub(/^0+/, "", v); return v }
      NF >= 5 && $2 ~ /^[0-9]+$/ {
        a = digits($2); b = digits(n)
        if (length(a) > length(b) || (length(a) == length(b) && ("" a) > ("" b))) n = $2
      }
      END { print n }
    ' "$FM_WAKE_QUEUE" 2>/dev/null || printf '%s\n' "$seq")
    seq=$((10#$seq + 1))
    printf '%s\n' "$seq" > "$seq_file" || status=$?
  fi
  if [ "$status" -eq 0 ]; then
    destination=$FM_WAKE_QUEUE
    if [ "$kind" = check ] && [[ "$clean_key" = obligation:* ]] &&
      fm_wake_queued_carries_locked check "$clean_key"; then
      replacement=$(mktemp "$STATE/.wake-queue.reminder.XXXXXX") || status=$?
      if [ "$status" -eq 0 ]; then
        destination=$replacement
        _fm_wake_omit_check "$clean_key" > "$replacement" || status=$?
      fi
    fi
  fi
  if [ "$status" -eq 0 ]; then
    if [ -n "$status_text" ]; then
      printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$epoch" "$seq" "$kind" "$clean_key" "$clean_payload" "$status_text" >> "$destination" || status=$?
    else
      printf '%s\t%s\t%s\t%s\t%s\n' "$epoch" "$seq" "$kind" "$clean_key" "$clean_payload" >> "$destination" || status=$?
    fi
    if [ "$status" -eq 0 ] && [ -n "$replacement" ]; then
      _fm_atomic_replace "$replacement" "$FM_WAKE_QUEUE" || status=$?
    fi
  fi
  if [ "$status" -ne 0 ]; then
    [ -z "$replacement" ] || rm -f -- "$replacement"
    _fm_wake_append_recovery_restore_locked "$bound" || true
  else
    # shellcheck disable=SC2034 # publish_result in fm-procevent.sh counts new rows.
    FM_WAKE_APPENDED=1
    if [ "${FM_DIAGNOSTICS:-1}" != 0 ]; then
      local eligible_since=-
      fm_wake_row_decide "$kind" "$clean_key" "$clean_payload"
      case "$FM_WAKE_ROW_STATE" in
        due) eligible_since=$epoch ;;
        held|retired) eligible_since=0 ;;
      esac
      if [ ! -L "$FM_WAKE_PRESENTED_FILE" ] && { [ ! -e "$FM_WAKE_PRESENTED_FILE" ] || [ -f "$FM_WAKE_PRESENTED_FILE" ]; }; then
        printf '%s-%s 0 %s\n' "$epoch" "$seq" "$eligible_since" 2>/dev/null >> "$FM_WAKE_PRESENTED_FILE" || true
      fi
    fi
    FM_WAKE_APPEND_RECOVERY_PREVIOUS_TOKEN=
    FM_WAKE_APPEND_RECOVERY_PUBLISHED_TOKEN=
  fi
  return "$status"
}

_fm_wake_omit_check() {  # <exact check key>
  FM_WAKE_EXCLUDED_KEY=$1 awk -F '\t' \
    'NF < 5 || $3 != "check" || $4 != ENVIRON["FM_WAKE_EXCLUDED_KEY"]' "$FM_WAKE_QUEUE"
}

# fm_wake_queued_keys <kind>
# Print the distinct keys currently queued for <kind>, oldest first. Read under
# the append lock so a concurrent append is never observed half-written. The
# durable queue stays the authority: a key appears here exactly while a record
# for it is queued and unacknowledged, and disappears only after post-handling
# acknowledgement consumes it.
fm_wake_queued_keys() {
  local kind=$1
  case "$kind" in
    signal|stale|check|heartbeat) ;;
    *) printf 'fm_wake_queued_keys: invalid wake kind: %s\n' "$kind" >&2; return 2 ;;
  esac
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK"
  fm_wake_queued_keys_locked "$kind"
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
}

fm_wake_queued_keys_locked() {
  local kind=$1
  awk -F '\t' -v kind="$kind" 'NF >= 5 && $3 == kind && !seen[$4]++ { print $4 }' \
    "$FM_WAKE_QUEUE" 2>/dev/null || true
}

# fm_wake_queued_carries_locked: 0 iff an unacknowledged queued row of <kind>
# for exactly <key> carries <needle> in its payload. The payload-shaped twin of
# fm_wake_queued_keys_locked, for a publisher that must write one wake of a
# given shape at most once: the durable queue stays the authority, so a row
# matches only while the supervisor has not consumed it, and no separate
# duplicate ledger can drift from what was actually published.
# Without a needle, match any payload for that exact key.
# <kind> <key> [needle]
fm_wake_queued_carries_locked() {
  local kind=$1 key=$2 needle=${3:-}
  [ "$#" -eq 2 ] || [ -n "$needle" ] || return 1
  FM_WAKE_MATCH_KEY=$key awk -F '\t' -v kind="$kind" -v needle="$needle" \
    'NF >= 5 && $3 == kind && $4 == ENVIRON["FM_WAKE_MATCH_KEY"] && (needle == "" || index($5, needle)) { found = 1; exit }
     END { exit !found }' "$FM_WAKE_QUEUE" 2>/dev/null
}

fm_wake_secondmate_progress_marker_write() { # <task> <observed-at> <oldest-row-key>
  local task=$1 observed_at=$2 oldest_row_key=$3 marker tmp
  case "$task" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  case "$observed_at" in ''|*[!0-9]*) return 1 ;; esac
  case "$oldest_row_key" in ''|*[!0-9-]*) return 1 ;; esac
  marker="$STATE/.secondmate-wake-progress-$task"
  if [ -e "$marker" ] || [ -L "$marker" ]; then
    [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
  fi
  tmp=$(mktemp "$STATE/.secondmate-wake-progress.XXXXXX") || return 1
  if ! printf '%s\t%s\n' "$observed_at" "$oldest_row_key" > "$tmp" || ! chmod 0600 "$tmp" \
    || ! _fm_atomic_replace "$tmp" "$marker"; then
    rm -f -- "$tmp"
    return 1
  fi
}

fm_wake_secondmate_ring_marker_write() { # <task> <row-key>
  local task=$1 row_key=$2 marker tmp
  case "$task" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  case "$row_key" in ''|*[!0-9-]*) return 1 ;; esac
  marker="$STATE/.secondmate-wake-ring-$task"
  if [ -e "$marker" ] || [ -L "$marker" ]; then
    [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
  fi
  tmp=$(mktemp "$STATE/.secondmate-wake-ring.XXXXXX") || return 1
  if ! printf '%s\n' "$row_key" > "$tmp" || ! chmod 0600 "$tmp" \
    || ! _fm_atomic_replace "$tmp" "$marker"; then
    rm -f -- "$tmp"
    return 1
  fi
}

fm_wake_secondmate_stall_marker_write() { # <task> <row-key>
  local task=$1 row_key=$2 marker tmp
  case "$task" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  case "$row_key" in ''|*[!0-9-]*) return 1 ;; esac
  marker="$STATE/.secondmate-wake-stall-$task"
  if [ -e "$marker" ] || [ -L "$marker" ]; then
    [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
  fi
  tmp=$(mktemp "$STATE/.secondmate-wake-stall.XXXXXX") || return 1
  if ! printf '%s\n' "$row_key" > "$tmp" || ! chmod 0600 "$tmp" \
    || ! _fm_atomic_replace "$tmp" "$marker"; then
    rm -f -- "$tmp"
    return 1
  fi
}

fm_wake_secondmate_stall_receipt_write() { # <task> <row-key>
  local task=$1 row_key=$2 root task_dir receipt tmp
  case "$task" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  case "$row_key" in ''|*[!0-9-]*) return 1 ;; esac
  root="$STATE/.secondmate-wake-stall-receipts"
  task_dir="$root/$task"
  if [ -e "$root" ] || [ -L "$root" ]; then
    [ -d "$root" ] && [ ! -L "$root" ] || return 1
  else
    mkdir "$root" || return 1
    chmod 0700 "$root" || return 1
  fi
  if [ -e "$task_dir" ] || [ -L "$task_dir" ]; then
    [ -d "$task_dir" ] && [ ! -L "$task_dir" ] || return 1
  else
    mkdir "$task_dir" || return 1
    chmod 0700 "$task_dir" || return 1
  fi
  receipt="$task_dir/$row_key"
  [ "$(cat "$receipt" 2>/dev/null || true)" != "$row_key" ] || return 0
  tmp=$(mktemp "$task_dir/.receipt.XXXXXX") || return 1
  if ! printf '%s\n' "$row_key" > "$tmp" || ! chmod 0600 "$tmp" \
    || ! _fm_atomic_replace "$tmp" "$receipt"; then
    rm -f -- "$tmp"
    return 1
  fi
}

fm_wake_commit_primary_action_check_locked() { # <wake-key> <payload>
  local rest=${1#primary-action:} task key folder pending published description
  case "$rest" in *:*) ;; *) return 0 ;; esac
  task=${rest%%:*}; key=${rest#*:}
  case "$task:$key" in *[!A-Za-z0-9._:-]*|:*|*:|.*:*|*:.*|*:*:*) return 0 ;; esac
  folder="$STATE/primary-actions/$task"
  pending="$folder/.check-pending-$key"
  published="$folder/.check-published-$key"
  [ -f "$pending" ] && [ -f "$folder/$key" ] || return 0
  description=$(cat "$pending") || return 1
  [ "$2" = "check: action for the primary: $task ($key): $description" ] || return 0
  [ "$(cat "$folder/$key")" = "$description" ] || return 1
  [ ! -e "$published" ] && [ ! -L "$published" ] || return 1
  _fm_atomic_replace "$pending" "$published"
}

fm_wake_commit_action_digest_locked() { # <payload>
  local pending="$STATE/.obligation-primary-actions.pending" message
  [ -f "$pending" ] || return 0
  IFS= read -r message < "$pending" || return 1
  [ "$message" = "$1" ] || return 0
  _fm_atomic_replace "$pending" "$STATE/.obligation-primary-actions.received"
}

fm_wake_commit_worker_deadline_locked() { # <check-key> <payload>
  local key=${1#obligation:} file pending message identity current
  [[ $key =~ ^(wait|work)-[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || return 0
  file="$STATE/.obligation-$key"
  pending="$STATE/.deadline-pending-$key"
  [ -f "$pending" ] || return 0
  { IFS= read -r; IFS= read -r; IFS= read -r identity; IFS= read -r; IFS= read -r message; } < "$pending" || return 1
  [ "$message" = "$2" ] || return 0
  if [ -f "$file" ] && { IFS= read -r; IFS= read -r; IFS= read -r current; } < "$file" &&
    [ "$identity" = "$current" ]; then
    _fm_atomic_replace "$pending" "$file"
  else
    rm -f -- "$pending"
  fi
}

# The producer normally records publication under this same lock. If it
# stopped after the append, preserve the proof before consuming its check.
fm_wake_commit_ack_receipts() { # <comma-separated sequences or empty> [<rows-file>]
  local cutoff=$1 rows=${2:-} key payload seq rest epoch task row_key
  while IFS=$'\t' read -r key payload; do
    case "$key" in
      obligation:wait-*|obligation:work-*)
        fm_wake_commit_worker_deadline_locked "$key" "$payload" || return 1
        continue ;;
      obligation:primary-actions)
        fm_wake_commit_action_digest_locked "$payload" || return 1
        continue ;;
      primary-action:*)
        fm_wake_commit_primary_action_check_locked "$key" "$payload" || return 1
        continue ;;
    esac
    seq=${key##*-}
    rest=${key%-*}
    epoch=${rest##*-}
    task=${rest#secondmate-wake-loop-}
    task=${task%-"$epoch"}
    case "$seq" in ''|*[!0-9]*) return 1 ;; esac
    case "$epoch" in ''|*[!0-9]*) return 1 ;; esac
    case "$task" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
    row_key="$epoch-$seq"
    fm_wake_secondmate_stall_receipt_write "$task" "$row_key" || return 1
  done < <(awk -F '\t' -v cutoff="$cutoff" -v rows="$rows" '
    BEGIN { if (rows != "") while ((getline line < rows) > 0) owned[line]=1 }
    NF >= 5 && $2 ~ /^[0-9]+$/ && (index("," cutoff ",", "," $2 ",") || (cutoff == "" && rows != "")) \
      && (rows == "" || ($2 in owned)) && $3 == "check" \
      && ($4 ~ /^secondmate-wake-loop-[A-Za-z0-9._-]+-[0-9]+-[0-9]+$/ || $4 ~ /^primary-action:/ || $4 ~ /^obligation:(primary-actions$|wait-|work-)/) {
      print $4 "\t" $5
    }
  ' "$FM_WAKE_QUEUE" 2>/dev/null)
}

fm_wake_restore_queue() {
  local drained=$1 restore
  restore="$STATE/.wake-queue.restore.$(fm_current_pid)"
  if [ -e "$FM_WAKE_QUEUE" ]; then
    cat "$drained" "$FM_WAKE_QUEUE" > "$restore" && mv "$restore" "$FM_WAKE_QUEUE"
  else
    mv "$drained" "$FM_WAKE_QUEUE"
  fi
}

# fm_wake_queue_prune_task <state> <task-id> [target]
# Prune pending durable wakes for <task-id> and its recorded <target> from
# the wake queue. Removes stale wakes for <target>, signal wakes for the task's
# status or turn-ended files, and task-specific check wakes.
fm_wake_queue_prune_task() {  # <state> <task-id> [target]
  local state=$1 task=$2 target=${3:-}
  local queue="$state/.wake-queue" lock="$state/.wake-queue.lock" tmp
  [ -f "$queue" ] || return 0
  [ -s "$queue" ] || return 0
  fm_lock_acquire_wait "$lock" || return 1
  tmp=$(mktemp "$state/.wake-queue.prune.XXXXXX") || { fm_lock_release "$lock"; return 1; }
  chmod 0600 "$tmp" 2>/dev/null || true
  awk -F '\t' -v task="$task" -v target="$target" -v state="$state" '
    NF >= 5 {
      if ($3 == "stale" && target != "" && $4 == target) next
      if ($3 == "signal" && ($4 == task || $4 == task ".status" || $4 == task ".turn-ended" || $4 == state "/" task ".status" || $4 == state "/" task ".turn-ended")) next
      if ($3 == "check" && $4 == state "/" task ".check.sh") next
    }
    { print }
  ' "$queue" > "$tmp" || { rm -f "$tmp"; fm_lock_release "$lock"; return 1; }
  if ! _fm_atomic_replace "$tmp" "$queue"; then
    rm -f "$tmp"
    fm_lock_release "$lock"
    return 1
  fi
  fm_lock_release "$lock"
}

# fm_wake_queue_prune_checks <state> <key-prefix>
# Remove queued check wakes whose key starts with <key-prefix>, for a producer
# whose newer row supersedes them.
fm_wake_queue_prune_checks() {  # <state> <key-prefix> [exact]
  local lock="$1/.wake-queue.lock" rc=0
  [ -n "$2" ] && [ -s "$1/.wake-queue" ] || return 0
  fm_lock_acquire_wait "$lock" || return 1
  fm_wake_queue_prune_checks_locked "$@" || rc=$?
  fm_lock_release "$lock"
  return "$rc"
}

fm_wake_queue_prune_checks_locked() {  # <state> <key-prefix> [exact]
  local state=$1 prefix=$2 exact=${3:-}
  local queue="$state/.wake-queue" tmp
  [ -n "$prefix" ] && [ -s "$queue" ] || return 0
  tmp=$(mktemp "$state/.wake-queue.prune.XXXXXX") || return 1
  chmod 0600 "$tmp" 2>/dev/null || true
  awk -F '\t' -v prefix="$prefix" -v exact="$exact" '
    NF >= 5 && $3 == "check" && (exact == "exact" ? $4 == prefix : index($4, prefix) == 1) { next }
    { print }
  ' \
    "$queue" > "$tmp" || { rm -f -- "$tmp"; return 1; }
  if ! _fm_atomic_replace "$tmp" "$queue"; then
    rm -f -- "$tmp"
    return 1
  fi
}

fm_wake_print_deduped() {
  local file=$1
  awk -F '\t' -v retired="$FM_WAKE_RETIRED_CHECK_PATTERN" '
    $3 == "check" && $4 ~ retired { next }
    NF >= 5 {
      dedupe = $3 SUBSEP $4
      if ($3 == "heartbeat") {
        dedupe = "heartbeat"
      }
      if (!(dedupe in seen)) {
        order[++count] = dedupe
        seen[dedupe] = 1
      }
      line[dedupe] = $0
    }
    END {
      for (i = 1; i <= count; i++) {
        print line[order[i]]
      }
    }
  ' "$file"
}

# --- branch grant evidence and per-actor pending rows ------------------------
#
# docs/watcher-continuity.md "Per-actor acknowledgement" owns the contract these
# helpers read; this is its single implementation, shared by the drain (which
# repairs and consumes a grant under the queue lock), the grant publisher, and
# the guard (which only counts, and never takes the lock).

# 0 when <rows-file> is a non-empty list of distinct sequence numbers.
fm_wake_grant_rows_valid() {  # <rows-file>
  [ -s "$1" ] && awk 'BEGIN { ok=1 } !/^[0-9]+$/ || seen[$0]++ { ok=0 } END { exit !ok }' "$1"
}

# 0 when <owner-file> holds the supported record, names a live process whose
# identity still matches what was recorded, and matches any expected pid and
# generation the caller pins. An unreadable, malformed, or superseded record is
# not a match, so uncertainty reads as "no live owner".
fm_wake_branch_owner_matches() {  # <owner-file> [<pid>] [<generation>]
  local file=$1 expected_pid=${2:-} expected_generation=${3:-}
  local version pid identity generation current extra
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  exec 8< "$file" || return 1
  IFS= read -r version <&8 || { exec 8<&-; return 1; }
  IFS= read -r pid <&8 || { exec 8<&-; return 1; }
  IFS= read -r identity <&8 || { exec 8<&-; return 1; }
  IFS= read -r generation <&8 || { exec 8<&-; return 1; }
  if IFS= read -r extra <&8; then exec 8<&-; return 1; fi
  exec 8<&-
  [ "$version" = fm-branch-eligible-owner-v1 ] || return 1
  case "$pid" in ''|*[!0-9]*|1) return 1 ;; esac
  case "$generation" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  [ -z "$expected_pid" ] || [ "$pid" = "$expected_pid" ] || return 1
  [ -z "$expected_generation" ] || [ "$generation" = "$expected_generation" ] || return 1
  current=$(fm_pid_identity "$pid" 2>/dev/null) || return 1
  [ -n "$current" ] && [ "$current" = "$identity" ]
}

# 0 when a branch grant is currently reserving rows: a valid row snapshot whose
# recorded owner is still live. Anything else means no row is reserved.
fm_wake_branch_grant_live() {  # <rows-file> <owner-file>
  fm_wake_grant_rows_valid "$1" && fm_wake_branch_owner_matches "$2"
}

# A Claude primary selects this receiver through the installed Stop command.
# An unreadable declaration leaves the receiver selection unknown.
_fm_wake_claude_receiver_selected() {
  local settings="$FM_HOME/.claude/settings.json" rc=0
  [ -e "$settings" ] || [ -L "$settings" ] || return 1
  [ -f "$settings" ] || return 2
  jq -e '
    if type != "object" or (.hooks != null and (.hooks | type) != "object") then
      error("invalid Claude hook declaration")
    else
      any(.hooks.Stop[]?.hooks[]?;
        .type == "command" and (.command | strings | contains("fm-claude-stop-autoarm.sh")))
    end
  ' "$settings" >/dev/null 2>&1 || rc=$?
  case "$rc" in 0|1) return "$rc" ;; *) return 2 ;; esac
}

# Return 0 for a selected native receiver, 1 for manual fallback, 2 when
# identity or selection is unproved. Selection survives transport failures.
# Inspect the lock holder, since installations ship declarations for both
# harnesses and the drain may run outside the owner process tree.
fm_wake_drain_uses_hook() {  # <actor>
  [ "$1" = main ] || return 1
  local config=${FM_CONFIG_OVERRIDE:-$FM_HOME/config} daemon codex_selection owner_pid
  if fm_afk_daemon_owns_supervision "$STATE" &&
    fm_lock_read_value daemon "$STATE/.supervise-daemon.lock/pid" && [ "$PPID" = "$daemon" ]; then
    return 1
  fi
  codex_selection="$config/codex-native-supervision.json"
  [ ! -L "$STATE/.lock" ] || return 2
  _fm_wake_require_session_lock || return 2
  fm_session_lock_inspect "$STATE"
  case "$FM_LOCK_INSPECT_STATE:$FM_HARNESS_NAME" in
    held:claude) _fm_wake_claude_receiver_selected ;;
    held:codex)
      (
        owner_pid=$FM_LOCK_INSPECT_PID
        # shellcheck source=bin/fm-codex-native-lib.sh
        . "$FM_WAKE_LIB_DIR/fm-codex-native-lib.sh"
        fm_codex_drain_selection "$config" "$STATE" "$owner_pid"
      )
      ;;
    held:coordinator) return 1 ;;
    free:*|stale:*)
      [ ! -e "$codex_selection" ] && [ ! -L "$codex_selection" ] && return 1
      return 2
      ;;
    *) return 2 ;;
  esac
}

fm_wake_filter_rows_locked() {  # <queue view> <sequence file> <include|exclude> [ack]
  awk -F '\t' -v seqs="$2" -v select="$3" -v obsolete="$FM_WAKE_RETIRED_CHECK_PATTERN" -v mode="${4:-}" '
    BEGIN { while ((getline line < seqs) > 0) keep["s" line]=1 }
    NF >= 5 && $2 ~ /^[0-9]+$/ && (("s" $2 in keep) == (select == "include")) &&
      !(mode != "ack" && $3 == "check" && $4 ~ obsolete)
  ' "$1"
}

_fm_wake_delivery_rows_locked() {  # <actor> [ack] [<clock-observations>] [<quota mode>]
  local fm_wake_idle_samples='' fm_wake_idle_deadline='' fm_notice_scope='' fm_notice_budget_scope=''
  local actor=$1 rows="$STATE/.branch-eligible-rows" owner="$STATE/.branch-eligible-owner"
  local mode=${2:-} observations=${3:-/dev/null} quota=${4:-all} grant row epoch sequence kind key payload
  case "$actor" in
    main|branch) ;;
    *) return 2 ;;
  esac
  [ -e "$FM_WAKE_QUEUE" ] || return 0
  [ -f "$FM_WAKE_QUEUE" ] && [ ! -L "$FM_WAKE_QUEUE" ] || return 1
  if fm_wake_branch_owner_matches "$owner"; then
    fm_wake_grant_rows_valid "$rows" || return 1
  else
    [ "$actor" != branch ] || return 1
    rows=''
  fi
  grant=$rows
  (
    set -o pipefail
    _fm_wake_filter_pending_rows "$actor" "$grant" '' < "$FM_WAKE_QUEUE" |
      while IFS= read -r row; do
        [ "$row" != '!' ] || continue
        # A receipt settles exactly the rows the actor was shown. A hold or a
        # settled result that began after the offer only governs presentation:
        # excluding the row here left it queued, and it was shown again when
        # its task paused again (row 28270, 10 Dec).
        if [ "$mode" != ack ]; then
          IFS=$'\t' read -r epoch sequence kind key payload <<< "$row"
          fm_wake_quota_row_allowed "$quota" "$kind" "$key" || continue
          fm_wake_row_decide "$kind" "$key" "$payload" '' "$epoch" "$sequence"
          [ "$observations" = /dev/null ] ||
            printf '%s-%s %s\n' "$epoch" "$sequence" "$FM_WAKE_ROW_STATE" 2>/dev/null >> "$observations" || true
          case "$FM_WAKE_ROW_STATE" in held|retired) continue ;; esac
        fi
        printf '%s\n' "$row" || return 1
      done
  )
}

_fm_wake_delivery_context() {  # <eligible rows>
  local row kind key context decisions path seen=' ' preview
  while IFS= read -r row; do
    printf '%s\n' "$row" || return 1
    IFS=$'\t' read -r _ _ kind key _ <<< "$row"
    context=''
    if [ "$kind" = signal ] && fm_wake_status_key_map "$key"; then
      path="$STATE/$FM_WAKE_STATUS_KEY"
      case "$seen" in *" $FM_WAKE_STATUS_KEY "*) printf '\n' || return 1; continue ;; esac
      seen+="$FM_WAKE_STATUS_KEY "
      if [[ "$row" != *$'\t'*$'\t'*$'\t'*$'\t'*$'\t'* ]]; then
        if preview=$(fm_wake_status_preview "$path") && [ -n "$preview" ]; then
          context="Legacy unclassified status at delivery (original event not attested): $preview"
        else
          context='Legacy status unavailable at delivery (no status captured at enqueue).'
        fi
      fi
      _fm_wake_require_classify
      decisions=$(status_open_decisions "$path") || return 1
      if [ -n "$decisions" ]; then
        decisions=$(printf '%s\n' "$decisions" | LC_ALL=C awk -F '\t' '
          { key=$1; verb=$2; sub(/^[^\t]*\t[^\t]*\t/, ""); printf "%s[key=%s] %s: %s", (NR > 1 ? " | " : ""), key, verb, $0 }
        ') || return 1
        context="${context:+$context }Open decisions for ${FM_WAKE_STATUS_KEY%.status}: $decisions. Answer each by its key."
      fi
    fi
    printf '%s\n' "$context" || return 1
  done < "$1"
}

# Main's native receivers never run the drain, which held the only purge of
# rows no actor can consume: they stayed queued with a clock still reading
# "due since enqueue" (14 phantom rows in the 12 Dec budget alarm). A row an
# explicit selection showed stays until its acknowledgement, as in the drain.
# During a relay transfer the receipt owns removals, because the former owner
# is released by acknowledgement of the rows it owed; the next view purges.
_fm_wake_purge_retired_locked() {  # <clock-observations>
  local kept scoped=/dev/null
  grep -q ' retired$' "$1" 2>/dev/null || return 0
  if compgen -G "$STATE/.lock-retired.*" >/dev/null; then
    # shellcheck source=/dev/null # Separate lint root shared with the drain.
    . "$FM_WAKE_LIB_DIR/fm-lock-transfer-ack-lib.sh"
    fm_transfer_ack_all_complete "$STATE" || return 0
  fi
  [ -f "$FM_WAKE_QUEUE" ] && [ ! -L "$FM_WAKE_QUEUE" ] || return 0
  [ ! -f "$STATE/.wake-scoped-presentations" ] || scoped="$STATE/.wake-scoped-presentations"
  kept=$(mktemp "$STATE/.wake-queue.retire.XXXXXX") || return 1
  if chmod 0600 "$kept" && LC_ALL=C awk -F '\t' -v observations="$1" -v scoped="$scoped" '
    BEGIN {
      while ((getline line < observations) > 0) { split(line, f, " "); if (f[2] == "retired") gone[f[1]] = 1 }
      while ((getline line < scoped) > 0) { split(line, f, " "); shown[f[1]] = 1 }
    }
    NF >= 5 && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && (($1 "-" $2) in gone) && !($2 in shown) { next }
    { print }
  ' "$FM_WAKE_QUEUE" > "$kept"; then
    # An unchanged queue is not rewritten: watchers treat a write as activity.
    if cmp -s "$kept" "$FM_WAKE_QUEUE"; then rm -f -- "$kept"; return 0; fi
    _fm_atomic_replace "$kept" "$FM_WAKE_QUEUE" && return 0
  fi
  rm -f -- "$kept"
  return 1
}

# Pin worker-message rows while holding the queue lock, before a delivery
# snapshot can leave it. Failed or unconfirmed transport remains ambiguous and
# therefore stays pinned. A later snapshot drops pins for rows already removed.
fm_wake_pin_worker_offers_locked() { # <eligible rows>
  local marker="$STATE/.wake-worker-offers" old=/dev/null tmp
  [ ! -L "$marker" ] || return 1
  if [ -e "$marker" ]; then
    [ -f "$marker" ] && [ -r "$marker" ] || return 1
    old=$marker
  elif ! LC_ALL=C awk -F '\t' '$3 == "check" && $4 ~ /^worker-message:/ { found=1; exit } END { exit !found }' "$1"; then
    return 0
  fi
  [ -e "$FM_WAKE_QUEUE" ] || return 0
  [ -f "$FM_WAKE_QUEUE" ] && [ -r "$FM_WAKE_QUEUE" ] && [ ! -L "$FM_WAKE_QUEUE" ] || return 1
  tmp=$(mktemp "$STATE/.wake-worker-offers.XXXXXX") || return 1
  if LC_ALL=C awk -F '\t' -v old="$old" -v queue="$FM_WAKE_QUEUE" '
    BEGIN {
      while ((rc = (getline line < old)) > 0) pinned[line]=1
      if (rc < 0) exit 1
      while ((rc = (getline line < queue)) > 0) {
        split(line, f, "\t"); if (f[1] ~ /^[0-9]+$/ && f[2] ~ /^[0-9]+$/) queued[f[1] "-" f[2]]=1
      }
      if (rc < 0) exit 1
    }
    $3 == "check" && $4 ~ /^worker-message:/ { pinned[$1 "-" $2]=1 }
    END { for (id in pinned) if (id in queued) print id }
  ' "$1" > "$tmp" && chmod 600 "$tmp"; then
    if [ ! -s "$tmp" ]; then rm -f -- "$tmp" "$marker"; return 0; fi
    if [ -f "$marker" ] && cmp -s "$tmp" "$marker"; then rm -f -- "$tmp"; return 0; fi
    _fm_atomic_replace "$tmp" "$marker" && return 0
  fi
  rm -f -- "$tmp"
  return 1
}

# Every writer of this scratch holds the queue lock, so remnants here belong
# to interrupted writers. Never remove the durable ledger itself here.
fm_wake_clean_worker_offer_scratch_locked() {
  local scratch
  for scratch in "$STATE"/.wake-worker-offers.??????; do
    [ -e "$scratch" ] || [ -L "$scratch" ] || continue
    rm -f -- "$scratch" || return 1
  done
}

# If pins cannot be persisted, retain workers in the queue and offer only
# unrelated rows. The caller supplies two private files under the queue lock.
fm_wake_pin_or_filter_worker_offers_locked() { # <view> <scratch>
  local view=$1 scratch=$2 mode=${3:-fallback} marker="$STATE/.wake-worker-offers"
  FM_WAKE_WORKERS_WITHHELD=0
  if ! LC_ALL=C awk -F '\t' '$3 == "check" && $4 ~ /^worker-message:/ { found=1; exit } END { exit !found }' "$view"; then
    fm_wake_pin_worker_offers_locked /dev/null || true
    return 0
  fi
  fm_wake_pin_worker_offers_locked "$view" && return 0
  # Read by the fallback drain after this shared helper returns.
  # shellcheck disable=SC2034
  FM_WAKE_WORKERS_WITHHELD=1
  echo 'wake delivery: worker notices held because offer protection is unavailable' >&2
  if [ "$mode" = native ] && { [ -e "$marker" ] || [ -L "$marker" ]; }; then
    # A previously pinned offer can carry authenticated partial progress. Keep
    # it eligible without rewriting the ledger; if the ledger cannot be read,
    # fail the snapshot rather than erase that progress in an adapter.
    [ -f "$marker" ] && [ -r "$marker" ] && [ ! -L "$marker" ] || return 1
    LC_ALL=C awk -F '\t' -v pins="$marker" '
      BEGIN { while ((rc = (getline line < pins)) > 0) pinned[line]=1; if (rc < 0) exit 1 }
      !($3 == "check" && $4 ~ /^worker-message:/) || (($1 "-" $2) in pinned)
    ' "$view" > "$scratch" || return 1
    cat "$scratch" > "$view"
    return $?
  fi
  LC_ALL=C awk -F '\t' '!($3 == "check" && $4 ~ /^worker-message:/)' "$view" > "$scratch" || return 1
  # The fallback drain needs the original rows to retain earlier claims.
  [ "$mode" != fallback-swap ] || return 0
  cat "$scratch" > "$view"
}

# Native adapter API. Manifest records contain sequence, row_sha256,
# and body. Transport the UTF-8 body verbatim and retain the attempted entries
# in the adapter's own session/generation record. Selection grants no receipt.
fm_wake_delivery_snapshot() (  # <actor> [<quota mode>] > manifest.jsonl
  local scratch locked=0 quota=${2:-}
  scratch=$(mktemp -d "${TMPDIR:-/tmp}/fm-wake-delivery-view.XXXXXX") || exit 1
  trap 'rm -rf -- "$scratch"; if [ "$locked" = 1 ]; then fm_lock_release "$FM_WAKE_QUEUE_LOCK"; fi' EXIT
  fm_lock_acquire_wait_bounded "$FM_WAKE_QUEUE_LOCK" "${FM_STATUS_PRESENTATION_LOCK_TIMEOUT:-10}" || exit "$?"
  locked=1
  fm_wake_clean_worker_offer_scratch_locked || true
  : > "$scratch/states" || true
  # A caller can further narrow this snapshot using its verified harness.
  if [ "$quota" != notice ]; then
    fm_wake_quota_mode "$1"
    quota=$FM_WAKE_QUOTA_MODE
  fi
  _fm_wake_delivery_rows_locked "$1" view "$scratch/states" "$quota" > "$scratch/eligible" || exit 1
  [ "$1" != main ] || _fm_wake_purge_retired_locked "$scratch/states" || true
  fm_wake_clock_locked "$scratch/states" /dev/null || true
  fm_wake_pin_or_filter_worker_offers_locked "$scratch/eligible" "$scratch/filtered" native || exit 1
  [ ! -e "$FM_WAKE_QUEUE" ] || cat "$FM_WAKE_QUEUE" > "$scratch/queue" || exit 1
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  locked=0
  set -o pipefail
  _fm_wake_delivery_context "$scratch/eligible" |
    python3 "$FM_WAKE_LIB_DIR/fm-wake-scope.py" delivery-snapshot "$FM_WAKE_QUEUE" "$1" "$scratch/queue"
)

# Only the native adapter calls this after authenticating complete receipt.
# Its verifier is a shell function run with the same actor and manifest paths
# under the queue lock. The caller must hold its generation stable and certify
# the recipient, origin and whole received bodies. A digest alone is no receipt.
# The adapter supplies the time and proof of complete presentation. Receipt
# verification and queue retirement have their own time. Codex can prove the
# presentation while the turn is still running, using the same locked identity
# check in observe mode.
fm_wake_delivery_retire() (  # <actor> <attempt> <confirmed> <verifier> [<presented-at> <proof> [observe]]
  local actor=$1 attempt=$2 confirmed=$3 verifier=$4 presented_epoch=${5:-} proof=${6:-} mode=${7:-}
  local scratch locked=0 checked=0 presentations acknowledged acks
  local marker="$STATE/.watcher-down" marker_token='' marker_rc=0
  declare -F "$verifier" >/dev/null || exit 2
  scratch=$(mktemp -d "$STATE/.wake-delivery-commit.XXXXXX") || exit 1
  trap 'rm -rf -- "$scratch"; if [ "$locked" = 1 ]; then fm_lock_release "$FM_WAKE_QUEUE_LOCK"; fi' EXIT
  while :; do
    fm_lock_acquire_wait_bounded "$FM_WAKE_QUEUE_LOCK" "${FM_STATUS_PRESENTATION_LOCK_TIMEOUT:-10}" || exit "$?"
    locked=1
    "$verifier" "$actor" "$attempt" "$confirmed" || exit 1
    [ "$mode" = observe ] || _fm_wake_delivery_bind_relay "$actor" || exit 1
    _fm_wake_delivery_rows_locked "$actor" ack > "$scratch/eligible" || exit 1
    python3 "$FM_WAKE_LIB_DIR/fm-wake-scope.py" delivery-retire "$FM_WAKE_QUEUE" "$actor" "$scratch/eligible" \
      "$attempt" "$confirmed" "$scratch/remaining" "$scratch/retired" "$scratch/offered" || exit 1
    [ -s "$scratch/retired" ] || exit 0
    if [ -n "$presented_epoch" ] && [ -n "$proof" ]; then
      presentations=$(fm_wake_clock_locked /dev/null "$scratch/retired" "$presented_epoch") || presentations=''
      fm_wake_emit_presentations "$actor" "$presentations" "$presented_epoch" "$proof"
    fi
    [ "$mode" != observe ] || exit 0
    [ "$checked" = 0 ] || break
    awk -F '\t' '$3 == "check" && $4 ~ /^inactive-(outcome|reconcile):/ { print $4 }' \
      "$scratch/retired" > "$scratch/inactive" || exit 1
    [ -s "$scratch/inactive" ] || break
    # The inactive-outcome owner can append a new wake under the queue lock.
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    locked=0
    local key
    while IFS= read -r key; do
      case "$key" in
        inactive-outcome:*) "$FM_WAKE_LIB_DIR/fm-inactive-reconcile.sh" acknowledge "${key#*:}" || exit 1 ;;
        inactive-reconcile:*) "$FM_WAKE_LIB_DIR/fm-inactive-reconcile.sh" acknowledge-notice "${key#*:}" || exit 1 ;;
      esac
    done < "$scratch/inactive"
    checked=1
  done
  cut -f2 "$scratch/retired" > "$scratch/sequences" || exit 1
  fm_wake_commit_ack_receipts '' "$scratch/sequences" || exit 1
  chmod 0600 "$scratch/remaining" || exit 1
  if [ -n "$FM_TRANSFER_ACK_FILE" ]; then
    local removed
    fm_transfer_ack_drain "$scratch/offered" || exit 1
    removed=$(awk -F '\t' '{print $1 "-" $2}' "$scratch/retired") || exit 1
    fm_transfer_ack_stage "$removed" "$FM_WAKE_QUEUE" "$scratch/remaining" || exit 1
  fi
  if [ ! -s "$scratch/remaining" ] && fm_recovery_marker_read "$marker"; then
    marker_token=$FM_RECOVERY_MARKER_TOKEN
  fi
  _fm_atomic_replace "$scratch/remaining" "$FM_WAKE_QUEUE" || exit 1
  fm_wake_pin_worker_offers_locked /dev/null || true
  acknowledged=$(date +%s) || acknowledged=''
  acks=$(fm_wake_ack_diagnostics_locked "$acknowledged" < "$scratch/retired") || acks=''
  [ -s "$FM_WAKE_QUEUE" ] || rm -f -- "$FM_WAKE_PRESENTED_FILE" 2>/dev/null || true
  [ -z "$FM_TRANSFER_ACK_FILE" ] || fm_transfer_ack_recover "$FM_WAKE_QUEUE" || exit 1
  if [ -n "$marker_token" ]; then
    fm_recovery_marker_ack "$marker" "${marker_token##*:}" || marker_rc=$?
    [ "$marker_rc" -eq 0 ] || [ "$marker_rc" -eq 3 ] || exit 1
  fi
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  locked=0
  fm_wake_emit_acknowledgements "$actor" "$acks" "$acknowledged"
)

fm_wake_ack_diagnostics_locked() { # <epoch> < removed-queue-rows
  [ "${FM_DIAGNOSTICS:-1}" != 0 ] && [ -n "$1" ] || return 0
  [ ! -L "$FM_WAKE_PRESENTED_FILE" ] || return 1
  awk -F '\t' -v old="$FM_WAKE_PRESENTED_FILE" -v now="$1" '
    BEGIN { while ((getline line < old) > 0) { split(line, a, " "); first[a[1]]=a[2] } }
    $1 ~ /^[0-9]+$/ && $1 <= now {
      id=$1 "-" $2
      print id, $3, now - $1, (first[id] > 0 && first[id] <= now ? now - first[id] : "")
    }
  '
}

fm_wake_emit_acknowledgements() { # <actor> <diagnostic rows> <epoch>
  local home row kind age after_present
  [ -n "$2" ] && home=$(fm_wake_diag_home) || return 0
  # shellcheck source=/dev/null # The home lookup runs in a subshell.
  . "$FM_WAKE_LIB_DIR/fm-diag.sh"
  while read -r row kind age after_present; do
    fm_diag_emit wake.ack home="$home" actor="$1" row="$row" kind="$kind" age_s="$age" \
      after_present_s="$after_present" acknowledged_at="$3"
  done <<< "$2"
}

_fm_wake_delivery_bind_relay() {  # <actor>, under the queue lock
  local actor=$1 owner
  FM_TRANSFER_ACK_FILE=''
  [ "$actor" = main ] && compgen -G "$STATE/.lock-retired.*" >/dev/null || return 0
  _fm_wake_require_session_lock
  IFS= read -r owner < "$STATE/.lock" || return 1
  # shellcheck source=/dev/null # Separate lint root shared with the manual drain.
  . "$FM_WAKE_LIB_DIR/fm-lock-transfer-ack-lib.sh"
  if ! fm_transfer_ack_record "$STATE" "$owner"; then
    FM_TRANSFER_ACK_FILE=''
    return 0
  fi
  fm_transfer_ack_recover "$FM_WAKE_QUEUE" && fm_transfer_ack_settle "$FM_WAKE_QUEUE"
}

# How many queued rows <actor> can act on right now - exactly the rows a drain
# by that actor would present or retire, and therefore the only rows worth
# telling that actor to drain. Main owns every structurally valid row a live
# branch grant does not reserve, plus every structurally invalid row. The branch
# owns exactly the rows its live grant names. Read without the queue lock: a
# torn read can only mis-count one poll, and the drain re-derives the set under
# the lock before it presents or mutates anything. A handled remote reply is
# retired at the next drain without requesting a drain of its own.
fm_wake_actor_pending_count() {  # <actor> [<rows-file> <owner-file> [<already-claimed-file>]]
  _fm_wake_actor_pending count "$@"
}

# Boolean view for the guard. The drain still counts and revalidates under its lock.
fm_wake_actor_pending_presence() {  # Same arguments as count; prints 0 or 1.
  _fm_wake_actor_pending presence "$@"
}

# A native Stop delivers main's due rows itself instead of first waiting on a
# watcher close. An announced downtime episode is not offered again until a
# new append (docs/watcher-continuity.md "Announcement"), so a lost
# announcement left due rows waiting for an unrelated append (12 Dec: 17 min).
# The open episode is the same precondition a Stop rewake commit requires.
fm_wake_stop_delivery_due() {
  [ "$(fm_wake_actor_pending_presence main)" = 1 ] &&
    fm_recovery_marker_snapshot "$STATE/.watcher-down" || return 1
  case "$FM_RECOVERY_MARKER_TOKEN" in pending:downtime:*|announced:downtime:*) return 0 ;; esac
  return 1
}

fm_wake_main_pending_reminder() {  # <already-claimed-file>; prints 0 or 1.
  _fm_wake_actor_pending reminder main '' '' "$1"
}

# The same answer into <out-var>, in the caller's shell, so a caller tracing
# the read (_FM_WAKE_TRACE=1) keeps the FM_WAKE_TRACE_* values it sets.
fm_wake_main_pending_reminder_to() {  # <out-var> <already-claimed-file>
  local _fm_wake_pending_out=$1
  _fm_wake_actor_pending reminder main '' '' "$2"
}

_fm_wake_pending_answer() {  # <count>: print it, or store it for the _to form
  if [ -n "${_fm_wake_pending_out:-}" ]; then
    printf -v "$_fm_wake_pending_out" '%s' "$1"
  else
    printf '%s\n' "$1"
  fi
}

# Optional tracing of the wake reminder classification.
# It records counts, microsecond times and a code-defined row class, never a
# key, payload or task name. Unknown kinds and private key prefixes map to
# fixed fallback categories.
# shellcheck disable=SC2034 # Wake trace fields are read by the tracing caller.
_fm_wake_trace_reset() {
  FM_WAKE_TRACE_SNAPSHOT='' FM_WAKE_TRACE_QBYTES='' FM_WAKE_TRACE_GRANT=0
  FM_WAKE_TRACE_FILTER_US='' FM_WAKE_TRACE_CLASS_US='' FM_WAKE_TRACE_REVAL_US=''
  FM_WAKE_TRACE_VISITED=0 FM_WAKE_TRACE_HELD=0 FM_WAKE_TRACE_SLOW_US=0 FM_WAKE_TRACE_SLOW_KIND=''
  _fm_wake_trace_at=${EPOCHREALTIME//[.,]/}
}

_fm_wake_trace_lap() {  # <out-var>: microseconds since the last lap
  local now=${EPOCHREALTIME//[.,]/}
  printf -v "$1" '%s' "$((now - _fm_wake_trace_at))"
  _fm_wake_trace_at=$now
}

# shellcheck disable=SC2034 # Wake trace fields are read by the tracing caller.
_fm_wake_trace_row() {  # <kind> <key> <held 0|1> <start-us>
  local now=${EPOCHREALTIME//[.,]/}
  FM_WAKE_TRACE_VISITED=$((FM_WAKE_TRACE_VISITED + 1))
  FM_WAKE_TRACE_HELD=$((FM_WAKE_TRACE_HELD + $3))
  [ "$((now - $4))" -gt "$FM_WAKE_TRACE_SLOW_US" ] || return 0
  FM_WAKE_TRACE_SLOW_US=$((now - $4))
  case "$1" in
    check)
      case "$2" in
        obligation:*) FM_WAKE_TRACE_SLOW_KIND=obligation ;;
        procevent:remote-reply-*) FM_WAKE_TRACE_SLOW_KIND=procevent-remote-reply ;;
        future-hold-*) FM_WAKE_TRACE_SLOW_KIND=future-hold ;;
        *) FM_WAKE_TRACE_SLOW_KIND=check ;;
      esac ;;
    signal) FM_WAKE_TRACE_SLOW_KIND=signal ;;
    stale) FM_WAKE_TRACE_SLOW_KIND=stale ;;
    heartbeat) FM_WAKE_TRACE_SLOW_KIND=heartbeat ;;
    *) FM_WAKE_TRACE_SLOW_KIND=other ;;
  esac
}

# Read a bounded text snapshot with builtins. EOF is the successful read.
# A NUL, the size bound, or a failed open leaves the general checksum path in use.
_fm_wake_queue_text_snapshot() {  # <out-var>
  local LC_ALL=C queue_text='' rc=0
  { IFS= read -r -d '' -n 65537 queue_text || rc=$?; } 2>/dev/null < "$FM_WAKE_QUEUE" || return 1
  [ "$rc" -eq 1 ] || return 1
  printf -v "$1" '%s' "$queue_text"
}

_fm_wake_filter_pending_rows() {  # <actor> <live-grant-file> <claimed-file>, queue on stdin
  # Filter reservations in one pass. A marker keeps each malformed row in
  # main's count, including blank rows the shell would otherwise discard.
  FM_GRANT_ROWS=$2 FM_CLAIMED_ROWS=$3 awk -F '\t' -v actor="$1" '
    BEGIN {
      grant = ENVIRON["FM_GRANT_ROWS"]; claimed = ENVIRON["FM_CLAIMED_ROWS"]
      if (grant != "") while ((getline seq < grant) > 0) reserved[seq] = 1
      if (claimed != "") while ((getline seq < claimed) > 0) seen[seq] = 1
    }
    NF < 5 || $2 !~ /^[0-9]+$/ { if (actor != "branch") print "!"; next }
    !($2 in seen) && (($2 in reserved) == (actor == "branch")) { print }
  '
}

_fm_wake_actor_pending() {
  local fm_wake_idle_samples='' fm_wake_idle_deadline=''
  local mode=$1
  shift
  local actor=${1:-main} rows=${2:-$STATE/.branch-eligible-rows} claimed=${4:-}
  local owner=${3:-$STATE/.branch-eligible-owner} grant='' initial_queue current_queue candidates snapshot=0
  local epoch seq kind key payload count=0 fm_task_notice_paused_seen=' ' fm_notice_scope='' fm_notice_budget_scope=''
  local trace=${_FM_WAKE_TRACE:-} row_start=''
  local FM_WAKE_QUOTA_MODE
  [ -z "$trace" ] || _fm_wake_trace_reset
  [ -f "$FM_WAKE_QUEUE" ] || { _fm_wake_pending_answer 0; return 0; }
  fm_wake_quota_mode "$actor"
  if fm_wake_branch_grant_live "$rows" "$owner"; then
    grant=$rows
    # shellcheck disable=SC2034 # Wake trace fields are read by the tracing caller.
    [ -z "$trace" ] || FM_WAKE_TRACE_GRANT=1
  elif [ "$actor" = branch ]; then
    _fm_wake_pending_answer 0
    return 0
  fi
  if [ "$mode" = reminder ] && _fm_wake_queue_text_snapshot initial_queue; then
    snapshot=1
  else
    initial_queue=$(cksum 2>/dev/null < "$FM_WAKE_QUEUE") || initial_queue=''
  fi
  # shellcheck disable=SC2034 # Wake trace fields are read by the tracing caller.
  if [ -n "$trace" ]; then
    FM_WAKE_TRACE_SNAPSHOT=$snapshot
    [ "$snapshot" -eq 0 ] || FM_WAKE_TRACE_QBYTES=${#initial_queue}
  fi
  if ! candidates=$(
    if [ "$snapshot" -eq 1 ]; then
      [ -n "$initial_queue" ] || exit 0
      _fm_wake_filter_pending_rows "$actor" "$grant" "$claimed" <<< "${initial_queue%$'\n'}"
    else
      _fm_wake_filter_pending_rows "$actor" "$grant" "$claimed" < "$FM_WAKE_QUEUE"
    fi
  ); then
    # An unreadable queue is still an outstanding duty.
    _fm_wake_pending_answer 1
    return 0
  fi
  [ -z "$trace" ] || _fm_wake_trace_lap FM_WAKE_TRACE_FILTER_US
  while IFS=$'\t' read -r epoch seq kind key payload; do
    [ -n "$epoch" ] || continue
    fm_wake_quota_row_allowed "$FM_WAKE_QUOTA_MODE" "$kind" "$key" || continue
    if [ -n "$seq" ]; then
      [ -z "$trace" ] || row_start=${EPOCHREALTIME//[.,]/}
      if ! fm_wake_notice_presentable "$kind" "$key" "$payload" '' "$epoch" "$seq" ||
        { [ "$mode" != count ] && [ "$FM_WAKE_ROW_STATE" = companion ]; }; then
        [ -z "$trace" ] || _fm_wake_trace_row "$kind" "$key" 1 "$row_start"
        continue
      fi
      [ -z "$trace" ] || _fm_wake_trace_row "$kind" "$key" 0 "$row_start"
    fi
    count=$((count + 1))
    [ "$mode" = count ] || break
  done <<< "$candidates"
  [ -z "$trace" ] || _fm_wake_trace_lap FM_WAKE_TRACE_CLASS_US
  # A concurrent rewrite may have removed the eligible witness. The next
  # poll re-reads it, while the drain always revalidates under the lock.
  if [ "$count" -ne 0 ] && [ -n "$initial_queue" ] && [ -r "$FM_WAKE_QUEUE" ]; then
    if [ "$snapshot" -eq 1 ]; then
      _fm_wake_queue_text_snapshot current_queue || current_queue=''
    else
      current_queue=$(cksum 2>/dev/null < "$FM_WAKE_QUEUE") || current_queue=''
    fi
    [ "$current_queue" = "$initial_queue" ] || count=0
  fi
  [ -z "$trace" ] || _fm_wake_trace_lap FM_WAKE_TRACE_REVAL_US
  _fm_wake_pending_answer "$count"
}

# Print which of the given sequence numbers are still queued, one per line.
# Read without the queue lock, like the count above, so it answers for a
# caller that asks only after the actor that could consume those rows is done.
# Fails when the queue exists but cannot be read.
fm_wake_rows_queued() {  # <seq>...
  [ -f "$FM_WAKE_QUEUE" ] || return 0
  awk -F '\t' -v seqs="$*" '
    BEGIN { n = split(seqs, list, " "); for (i = 1; i <= n; i++) want[list[i]] = 1 }
    NF >= 5 && $2 ~ /^[0-9]+$/ && ($2 in want) { print $2 }
  ' "$FM_WAKE_QUEUE"
}

# --- signal announcement signatures -----------------------------------------
#
# The watcher's per-file signal scan (bin/fm-watch.sh scan_signals) detects a
# status or turn-ended change by comparing a file signature against a persisted
# state/.seen-* marker.
# fm-classify-lib.sh's header owns the status marker contract, including its
# independent reported signature and classified position.
# These helpers own wake-facing marker routing, the turn-ended signature,
# drain-time staleness checks, and guarded bookkeeping writes.

fm_wake_signal_sig() {  # <file> [out-var] -> reported-state signature
  case "$1" in
    *.status)
      _fm_wake_require_classify || return 1
      status_observed_signature "$1" '' '' "${2:-}"
      ;;
    *.turn-ended)
      # Reclassify existing turn ends once after introducing message inspection.
      local _fm_turn_signature
      if [ "$_FM_UNAME" = Darwin ]; then _fm_turn_signature=$(/usr/bin/stat -f '%z:%Fm' "$1" 2>/dev/null); else _fm_turn_signature=$(stat -c '%s:%Y' "$1" 2>/dev/null); fi || return 1
      if [ -n "${2:-}" ]; then
        printf -v "$2" '%s:message-v1' "$_fm_turn_signature"
      else
        printf '%s:message-v1\n' "$_fm_turn_signature"
      fi
      ;;
    *)
      if [ -n "${2:-}" ]; then
        local _fm_file_signature
        _fm_file_signature=$(fm_wake_signal_sig "$1") || return 1
        printf -v "$2" '%s' "$_fm_file_signature"
      elif [ "$_FM_UNAME" = Darwin ]; then
        /usr/bin/stat -f '%z:%Fm' "$1" 2>/dev/null
      else
        stat -c '%s:%Y' "$1" 2>/dev/null
      fi
      ;;
  esac
}

fm_wake_signal_seen_path() {  # <state> <file>
  local task
  fm_basename_to task "$2"
  printf '%s/.seen-%s' "$1" "${task//./_}"
}

fm_wake_signal_seen_path_to() {  # <out-var> <state> <file>: the same path, no subshell
  local fm_seen_task
  fm_basename_to fm_seen_task "$3"
  printf -v "$1" '%s/.seen-%s' "$2" "${fm_seen_task//./_}"
}

# The byte size recorded in <file>'s seen marker, or 0 when no marker exists, it
# cannot be read, or it does not hold the supported presentation-marker format.
# That size is the position the watcher has already classified, independently of
# the file signature it has already reported. A 0 means "classify the whole
# file", which surfaces events rather than losing them.
fm_wake_signal_seen_size() {  # <state> <file>
  local seen_marker sig size
  fm_wake_signal_seen_path_to seen_marker "$1" "$2"
  case "$2" in
    *.status)
      _fm_wake_require_classify || { printf '0'; return 0; }
      status_presentation_marker_offset "$seen_marker" "$2"
      ;;
    *)
      sig=$(cat "$seen_marker" 2>/dev/null) || { printf '0'; return 0; }
      case "$sig" in *:*) size=${sig%%:*} ;; *) size=0 ;; esac
      case "$size" in ''|*[!0-9]*) printf '0' ;; *) printf '%s' "$size" ;; esac
      ;;
  esac
}

# 0 when <file>'s current signature matches its recorded reported state.
# For a status file this means the current state was already reported, not that
# every byte was successfully classified; the separate classified position owns
# that fact.
# A missing marker or unreadable signature is not a match, so uncertainty reads
# as an unreported state.
# This predicate never consults the owned-append ledger, which is what makes it
# the safe gate for a captain-facing surface: a line must never be withheld from
# presentation merely because this home is the writer that appended it.
fm_wake_signal_reported_current() {  # <state> <file> [<its signature, already read>]
  local sig=${3:-} seen_marker
  [ -n "$sig" ] || fm_wake_signal_sig "$2" sig || return 1
  [ -n "$sig" ] || return 1
  fm_wake_signal_seen_path_to seen_marker "$1" "$2"
  case "$2" in
    *.status)
      _fm_wake_require_classify || return 1
      status_presentation_marker_reported_matches "$seen_marker" "$sig"
      ;;
    *) [ "$(cat "$seen_marker" 2>/dev/null)" = "$sig" ] ;;
  esac
}

# 0 when the state was already reported, or when the file is a readable regular
# file that grew past the watcher's classified offset and every grown byte is in
# this home's owned-append ledger. Owned-only growth past the classified offset
# is this home's own bookkeeping and is not a new signal, so separate
# --resolve-key answers do not each force a wake. Any other signature change
# without owned growth is not a match, so uncertainty still reads as unreported.
# This is the wake-scan predicate and answers only "should this wake the home?".
# Presentation asks the different question and uses
# fm_wake_signal_reported_current.
fm_wake_signal_seen_current() {  # <state> <file> [<its signature, already read>]
  local classified size
  fm_wake_signal_reported_current "$1" "$2" "${3:-}" && return 0
  case "$2" in *.status) ;; *) return 1 ;; esac
  _fm_wake_require_classify || return 1
  classified=$(fm_wake_signal_seen_size "$1" "$2")
  size=$(_fm_status_file_size "$2") || return 1
  size=${size//[[:space:]]/}
  case "$classified:$size" in *[!0-9:]*) return 1 ;; esac
  [ "$classified" -lt "$size" ] && [ -f "$2" ] && [ -r "$2" ] && [ ! -L "$2" ] || return 1
  status_home_appends_covers "$2" "$classified" "$size"
}

fm_wake_status_reported_commit() {  # <state> <status-file> <reported-signature>
  _fm_wake_require_classify || return 1
  status_presentation_marker_report "$(fm_wake_signal_seen_path "$1" "$2")" "$3"
}

fm_wake_status_seen_commit() {  # <state> <status-file> <captured-end> <captured-identity>
  _fm_wake_require_classify || return 1
  status_presentation_marker_commit "$(fm_wake_signal_seen_path "$1" "$2")" "$2" "$3" "$4"
}

# Mark the current complete status snapshot as both reported and classified.
# This is the public setup primitive for consumers that adopt an existing log.
fm_wake_status_mark_current() {  # <state> <status-file>
  local size ident
  _fm_wake_require_classify || return 1
  size=$(_fm_status_file_size "$2") || return 1
  ident=$(_fm_open_decisions_file_ident "$2") || return 1
  fm_wake_status_seen_commit "$1" "$2" "$size" "$ident"
}

# Guarded self-announced status append - the one dedup primitive for the status
# lines THIS home's own machinery writes as bookkeeping it has already presented
# in the very turn or tick that writes them (answerer-closes resolved lines, a
# pending-reply escalation close, captain-held transfers). Such a close must
# not wake the session that wrote it, so this appends one command's lines
# together, records the exact appended byte range in the home-owned append
# ledger (bin/fm-classify-lib.sh), and then advances the watcher's seen marker
# across the appended bytes and no byte this home has not already read. The
# advance is provenance-gated and fails toward waking:
#   - the marker advances only when this home already read every pre-append
#     byte, the post-append size equals that size plus exactly the appended
#     bytes (no foreign write interleaved), AND the watcher's own span
#     classifier finds no actionable event from its classified offset through
#     the post-append end (classifying after the append keeps the just-closed
#     decisions from counting as live);
#   - "already read" means the watcher's classified seen offset equals the
#     pre-append size, or the OPEN DECISIONS fold cursor does and every
#     non-blank line the watcher has not classified yet is a keyed
#     needs-decision or blocked line, which OPEN DECISIONS listed as open. The
#     fold reads bytes it never prints, so a worker's `failed:`, `paused:`,
#     `working:`, `resolved` or verb-less line there must still wake, and so
#     must a captain-held line, which raises the watcher's needs-decision
#     side-band;
#   - on ANY other condition - a missing file, pending foreign bytes, an
#     interleaved writer, an unreadable size or identity - the lines are still
#     appended and the owned range is still recorded when growth is proven, but
#     the marker is left alone, so the watcher surfaces the file normally.
# Later signal scans treat owned ranges as already owned even when the watcher
# has not caught up, so separate --resolve-key answers do not each force a
# captain-facing wake. A later, different line from any other writer grows the
# size past the owned ranges and wakes as before: task identity alone can never
# suppress new content.
# Each line is stamped with its emission time on the way in (status_stamp_line,
# bin/fm-classify-lib.sh), so the appended bytes are the stamped ones, not the
# caller's: a caller that caps a line first must reserve status_stamp_width,
# and one that suppresses a repeat must ask status_event_recorded rather than
# compare exact bytes.
# Returns 0 appended and self-announced, 1 appended but left for the watcher
# (the safe direction), 2 the append itself failed.
fm_wake_status_append_self_announced() {  # <state> <status-file> <line>...
  local state=$1 file=$2 line appended=0 pre_size='' pre_ident='' post_size post_ident
  local classified folded lag span_rc=0
  local LC_ALL=C stamped=()
  shift 2
  _fm_wake_require_classify || return 1
  for line in "$@"; do
    stamped+=("$(status_stamp_line "$line")")
  done
  if [ -e "$file" ]; then
    pre_size=$(_fm_status_file_size "$file") || pre_size=''
    pre_ident=$(_fm_open_decisions_file_ident "$file") || pre_ident=''
  fi
  printf '%s\n' "${stamped[@]}" >> "$file" || return 2
  if [ -e "${FM_CONFIG_OVERRIDE:-${state%/*}/config}/fleet-ledger" ]; then
    bash "${BASH_SOURCE[0]%/*}/fm-fleet-ledger.sh" appended \
      "${FM_CONFIG_OVERRIDE:-${state%/*}/config}" "$file" || return 1
  fi
  case "$pre_size" in ''|*[!0-9]*) return 1 ;; esac
  post_size=$(_fm_status_file_size "$file") || return 1
  post_ident=$(_fm_open_decisions_file_ident "$file") || return 1
  case "$post_size" in ''|*[!0-9]*) return 1 ;; esac
  [ -n "$pre_ident" ] && [ "$post_ident" = "$pre_ident" ] || return 1
  for line in "${stamped[@]}"; do appended=$((appended + ${#line} + 1)); done
  [ "$post_size" -eq $((pre_size + appended)) ] || return 1
  status_home_appends_record "$file" "$pre_size" "$post_size" || return 1
  classified=$(fm_wake_signal_seen_size "$state" "$file")
  if [ "$classified" != "$pre_size" ]; then
    folded=$(status_open_decisions_cursor_offset "$file") || folded=0
    [ "$folded" = "$pre_size" ] && [ "$classified" -lt "$pre_size" ] || return 1
    lag=$(_fm_status_read_span "$file" "$classified" "$((pre_size - classified))") || return 1
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in *[![:space:]]*) ;; *) continue ;; esac
      case "$(status_line_verb "$line")" in
        needs-decision|blocked) ;;
        *) return 1 ;;
      esac
      _fm_key_before_colon "$line" || _fm_key_at_note_head "$line" >/dev/null || return 1
      _fm_decision_key "$line" >/dev/null || return 1
    done <<EOF
$lag
EOF
  fi
  status_span_first_actionable_record "$file" "$classified" >/dev/null || span_rc=$?
  [ "$span_rc" -eq 1 ] || return 1
  fm_wake_status_seen_commit "$state" "$file" "$post_size" "$post_ident" || return 1
  return 0
}

# Map one structurally valid signal key to its home-local status filename.
# Queue payload text is intentionally ignored: it is display data, not a path
# authority. The caller still verifies the resulting regular file immediately
# before its bounded read.
FM_WAKE_STATUS_KEY=
FM_WAKE_STATUS_HISTORICAL=false
fm_wake_status_key_map() {  # <queue-key>
  local key=$1 id
  FM_WAKE_STATUS_KEY=
  FM_WAKE_STATUS_HISTORICAL=false
  case "$key" in
    *.status)
      id=${key%.status}
      ;;
    *.turn-ended)
      id=${key%.turn-ended}
      FM_WAKE_STATUS_HISTORICAL=true
      ;;
    *)
      return 1
      ;;
  esac
  case "$id" in
    ''|.*|*[!A-Za-z0-9._-]*) return 1 ;;
  esac
  [ "${#id}" -le 64 ] || return 1
  FM_WAKE_STATUS_KEY="$id.status"
}

fm_wake_annotation_manifest() {  # <deduped-raw-rows>
  local rows=$1 epoch seq kind key payload
  while IFS=$'\t' read -r epoch seq kind key payload; do
    [ "$kind" = signal ] || continue
    fm_wake_status_key_map "$key" || continue
    if [ "$FM_WAKE_STATUS_HISTORICAL" = true ]; then
      printf '%s\thistorical\n' "$FM_WAKE_STATUS_KEY"
    else
      printf '%s\tdirect\n' "$FM_WAKE_STATUS_KEY"
    fi
  done <<EOF
$rows
EOF
}

FM_WAKE_EVENT_LINE=
FM_WAKE_UNREAD_LINES=
fm_wake_status_preview() {  # <validated status path>, supplemental context only
  local offset presented
  offset=$(fm_wake_signal_seen_size "$STATE" "$1") || return 1
  if [ "$offset" = 0 ] && [ -f "$STATE/.status-presentation-cursor" ]; then
    if presented=$(fm_wake_status_cursor_offset "$1"); then offset=$presented; fi
  fi
  python3 -B "$FM_WAKE_LIB_DIR/fm-wake-scope.py" status-preview "$1" "$offset"
}

fm_wake_status_cursor_offset() {  # <validated-status-path> -> already-presented byte offset
  local path=$1 offset
  command -v status_presentation_cursor_offset >/dev/null 2>&1 || return 1
  offset=$(status_presentation_cursor_offset "$path" 2>/dev/null) || return 1
  case "$offset" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' "$offset"
}

# O_NOFOLLOW read of every still-unread status byte. min-offset is the
# already-presented cursor from classify-lib. Lines whose bytes begin before
# that offset are not replayed. Prints nothing and returns 1 when no unread
# non-blank line exists.
fm_wake_unread_events() {  # <validated-status-path> <unused-tail-byte-cap> <min-offset> [<end-offset>]
  local path=$1 min_offset=$3 end_offset=${4:-} result size chunk chunk_start
  local LC_ALL=C
  FM_WAKE_EVENT_LINE=
  FM_WAKE_UNREAD_LINES=
  case "$min_offset" in ''|*[!0-9]*) min_offset=0 ;; esac
  result=$(perl -MFcntl=:DEFAULT -e '
    my ($path, $start, $end) = @ARGV;
    sysopen(my $file, $path, O_RDONLY | O_NOFOLLOW) or exit 1;
    my @stat = stat $file or exit 1;
    exit 1 unless -f _;
    my $size = $stat[7];
    exit 1 unless $size =~ /\A\d+\z/ && $start =~ /\A\d+\z/ && $start <= $size;
    $end = $size unless length $end;
    exit 1 unless $end =~ /\A\d+\z/ && $start <= $end && $end <= $size;
    seek($file, $start, 0) or exit 1;
    printf "%s\t", $end or exit 1;
    my $remaining = $end - $start;
    while ($remaining > 0) {
      my $read = read($file, my $buffer, $remaining);
      exit 1 unless defined $read;
      last unless $read;
      print $buffer or exit 1;
      $remaining -= $read;
    }
  ' "$path" "$min_offset" "$end_offset" 2>/dev/null) || return 1
  size=${result%%$'\t'*}
  chunk=${result#*$'\t'}
  case "$size" in ''|*[!0-9]*) return 1 ;; esac
  [ -n "$chunk" ] || return 1
  [ "$min_offset" -lt "$size" ] || return 1
  chunk_start=$min_offset
  FM_WAKE_UNREAD_LINES=$(printf '%s' "$chunk" | LC_ALL=C awk -v start="$chunk_start" -v min="$min_offset" '
    BEGIN { pos = start + 0 }
    {
      line_start = pos
      pos += length($0) + 1
      if ($0 ~ /[^[:space:]]/ && line_start >= min) print $0
    }
  ') || return 1
  [ -n "$FM_WAKE_UNREAD_LINES" ] || return 1
  FM_WAKE_EVENT_LINE=$(printf '%s\n' "$FM_WAKE_UNREAD_LINES" | tail -1)
  FM_WAKE_EVENT_LINE=$(printf '%s' "$FM_WAKE_EVENT_LINE" | LC_ALL=C tr '\t\r' '  ')
}

fm_wake_latest_event() {  # <validated-status-path> <tail-byte-cap>
  fm_wake_unread_events "$1" "$2" 0
}

# Print supplemental drain-time context only after the caller has committed the
# raw queue consumption and released the append lock.
fm_wake_print_annotations() {  # <deduped-raw-rows> [<presentation-snapshot>]
  local rows=$1 snapshot=${2:-} manifest status_key mode path prefix line task endpoint
  local snapshot_task snapshot_endpoint _snapshot_ident offset last_event event_line
  local LC_ALL=C

  manifest=$(fm_wake_annotation_manifest "$rows" | awk -F '\t' '
    {
      key = $1
      if (!(key in seen)) {
        order[++count] = key
        seen[key] = 1
        mode[key] = $2
      } else if ($2 == "direct") {
        mode[key] = "direct"
      }
    }
    END {
      for (i = 1; i <= count; i++) print order[i] "\t" mode[order[i]]
    }
  ') || return 0

  # Test-only latency seam for proving that queue appends remain independent of
  # a slow best-effort annotation phase.
  case "${FM_WAKE_ENRICH_TEST_DELAY:-0}" in
    0) ;;
    ''|*[!0-9]*) ;;
    *) sleep "$FM_WAKE_ENRICH_TEST_DELAY" ;;
  esac

  while IFS=$'\t' read -r status_key mode; do
    [ -n "$status_key" ] || continue
    path="$STATE/$status_key"
    # A turn-ended-only (historical) row's annotation would show unread status
    # lines even when those bytes are fully covered by the seen marker - already
    # surfaced to firstmate or deliberately absorbed by the signal triage.
    # Presenting such an already-announced line again makes a bare turn-end look
    # like fresh progress, so skip the annotation when the status file's
    # signature still matches its marker (a proven replay). Any uncertainty -
    # missing marker, unreadable signature - keeps the annotation with its
    # existing historical caveat. A direct status row is annotated for every
    # still-unread line since the last drain presentation; already-presented
    # bytes are not replayed.
    if [ "$mode" = historical ] && fm_wake_signal_reported_current "$STATE" "$path"; then
      continue
    fi
    offset=$(fm_wake_status_cursor_offset "$path") || return 1
    # A cold drain cursor must not turn a classified log into fresh context.
    # The independent unread and decision folds still own their receipts.
    if [ "$offset" = 0 ]; then offset=$(fm_wake_signal_seen_size "$STATE" "$path") || return 1; fi
    endpoint=
    if [ -n "$snapshot" ]; then
      task=${status_key%.status}
      while IFS=$'\t' read -r snapshot_task snapshot_endpoint _snapshot_ident; do
        if [ "$snapshot_task" = "$task" ]; then endpoint=$snapshot_endpoint; break; fi
      done <<EOF
$snapshot
EOF
      [ -n "$endpoint" ] || continue
    fi
    if [ -n "$endpoint" ] && [ "$offset" -ge "$endpoint" ]; then continue; fi
    if ! fm_wake_unread_events "$path" 0 "$offset" "$endpoint"; then
      # Annotation enrichment is supplemental to the already-printed durable
      # wake rows. A file that disappears, rotates, or becomes unreadable after
      # the snapshot must not suppress annotations for other status files; the
      # presentation commit will reject a changed snapshot identity.
      continue
    fi
    last_event=$FM_WAKE_EVENT_LINE
    while IFS= read -r event_line || [ -n "$event_line" ]; do
      [ -n "$event_line" ] || continue
      event_line=$(printf '%s' "$event_line" | LC_ALL=C tr '\t\r' '  ')
      prefix="wake annotation: latest wake-EVENT observed at drain, not current state"
      if [ "$event_line" != "$last_event" ]; then
        prefix="wake annotation: unread wake-EVENT since last drain, not current state"
      fi
      if [ "$mode" = historical ]; then
        prefix="$prefix; historical / not necessarily the triggering event"
      fi
      line="$prefix: $status_key: $event_line"
      printf '%s\n' "$line" || return 1
    done <<EOF
$FM_WAKE_UNREAD_LINES
EOF
  done <<EOF
$manifest
EOF

  return 0
}
