#!/usr/bin/env bash
# Task status delivery for fm-task-status, the watcher, and remote reply ingest.
# Publication to a consumer's inbox is independent of closing its wait.
# Callers supply FM_HOME, STATE and SCRIPT_DIR and source fm-wake-lib.
# shellcheck disable=SC2153 # STATE is defined by the sourcing command.

# shellcheck source=bin/fm-local-operation-lib.sh
. "$SCRIPT_DIR/fm-local-operation-lib.sh"
# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

_FM_DEPENDENCY_SSH_UNAVAILABLE=255
_FM_DEPENDENCY_LOCAL_FAILURE=2

fm_dependency_state() (  # <same-home dependency>: see fm_backlog_task_wait_state
  local target=$1 meta="$STATE/$1.meta" project branch base producer_verb kind
  [[ "$target" != *:* ]] || return 1  # Remote delivery is checked off the main poll.
  # shellcheck source=bin/fm-local-branch-lib.sh
  . "$SCRIPT_DIR/fm-local-branch-lib.sh"
  [ ! -L "$meta" ] || return 2
  if [ -f "$meta" ]; then
    # shellcheck source=/dev/null # fm-backend.sh is a canonical lint root.
    . "$SCRIPT_DIR/fm-backend.sh"
    kind=$(fm_meta_get "$meta" kind)
    if [ "$kind" = ship ] && [ -f "$STATE/$target.pr-poll-merge-notified" ]; then
      # shellcheck source=/dev/null # fm-pr-lib.sh is a canonical lint root.
      . "$SCRIPT_DIR/fm-pr-lib.sh"
      if fm_pr_metadata_identity_parse "$meta" &&
        fm_pr_poll_merge_already_notified "$STATE" "$target" \
          "$FM_PR_META_PROVIDER" "$FM_PR_META_HOST" "$FM_PR_META_PATH" "$FM_PR_META_NUMBER"; then
        return 0
      fi
    fi
    producer_verb=$(status_line_verb "$(status_last_phase_line "$STATE/$target.status")")
    [ "$producer_verb" != failed ] || return 3
    [ "$kind" = ship ] && [ "$producer_verb" = 'done' ] || return 1
    project=$(fm_meta_get "$meta" project)
    [ -d "$project" ] || return 2
    branch=$(fm_meta_get "$meta" branch)
    base=$(fm_meta_get "$meta" base_branch)
    # shellcheck source=bin/fm-tangle-lib.sh
    . "$SCRIPT_DIR/fm-tangle-lib.sh"
    [ -n "$base" ] || base=$(fm_default_branch "$project") || return 2
    fm_local_head_in_base "$project" "$base" "refs/heads/${branch:-fm/$target}"
    return
  fi
  # Teardown retires metadata. The backlog still distinguishes closed tasks
  # from queued or unknown IDs, including when the pause was declared later.
  # The watcher keeps these answers across its cycles (fm-watch.sh).
  if declare -F fm_watch_backlog_wait_state >/dev/null; then
    fm_watch_backlog_wait_state "$target"
    return
  fi
  # shellcheck source=/dev/null
  . "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
  # shellcheck source=/dev/null
  . "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
  fm_backlog_task_wait_state "${FM_DATA_OVERRIDE:-$FM_HOME/data}" "$target"
)

fm_dependency_cycle() {  # <waiter> <producer> -> first repeated task
  local target=$2 visited=" $1 " wait_line
  while [[ -n "$target" && "$target" != *:* ]]; do
    case "$visited" in *" $target "*) printf '%s\n' "$target"; return 0 ;; esac
    visited="$visited$target "
    wait_line=$(status_declared_wait_line "$STATE/$target.status")
    status_is_paused "$wait_line" || break
    target=$(status_wait_task_id "$wait_line") || break
  done
  return 1
}

fm_dependency_read() {  # <kind> <mate> <relative path> <max bytes>
  # Route discovery probes several candidates. Keep those probes short. An
  # actual delivery also pays the remote worker startup and admission cost.
  local kind=$1 seconds=45 rc=0 timed=0
  # Scope the diagnostic helpers to this read so the enclosing stage keeps its clock.
  # shellcheck disable=SC2034 # fm_diag_stage_begin/end resolve these dynamically.
  local FM_DIAG_OPERATION FM_DIAG_STAGE_NAME FM_DIAG_STAGE_START FM_DIAG_MS
  case "$kind" in probe) seconds=10 ;; status|metadata|document) ;; *) return 2 ;; esac
  if declare -F fm_diag_stage_begin >/dev/null && declare -F fm_diag_stage_end >/dev/null; then
    fm_diag_stage_begin dependency "$kind" && timed=1
  fi
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" fm_run_timed "$seconds" "$SCRIPT_DIR/fm-on.sh" \
    "$2" fm-remote-file.sh get "$3" "$4" </dev/null || rc=$?
  if [ "$timed" = 1 ]; then fm_diag_stage_end "$rc" || :; fi
  return "$rc"
}

fm_dependency_remote_file() {  # <mate> <relative path> [status|metadata]
  fm_dependency_read "${3:-probe}" "$1" "$2" 1048576
}

fm_dependency_has_remote_routes() {
  local reg="${FM_DATA_OVERRIDE:-$FM_HOME/data}/secondmates.md"
  [ -f "$reg" ] && [ ! -L "$reg" ] && grep -Fq ' (host:' "$reg"
}

fm_dependency_scope() (  # <dependency>: preserve a local task or find its unique remote owner
  local target=$1 rc=0 row mate found='' unclear=0
  local reg="${FM_DATA_OVERRIDE:-$FM_HOME/data}/secondmates.md"
  if [[ "$target" = *:* ]]; then
    [ "$(secondmate_registry_field "$reg" "${target%%:*}" remote)" = 1 ] || return 1
    printf '%s\n' "$target"
    return
  fi
  if [ ! -f "$STATE/$target.meta" ]; then
    fm_dependency_state "$target" || rc=$?
  fi
  if [ "$rc" -lt 2 ]; then
    printf '%s\n' "$target"
    return
  fi
  [ -f "$reg" ] && [ ! -L "$reg" ] || return 1
  while IFS= read -r row; do
    secondmate_registry_parse_line "$row" && [ "$SECONDMATE_REGISTRY_REMOTE" = 1 ] || continue
    mate=$SECONDMATE_REGISTRY_ID
    rc=0
    fm_dependency_remote_file "$mate" "state/$target.status" >/dev/null 2>&1 || rc=$?
    case "$rc" in
      0) [ -z "$found" ] || return 1; found="$mate:$target" ;;
      1) ;;
      *) unclear=1 ;;
    esac
  done < "$reg"
  [ -n "$found" ] && [ "$unclear" = 0 ] || return 1
  printf '%s\n' "$found"
)

fm_dependency_send() {  # <recipient> <message> [origin] [publication]
  local sent record line extra=''
  sent=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_SEND_IDEMPOTENT=1 FM_SEND_NO_GUARD=1 \
    FM_SEND_DEPENDENCY_ORIGIN="${3:-}" FM_SEND_DEPENDENCY_STATUS="${4:-}" \
    "$SCRIPT_DIR/fm-send.sh" "$1" "$2") || return 1
  [ -n "${3:-}" ] || return 0
  case "$2" in
    *$'\nReport: '*|*$'\nCommit: '*|*$'\ngit fetch '*) ;;
    *) return 0 ;;
  esac
  record=${sent##* }
  case "$record" in [0-9]*.msg) ;; *) return 1 ;; esac
  record="$STATE/$1.inbox/$record"
  [ -f "$record" ] || record="$STATE/$1.inbox/handled/${record##*/}"
  [ -f "$record" ] || return 1
  while IFS= read -r line; do
    case "$line" in 'Report: '*|'Commit: '*|'git fetch '*) ;; *) continue ;; esac
    grep -Fxq -- "$line" "$record" || extra="$extra
$line"
  done <<EOF
$2
EOF
  [ -n "$extra" ] || return 0
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_SEND_IDEMPOTENT=1 FM_SEND_NO_GUARD=1 \
    "$SCRIPT_DIR/fm-send.sh" "$1" "Additional information from $3:$extra" >/dev/null
}

fm_dependency_addressed() {  # <producer label> <line> [upstream-local]
  local dest message report pause dependency origin=$1 publication=$2 child mate rc=0 defer_parked=1
  dest=$(status_destination_id "$2") || return 0
  if [ -z "${3:-}" ] && [[ "$publication" =~ [[:space:]]\[from=([A-Za-z0-9_.-]+)\]$ ]]; then
    child=${BASH_REMATCH[1]}
    mate=$origin
    origin="$mate:$child"
    publication=${publication%" [from=$child]"}
    publication=${publication//"data/remote-secondmates/$mate/data/"/data/}
  fi
  message="Task $1 sent you this status:
$2"
  if [ -f "$STATE/$dest.meta" ]; then
    pause=$(status_declared_wait_line "$STATE/$dest.status")
    dependency=$(status_wait_task_id "$pause") || dependency=''
    if [ "$dependency" = "$origin" ]; then
      message="$message

Review the reply and resolve your pause if it answers the wait. If you need the result integrated, keep that condition until integration.
Wait: $pause"
    fi
    if [ -z "${mate:-}" ]; then
      for report in "${FM_DATA_OVERRIDE:-$FM_HOME/data}/$1"/report.{md,html}; do
        [ -f "$report" ] && [ ! -L "$report" ] || continue
        message="$message
Report: $report"
      done
    fi
    # A directed update should wait in the recipient's inbox when parked.
    # Keep the live path for urgent states and the completion it waits for.
    case "$(status_line_verb "$publication")" in
      blocked|failed|needs-decision) defer_parked=0 ;;
      done) [ "$dependency" != "$origin" ] || defer_parked=0 ;;
    esac
    FM_SEND_DEFER_PARKED_STATUS=$defer_parked fm_dependency_send "$dest" "$message" "$origin" "$publication" && return 0
    fm_wake_append check "dependency-delivery:$dest" "check: could not deliver addressed status to $dest. $message"
    return
  fi
  if [ "${3:-}" = upstream-local ]; then
    # shellcheck source=bin/fm-parent-channel-lib.sh
    . "$SCRIPT_DIR/fm-parent-channel-lib.sh"
    fm_parent_channel_report "$FM_HOME" "$STATE" "$2 [from=$1]" || rc=$?
    [ "$rc" != 0 ] || return 0
  fi
  fm_wake_append check "dependency-delivery:$dest" "check: $message"
}

# Find the first declaration of the current uninterrupted wait. The line
# number distinguishes reopenings even when their text and timestamps match.
fm_dependency_wait_start() { # <status-file> <producer> <current pause> [legacy request]
  local file=$1 producer=$2 pause=$3 legacy=${4:-} line number first='' matched=0
  local verb wait_target key event_key resolve legacy_re
  key=$(_fm_decision_key "$pause" "$_FM_CLASSIFY_KEYLESS_PHASE") || return 1
  resolve=${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}
  legacy_re="^[[:space:]]*(${FM_CAPTAIN_RE:-$FM_CLASSIFY_CAPTAIN_RE_DEFAULT})"
  while IFS= read -r line; do
    number=${line%%$'\t'*}
    line=${line#*$'\t'}
    _fm_status_line_is_event "$line" "$legacy_re" || continue
    status_line_verb "$line" verb
    [ "$verb" != note ] || continue
    event_key=$(_fm_decision_key "$line" "$_FM_CLASSIFY_KEYLESS_PHASE") || break
    if [ "$verb" = "$resolve" ] && [ "$event_key" != "$key" ]; then
      continue
    fi
    status_is_paused "$line" && [ "$event_key" = "$key" ] &&
      status_wait_task_id "$line" wait_target && [ "$wait_target" = "$producer" ] || break
    [ -n "$first" ] || [ "$line" = "$pause" ] || return 1
    [ "$key" != "$_FM_CLASSIFY_KEYLESS_PHASE" ] || [ "$line" = "$pause" ] || break
    first=$number
    [ "$line" != "$legacy" ] || matched=1
  done < <(awk '{ lines[NR] = $0 } END { for (i = NR; i > 0; i--) print i "\t" lines[i] }' "$file")
  [ -n "$first" ] || return 1
  printf '%s %s\n' "$first" "$matched"
}

# A request that has not succeeded, such as one to a parked producer that
# could not resume, is retried every FM_DEPENDENCY_RETRY_SECS (600) for the
# same wait, not on each watcher pass.
fm_dependency_retry_due() {  # <failure record> <wait identity> [legacy declaration]
  local at='' wait='' now retry=${FM_DEPENDENCY_RETRY_SECS:-600}
  case "$retry" in ''|*[!0-9]*) retry=600 ;; esac
  { IFS= read -r at && IFS= read -r -d '' wait; } 2>/dev/null < "$1"
  wait=${wait%$'\n'}
  [ "$wait" = "$2" ] || [ "$wait" = "${3:-}" ] || return 0
  case "$at" in ''|*[!0-9]*) return 0 ;; esac
  fm_epoch_seconds_to now
  [ $((now - at)) -ge "$retry" ] || [ "$now" -lt "$at" ]
}

fm_dependency_local_request() (  # <waiter> <producer> <pause declaration>
  local waiter=$1 producer=$2 pause=$3 file="$STATE/$1.status"
  local request="$STATE/.dependency-request-$1" previous='' previous_pause='' start identity now staged
  local old_producer old_waiter_gen old_producer_gen old_start old_extra
  local message
  local -a publication
  local lock="$request.lock"
  fm_lock_try_acquire "$lock" || return 0
  trap 'fm_lock_release "$lock"' EXIT
  [ -f "$STATE/$producer.meta" ] && ! fm_general_pause_applies "$STATE" "$producer" || return 0
  [ "$(status_declared_wait_line "$file")" = "$pause" ] || return 0
  if [ -f "$request" ]; then
    { IFS= read -r previous; IFS= read -r previous_pause; } < "$request" || true
  fi
  start=$(fm_dependency_wait_start "$file" "$producer" "$pause" "$previous") || return 0
  # The waiter's marker and the first declaration identify the requester,
  # episode, and expected result. Relaunches inherit the inbox and its ACK.
  identity="$producer ${start% *}"
  [ "$previous" != "$identity" ] || return 0
  # Pre-upgrade markers included both spawn generations; preserve their ACK.
  read -r old_producer old_waiter_gen old_producer_gen old_start old_extra <<EOF
$previous
EOF
  if [ "$old_producer" = "$producer" ] && [ "$old_start" = "${start% *}" ] &&
    [ -n "$old_waiter_gen" ] && [ -n "$old_producer_gen" ] && [ -z "$old_extra" ]; then
    return 0
  fi
  if [ "${start##* }" != 1 ]; then
    fm_dependency_retry_due "$request.failed" "$identity" "$pause" || return 0
    fm_epoch_seconds_to now
    printf '%s\n%s\n' "$now" "$identity" > "$request.failed" || return 1
    message="Task $waiter is waiting for your response. Its current status:
$pause
Wait identity: $identity"
    # A byte-identical directed receipt can belong to the previous wait.
    publication=("$waiter" "$pause")
    if [ "$previous_pause" = "$pause" ]; then
      publication=("" "")
    fi
    fm_dependency_send "$producer" "$message" "${publication[@]}" || return 1
  fi
  staged=$(mktemp "$request.XXXXXX") || return 1
  if ! { printf '%s\n%s\n' "$identity" "$pause" > "$staged" && mv -f -- "$staged" "$request"; }; then
    rm -f -- "$staged"
    return 1
  fi
  rm -f -- "$request.failed"
)

fm_dependency_local_result() {  # <waiter> <producer> <pause declaration> [failed|satisfied] [covered publication]
  local source="$STATE/$2.status" request="$STATE/.dependency-request-$1" recorded=''
  # Request delivery may wait on a busy producer or resume a parked one.
  if [ -f "$request" ] && [ "$request" -nt "$STATE/$1.status" ] &&
    [ "$request" -nt "$STATE/$1.meta" ] && [ "$request" -nt "$STATE/$2.meta" ]; then
    IFS= read -r recorded < "$request" || recorded=''
  fi
  if [ -z "${4:-}" ] && [ -f "$STATE/$2.meta" ] && [[ "$recorded" != "$2 "* ]]; then
    fm_dependency_local_request "$1" "$2" "$3" </dev/null >/dev/null 2>&1 &
  fi
  [ -f "$source" ] && [ ! -L "$source" ] || return 0
  fm_dependency_results "$1" "$2" "$3" "$source" '' "${5:-}"
}

fm_dependency_result_mode() {  # <waiter> <status line> <out-var>: live, parked, or empty
  local waiter=$1 line=$2 verb header delivery=''
  status_line_verb "$line" verb
  case "$verb" in
    done|failed) delivery=live ;;
    needs-decision|blocked) delivery=parked ;;
    *)
      header=${line%%:*}
      if { [[ "$line" = *'[to='* ]] && [ "$(status_destination_id "$line")" = "$waiter" ]; } ||
        [[ "$header" = *" [review-action="*"]"* && "$header" = *" [reviewer=$waiter]"* ]]; then
        delivery=parked
      fi
      ;;
  esac
  printf -v "$3" '%s' "$delivery"
}

fm_dependency_results() {  # <waiter> <origin> <pause> <snapshot> [remote route] [covered publication]
  local waiter=$1 origin=$2 pause=$3 source=$4 mate=${5:-} current='' n first line message report latest
  local marker="$STATE/.dependency-result-$1" prior='' offset=0 count=0 staged delivery_mode=''
  if [ -f "$marker" ]; then
    { IFS= read -r prior; IFS= read -r current; IFS= read -r offset; } < "$marker" || true
  fi
  count=$(wc -l < "$source") || return
  count=$((count + 0))
  [ "$count" -gt 0 ] || return 0
  case "$offset" in ''|*[!0-9]*) offset=0 ;; esac
  # Legacy cursors stored the exact declaration after the origin. A rewrite
  # of a wait must not jump over publications still unread in that stream.
  if [ "$origin" != "${prior%% *}" ] || [ "$count" -lt "$offset" ] ||
    { [ "$offset" -gt 0 ] && [ "$(sed -n "${offset}p" "$source")" != "$current" ]; }; then
    status_last_phase_line "$source" latest
    first=$(FM_DEPENDENCY_LATEST="$latest" awk -v count="$count" '
      NR > count { exit }
      NF { last = NR }
      $0 == ENVIRON["FM_DEPENDENCY_LATEST"] { phase = NR }
      END { print (phase ? phase : last) + 0 }' "$source") || return 1
  else
    first=$((offset + 1))
  fi
  [ "$first" -gt 0 ] && [ "$first" -le "$count" ] || return 0
  [ "$(status_declared_wait_line "$STATE/$waiter.status")" = "$pause" ] || return 0
  n=$((first - 1))
  while IFS= read -r line; do
    n=$((n + 1))
    fm_dependency_result_mode "$waiter" "$line" delivery_mode
    if [ -n "$delivery_mode" ] && [ "$line" != "${6:-}" ]; then
      [ "$(status_declared_wait_line "$STATE/$waiter.status")" = "$pause" ] || return 0
      message="Your dependency $origin published this status:
$line

Review the reply and resolve your pause if it answers the wait. If you need the result integrated, keep that condition until integration.
Wait: $pause
Publication: $n"
      if [ -n "$mate" ]; then
        message=$(fm_dependency_remote_attachments "$mate" "${origin#*:}" "$line" "$message") || return 1
      else
        for report in "${FM_DATA_OVERRIDE:-$FM_HOME/data}/$origin"/report.{md,html}; do
          [ -f "$report" ] && [ ! -L "$report" ] || continue
          message="$message
Report: $report"
        done
      fi
      [ "$(status_declared_wait_line "$STATE/$waiter.status")" = "$pause" ] || return 0
      if [ "$delivery_mode" = parked ]; then
        FM_SEND_DEFER_PARKED_STATUS=1 fm_dependency_send "$waiter" "$message" "$origin" "$line" || return 1
      else
        fm_dependency_send "$waiter" "$message" "$origin" "$line" || return 1
      fi
    fi
    staged=$(mktemp "$marker.XXXXXX") || return 1
    if ! { printf '%s\n%s\n%s\n' "$origin" "$line" "$n" > "$staged" && mv -f -- "$staged" "$marker"; }; then
      rm -f -- "$staged"
      return 1
    fi
  done < <(sed -n "${first},${count}p" "$source")
}

fm_dependency_remote_tick() (  # <waiter> <remote-mate:task> <pause> triples
  local lock="$STATE/.dependency-remote.lock" tmp waiter ref pause mate producer rc
  fm_local_operation "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}" && return 0
  fm_lock_try_acquire "$lock" || return 0
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-dependency.XXXXXX") || { fm_lock_release "$lock"; return 1; }
  trap 'rm -rf -- "$tmp"; fm_lock_release "$lock"' EXIT
  while [ "$#" -ge 3 ]; do
    waiter=$1 ref=$2 pause=$3
    shift 3
    fm_general_pause_applies "$STATE" "$waiter" && continue
    if [[ "$ref" != *:* ]]; then
      ref=$(fm_dependency_scope "$ref") || continue
      [[ "$ref" = *:* ]] || continue
    fi
    mate=${ref%%:*} producer=${ref#*:}
    rc=0
    fm_dependency_remote_file "$mate" "state/$producer.status" status > "$tmp/status" 2>/dev/null || rc=$?
    if [ "$rc" = 1 ] && [ -f "$STATE/$mate.status" ]; then
      # The terminal parent report survives a child whose teardown retired its log.
      awk -v child="$producer" '
        ($1 == "done" || $1 == "failed") && index($0, ": child " child " " $1 ": ") { last = $0 }
        END { if (last != "") print last }' "$STATE/$mate.status" > "$tmp/status"
    elif [ "$rc" != 0 ]; then
      continue
    fi
    fm_dependency_results "$waiter" "$ref" "$pause" "$tmp/status" "$mate" || true
  done
)

safe_doc_path() {
  case "$1" in
    data/*.md|data/*.html) ;;
    *) return 1 ;;
  esac
  case "/$1/" in */../*|*/./*) return 1 ;; esac
  case "$1" in *'//'*) return 1 ;; esac
  return 0
}

# The reader's own explanation for a refusal, reduced to one bounded, tab-free,
# control-free line. bin/fm-procevent.sh runs this adapter with its stderr
# discarded, so a reason that is not carried into the status stream is lost.
summarize_fetch_reason() { # <stderr-file> <remote-relative>
  local reason
  reason=$(LC_ALL=C tr '\000-\010\011\013-\037\177' ' ' < "$1" 2>/dev/null \
    | awk 'NF { last = $0 } END { if (last != "") print last }' \
    | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
  reason=${reason#error: }
  # The note already names the document, so the reader's habit of echoing the
  # path back is redundant noise.
  reason=${reason%": $2"}
  [ -n "$reason" ] || reason='the remote reader gave no reason'
  [ "${#reason}" -le 160 ] || reason="${reason:0:157}..."
  printf '%s' "$reason"
}

# Fetch one referenced remote document. Returns 0 on success, 1 when the remote
# reader refused the path or size, DOCUMENT_LOCAL_FAILURE when local storage
# failed, and SSH_UNAVAILABLE when transport completion is unknown. A refusal
# leaves the reader's own explanation in FETCH_DOC_REASON.
# shellcheck disable=SC2034 # Explanation consumed by remote reply ingest.
FETCH_DOC_REASON=''
fetch_document() { # <id> <remote-relative> <result-var>
  local id=$1 rel=$2 result_var=$3 base destination parent parent_real tmp err local_rel rc=0
  FETCH_DOC_REASON=''
  if ! safe_doc_path "$rel"; then
    FETCH_DOC_REASON='pointer is not a confined data report path'
    return 1
  fi
  base="${FM_DATA_OVERRIDE:-$FM_HOME/data}/remote-secondmates/$id"
  destination="$base/$rel"
  parent=$(dirname "$destination")
  mkdir -p "$parent" || return "$_FM_DEPENDENCY_LOCAL_FAILURE"
  [ ! -L "$base" ] && [ ! -L "$parent" ] || return "$_FM_DEPENDENCY_LOCAL_FAILURE"
  parent_real=$(CDPATH='' cd -- "$parent" 2>/dev/null && pwd -P) || return "$_FM_DEPENDENCY_LOCAL_FAILURE"
  case "$parent_real" in "$base"|"$base"/*) ;; *) return "$_FM_DEPENDENCY_LOCAL_FAILURE" ;; esac
  [ ! -L "$destination" ] || return "$_FM_DEPENDENCY_LOCAL_FAILURE"
  err=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-remote-doc-reason.XXXXXX") || return "$_FM_DEPENDENCY_LOCAL_FAILURE"
  tmp=$(umask 077; mktemp "$parent/.remote-doc.XXXXXX") || { rm -f -- "$err"; return "$_FM_DEPENDENCY_LOCAL_FAILURE"; }
  fm_dependency_read document "$id" "$rel" "${FM_REMOTE_REPLY_MAX_DOC_BYTES:-262144}" > "$tmp" 2> "$err" || rc=$?
  if [ "$rc" -ne 0 ]; then
    # shellcheck disable=SC2034 # Output consumed by remote reply ingest.
    FETCH_DOC_REASON=$(summarize_fetch_reason "$err" "$rel")
    rm -f -- "$tmp" "$err"
    case "$rc" in 124|"$_FM_DEPENDENCY_SSH_UNAVAILABLE") return "$_FM_DEPENDENCY_SSH_UNAVAILABLE" ;; esac
    return 1
  fi
  rm -f -- "$err"
  chmod 600 "$tmp" || { rm -f -- "$tmp"; return "$_FM_DEPENDENCY_LOCAL_FAILURE"; }
  mv -f -- "$tmp" "$destination" || { rm -f -- "$tmp"; return "$_FM_DEPENDENCY_LOCAL_FAILURE"; }
  local_rel="data/remote-secondmates/$id/$rel"
  printf -v "$result_var" '%s' "$local_rel"
}

fm_dependency_remote_attachments() (  # <mate> <producer> <status> <message>
  local mate=$1 producer=$2 line=$3 message=$4 doc local_doc rc format branch meta repo url ref tip head
  local branch_pattern='(^|[[:space:]])ready in branch ([^[:space:]]+)'
  local head_pattern='(^|[[:space:]])head=([a-f0-9]{40,64})([[:space:]]|$)'
  for format in md html; do
    doc="data/$producer/report.$format"
    rc=0
    fetch_document "$mate" "$doc" local_doc || rc=$?
    case "$rc" in
      0) message="$message
Report: ${FM_DATA_OVERRIDE:-$FM_HOME/data}/${local_doc#data/}" ;;
      1) ;;
      *) return 1 ;;
    esac
  done
  if [[ "$line" =~ $branch_pattern ]]; then
    branch=${BASH_REMATCH[2]}
    ref="refs/heads/$branch"
    git check-ref-format "$ref" || return 1
    secondmate_registry_line_for_id "${FM_DATA_OVERRIDE:-$FM_HOME/data}/secondmates.md" "$mate" || return 1
    [[ "$SECONDMATE_REGISTRY_HOST" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]] || return 1
    if meta=$(fm_dependency_remote_file "$mate" "state/$producer.meta" metadata); then
      repo=$(printf '%s\n' "$meta" | sed -n 's/^project=//p')
    else
      repo=$SECONDMATE_REGISTRY_HOME
    fi
    [[ "$repo" = /* && "$repo" != *$'\n'* ]] || return 1
    url="ssh://$SECONDMATE_REGISTRY_HOST$repo"
    local ssh_command
    printf -v ssh_command '%q ' "${FM_SSH_BIN:-ssh}" -o BatchMode=yes -o ForwardAgent=no -o ClearAllForwardings=yes -o 'SendEnv=-*'
    fm_local_operation "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}" && return 1
    tip=$(GIT_SSH_VARIANT=ssh GIT_SSH_COMMAND="$ssh_command" fm_run_timed 10 git ls-remote --exit-code "$url" "$ref") || return 1
    tip=${tip%%$'\t'*}
    if [[ "$line" =~ $head_pattern ]]; then
      head=${BASH_REMATCH[2]}
      [ "$head" = "$tip" ] || return 1
    fi
    message="$message
$(printf 'git fetch %q %q' "$url" "$ref")
Commit: $tip"
  fi
  printf '%s\n' "$message"
)
