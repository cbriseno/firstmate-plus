#!/usr/bin/env bash
# Durable admission diagnosis. The saved invocation remains in .spawn-deferred,
# and neither a diagnosis nor its acknowledgement grants dispatch authority.

# This pending cause tells the watcher to run native admission once, so the
# spawner can replace it with the actual capacity verdict after the lock clears.
# shellcheck disable=SC2034 # Read by fm-spawn.sh and fm-watch.sh.
FM_DISPATCH_TASK_SET_WAIT='another spawn holds the home task-set lock'

# The watcher rechecks quota deferrals at the same cadence as the spawner's
# quota-axi cache. Immediate retries would only reread the same observation.
FM_DISPATCH_QUOTA_RECHECK_SECONDS=300

fm_dispatch_explicit_order() {  # <task> <canonical kind> <brief>; sets FM_DISPATCH_EXPLICIT_ORDER
  case "$2" in
    ''|ship|task) return 1 ;;  # tasks-axi renders an untyped legacy row as task.
    scout)
      grep -qxF 'Installation audit: read-only' "$3" || return 1
      FM_DISPATCH_EXPLICIT_ORDER="Installation audit requires an explicit order: bin/fm-spawn.sh $1 --scout --installation" ;;
    host) FM_DISPATCH_EXPLICIT_ORDER="Host work requires an explicit order: bin/fm-spawn.sh $1 --host" ;;
    *) FM_DISPATCH_EXPLICIT_ORDER="Task kind '$2' requires an explicit dispatch decision." ;;
  esac
}

# True when a categorized matrix still lists this profile under the category.
# An axis the invocation omitted matches, since the launcher fills it in. A
# matrix without categories, or one jq cannot read, restricts nothing here.
fm_dispatch_profile_listed() {  # <matrix> <category> <harness> <model> <effort>
  local verdict
  verdict=$(jq -r --arg c "$2" --arg h "$3" --arg m "$4" --arg e "$5" '
    if any(.rules[]?; has("category")) | not then true else
      (if $c == "default" and has("default") then [.default] else [.rules[]? | select(.category == $c) | .use] end)
      | map(if type == "array" then .[] else . end)
      | any(.[]; .harness == $h and ($m == "" or (.model // "") == "" or .model == $m) and
          ($e == "" or (.effort // "") == "" or .effort == $e))
    end' "$1" 2>/dev/null) || return 0
  [ "$verdict" != false ]
}

fm_dispatch_wait_selection_owned() {
  [ "$FM_DISPATCH_WAIT_KIND" = dependency ] && [ "$FM_DISPATCH_WAIT_OWNER" = primary ] &&
    { [ "$FM_DISPATCH_WAIT_TRIGGER" = dispatch-input-completed ] || [ "$FM_DISPATCH_WAIT_TRIGGER" = explicit-dispatch ]; }
}

fm_dispatch_wait_has_request() {  # <deferred marker>
  local project arg
  [ -f "$1" ] && [ ! -L "$1" ] &&
    { IFS= read -r project && [ -n "$project" ] && IFS= read -r -d '' arg && [ -n "$arg" ]; } < "$1"
}

fm_dispatch_wait_save_request() {  # <task> <project> <original argv...>
  local id=$1 project=$2 tmp rc=0 marker="$STATE/$1.spawn-deferred"
  shift 2
  [[ "$id" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ && "$project" == /* && "$project" != *$'\n'* ]] || return 1
  [ "$#" -gt 0 ] || return 1
  tmp=$(mktemp "$marker.XXXXXX") || return 1
  if ! { printf '%s\n' "$project"; printf '%s\0' "$@"; } > "$tmp"; then
    rm -f -- "$tmp"
    return 1
  fi
  # Publish an entirely written invocation and refuse to replace another one.
  if ! python3 -c 'import os, sys; os.link(sys.argv[1], sys.argv[2])' "$tmp" "$marker" 2>/dev/null; then
    if [ ! -f "$marker" ] || [ -L "$marker" ] || ! cmp -s "$tmp" "$marker"; then rc=1; fi
  fi
  rm -f -- "$tmp"
  return "$rc"
}

fm_dispatch_wait_record() (  # <task> <capacity|dependency|permission|internal> <fact> <reason> [auto-failure]
  local id=$1 kind=$2 fact=$3 reason=$4 owner trigger request='' version signature checksum bytes tmp offset=0 history=0 prior='' rc=0
  local evidence='' published
  local file="$STATE/$1.dispatch-wait" marker="$STATE/$1.spawn-deferred"
  local lock="$STATE/.dispatch-wait-$1.lock"
  [[ "$id" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]] || return 1
  fm_lock_acquire_wait_max "$lock" 5 || return 1
  trap 'fm_lock_release "$lock"' EXIT
  case "$kind" in
    capacity) owner=capacity; trigger=admitted-under-reservation ;;
    dependency) owner=dependency-producer; trigger=canonical-eligibility-restored ;;
    permission) owner=primary; trigger=applicable-resolution ;;
    internal) owner=primary; trigger=verified-recovery ;;
    *) return 1 ;;
  esac
  if [ "$kind" = capacity ] && [ "$fact" = codex-weekly-quota ]; then
    trigger=codex-weekly-quota
  elif [ "$kind" = capacity ] && [ "$fact" = treehouse-pool ]; then
    trigger=treehouse-slot-available
  elif [ "$kind" = capacity ] && [ "$fact" = herdr-presentation ]; then
    trigger=herdr-presentation-available
  fi
  if [ "$kind" = dependency ] && [[ "$fact" == intake-* ]]; then
    owner=primary
    trigger=dispatch-input-completed
  fi
  if [ "$fact" = explicit-order ]; then
    owner=primary
    trigger=explicit-dispatch
  fi
  if [ "$kind" = internal ] && [ "$fact" = capacity-reader ]; then
    owner=capacity
    trigger=capacity-read-under-reservation
  fi
  # The dispatcher derives this refusal from the configured profiles and the
  # brief alone, so a later rule or dispatcher change resolves it without a
  # primary resolution. On 9 Dec a fixed dispatcher left it standing.
  if [ "$kind" = permission ] && [ "$fact" = dispatch-profile ]; then
    trigger=dispatch-profile-configured
  fi
  if [ -f "$marker" ] && [ ! -L "$marker" ]; then
    request=$(cksum < "$marker") || return 1
  fi
  reason=${reason//$'\t'/ }
  reason=${reason//$'\n'/ }
  reason=${reason//$'\r'/ }
  if [ "$fact" = explicit-order ]; then reason=${reason:0:218}; else reason=${reason:0:160}; fi
  fm_dispatch_wait_read "$id" || rc=$?
  [ "$rc" -le 1 ] || return 1
  if [ "$fact" = explicit-order ] || [ "${5:-}" = auto-failure ]; then
    [ ! -f "$STATE/$id.meta" ] && ! fm_dispatch_wait_has_request "$marker" || return 0
    if [ "$rc" -eq 0 ]; then
      if [ "$fact" = explicit-order ]; then
        # A written brief supersedes a selection diagnosis. A native
        # admission failure retains its owner and retry condition.
        fm_dispatch_wait_selection_owned || return 0
        [ "$FM_DISPATCH_WAIT_TRIGGER:$FM_DISPATCH_WAIT_REASON" != "$trigger:$reason" ] || return 0
      else
        # A retry that reaches launch and fails again restarts its existing
        # timer. Only the fallback from a fresh automatic launch owns it.
        case "$FM_DISPATCH_WAIT_KIND:$FM_DISPATCH_WAIT_TRIGGER:$FM_DISPATCH_WAIT_REASON" in
          'internal:verified-recovery:The launch failed with exit '*) ;;
          *) return 0 ;;
        esac
      fi
    fi
  fi
  # Changing resource measurements do not establish a new notified cause.
  if [ "$kind" != capacity ]; then evidence=$reason; fi
  IFS=' ' read -r checksum bytes < <(printf '%s\n' "$kind" "$fact" "$request" "$evidence" | cksum) || return 1
  signature="$checksum-$bytes"
  if [ "$rc" -eq 0 ] && [ "$FM_DISPATCH_WAIT_KIND" != capacity ]; then prior=$(fm_dispatch_wait_key); fi
  # The fact can recur after another cause closed it. The checked action is
  # bound to this occurrence, not just to the repeatable fact digest.
  tmp=$(mktemp "$file.XXXXXX") || return 1
  version="$signature-${tmp##*.}"
  if [ "$rc" -eq 0 ] && [ "${FM_DISPATCH_WAIT_VERSION%-*}" = "$signature" ]; then
    published="$STATE/primary-actions/$id/.check-published-$prior"
    # A checked action that was closed cannot be reopened under its old key.
    # This call is a new refusal from the dispatcher, not a notice poll.
    if [ -z "$prior" ] || [ ! -f "$published" ] || [ -e "$STATE/primary-actions/$id/$prior" ]; then
      version=$FM_DISPATCH_WAIT_VERSION
    fi
  fi
  if [ -f "$STATE/$id.status" ] && [ ! -L "$STATE/$id.status" ]; then
    if ! IFS=' ' read -r history offset < <(cksum < "$STATE/$id.status"); then
      rm -f -- "$tmp"
      return 1
    fi
  fi
  if ! { printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$kind" "$owner" "$trigger" "$version" "$offset" "$history" "$reason" > "$tmp" &&
    mv -f -- "$tmp" "$file"; }; then
    rm -f -- "$tmp"
    return 1
  fi
  if [ -n "$prior" ] && [ "$prior" != "dispatch-$kind-$version" ] &&
     [ -f "$STATE/primary-actions/$id/$prior" ]; then
    FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" bash "$SCRIPT_DIR/fm-primary-action.sh" resolve "$id" "$prior" || return 1
  fi
)

fm_dispatch_wait_read() {  # <task> -> typed fields in caller variables
  local file="$STATE/$1.dispatch-wait"
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  IFS=$'\t' read -r FM_DISPATCH_WAIT_KIND FM_DISPATCH_WAIT_OWNER FM_DISPATCH_WAIT_TRIGGER FM_DISPATCH_WAIT_VERSION \
    FM_DISPATCH_WAIT_OFFSET FM_DISPATCH_WAIT_HISTORY FM_DISPATCH_WAIT_REASON < "$file" || return 2
  [[ "$FM_DISPATCH_WAIT_VERSION" =~ ^[0-9]+-[0-9]+(-[a-zA-Z0-9]+)?$ ]] || return 2
  [[ "$FM_DISPATCH_WAIT_OFFSET" =~ ^[0-9]+$ && "$FM_DISPATCH_WAIT_HISTORY" =~ ^[0-9]+$ ]] || return 2
  case "$FM_DISPATCH_WAIT_KIND" in capacity|dependency|permission|internal) ;; *) return 2 ;; esac
}

fm_dispatch_wait_key() {
  printf 'dispatch-%s-%s\n' "$FM_DISPATCH_WAIT_KIND" "$FM_DISPATCH_WAIT_VERSION"
}

fm_dispatch_wait_action_key() {
  [[ "$1" =~ ^dispatch-(dependency|permission|internal)-[0-9]+-[0-9]+(-[a-zA-Z0-9]+)?$ ]]
}

fm_dispatch_wait_due() {  # <task> <minimum wait seconds>
  local file="$STATE/$1.dispatch-wait" mtime now
  if [ "$(uname -s)" = Darwin ]; then
    mtime=$(/usr/bin/stat -f %m "$file" 2>/dev/null) || return 1
  else
    mtime=$(stat -c %Y "$file" 2>/dev/null) || return 1
  fi
  now=$(date +%s)
  [ $(( now - mtime )) -ge "$2" ]
}

fm_dispatch_wait_may_retry() {  # <canonical eligible task>; still runs native admission
  local key line verb checksum bytes rc=0 interval
  fm_dispatch_wait_read "$1" || rc=$?
  [ "$rc" -ne 1 ] || return 0
  [ "$rc" -eq 0 ] || return 1
  if [ "$FM_DISPATCH_WAIT_TRIGGER" = codex-weekly-quota ]; then
    fm_dispatch_wait_due "$1" "$FM_DISPATCH_QUOTA_RECHECK_SECONDS"
    return
  fi
  if [ "$FM_DISPATCH_WAIT_TRIGGER" = dispatch-profile-configured ]; then
    # Re-evaluation rewrites the same refusal under its notified version.
    fm_dispatch_wait_due "$1" "${FM_DISPATCH_PROFILE_RETRY_SECONDS:-600}"
    return
  fi
  if [ "$FM_DISPATCH_WAIT_TRIGGER" = treehouse-slot-available ]; then
    # A full pool needs another Treehouse attempt to observe a release.
    # Leave time for that to happen before allocating another endpoint.
    fm_dispatch_wait_due "$1" 60
    return
  fi
  case "$FM_DISPATCH_WAIT_KIND" in capacity|dependency) return 0 ;; esac
  [ "$FM_DISPATCH_WAIT_TRIGGER" != capacity-read-under-reservation ] || return 0
  # The same transient failure rewrites its wait under its notified version,
  # restarting the retry interval without a new notice.
  if [ "$FM_DISPATCH_WAIT_KIND" = internal ] && [ "$FM_DISPATCH_WAIT_TRIGGER" = verified-recovery ]; then
    interval=${FM_DISPATCH_INTERNAL_RETRY_SECONDS:-600}
    [[ "$interval" =~ ^[0-9]+$ ]] || interval=600
    fm_dispatch_wait_due "$1" "$interval" && return 0
  fi
  key=$(fm_dispatch_wait_key)
  [ -f "$STATE/$1.status" ] && [ ! -L "$STATE/$1.status" ] || return 1
  if [ "$FM_DISPATCH_WAIT_OFFSET" -gt 0 ]; then
    IFS=' ' read -r checksum bytes < <(head -c "$FM_DISPATCH_WAIT_OFFSET" "$STATE/$1.status" | cksum) || return 1
    [ "$bytes" = "$FM_DISPATCH_WAIT_OFFSET" ] && [ "$checksum" = "$FM_DISPATCH_WAIT_HISTORY" ] || return 1
  fi
  while IFS= read -r line; do
    status_line_verb "$line" verb
    [ "$verb" = resolved ] && [ "$(_fm_decision_key "$line")" = "$key" ] && return 0
  done < <(tail -c "+$((FM_DISPATCH_WAIT_OFFSET + 1))" "$STATE/$1.status")
  return 1
}

# The line of a failed launch that names its cause: the last error line, which
# later cleanup warnings must not hide, else the last line.
fm_dispatch_wait_failure_line() {  # <launch output> -> " <line>" or nothing
  local line
  line=$(printf '%s\n' "$1" | awk 'NF { last = $0 } /^error:/ { err = $0 } END { print (err != "" ? err : last) }')
  [ -z "$line" ] || printf ' %s' "$line"
}

fm_dispatch_wait_auto_failure() {  # <task> <status> <launch output>
  fm_dispatch_wait_record "$1" internal "spawn-$2" "The launch failed with exit $2.$(fm_dispatch_wait_failure_line "$3")" auto-failure
}

fm_dispatch_wait_publish() (  # <task>; native checked action deduplicates across rearms
  local id=$1 key description
  local lock="$STATE/.dispatch-wait-$1.lock"
  [[ "$id" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]] || return 1
  fm_lock_acquire_wait_max "$lock" 5 || return 1
  trap 'fm_lock_release "$lock"' EXIT
  fm_dispatch_wait_read "$id" || return 1
  [ "$FM_DISPATCH_WAIT_KIND" != capacity ] || return 0
  key=$(fm_dispatch_wait_key)
  description="Dispatch $FM_DISPATCH_WAIT_KIND. Owner $FM_DISPATCH_WAIT_OWNER. Retry $FM_DISPATCH_WAIT_TRIGGER. $FM_DISPATCH_WAIT_REASON"
  # The watcher republishes every wait each poll. A check already published
  # with this description is all open would confirm, after taking the wake
  # queue's lock that every drain and notice also needs.
  [ "$(cat "$STATE/primary-actions/$id/.check-published-$key" 2>/dev/null)" != "$description" ] || return 0
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" bash "$SCRIPT_DIR/fm-primary-action.sh" open "$id" "$key" \
    "$description" --require-check
)

fm_dispatch_wait_clear() (  # <task> [selection|explicit-dispatch]
  local id=$1 key
  local lock="$STATE/.dispatch-wait-$1.lock"
  [[ "$id" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]] || return 1
  [ -e "$STATE/$id.dispatch-wait" ] || return 0
  fm_lock_acquire_wait_max "$lock" 5 || return 1
  trap 'fm_lock_release "$lock"' EXIT
  fm_dispatch_wait_read "$id" || return 1
  case "${2:-}" in
    selection) fm_dispatch_wait_selection_owned || return 0 ;;
    explicit-dispatch) [ "$FM_DISPATCH_WAIT_TRIGGER" = explicit-dispatch ] || return 0 ;;
  esac
  if [ -n "${2:-}" ] && fm_dispatch_wait_has_request "$STATE/$id.spawn-deferred"; then
    return 0
  fi
  if [ "$FM_DISPATCH_WAIT_KIND" != capacity ]; then
    key=$(fm_dispatch_wait_key)
    FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" bash "$SCRIPT_DIR/fm-primary-action.sh" resolve "$id" "$key" || return 1
  fi
  rm -f -- "$STATE/$id.dispatch-wait"
)
