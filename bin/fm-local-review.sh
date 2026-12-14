#!/usr/bin/env bash
# Link an independent worker's review to a local-only delivery's exact head.
# FM_HOME=<home> bin/fm-local-review.sh link DELIVERY SHA REVIEWER INSTANCE [ACTION]
# FM_HOME=<home> bin/fm-local-review.sh verdict DELIVERY SHA INSTANCE approve|changes EVIDENCE
# The owning primary links the chosen scout ID before dispatch. The scout can
# be new, queued or active. Linking reserves the delivery with an external
# hold if none exists. The named worker records its verdict before reporting done.
# Use a fresh instance for each review request and reuse it only on retry.
# A native hold stores one instance. Retire it before linking another.
# After upgrading a v2 record without history, use review:NAME for fresh
# instances. The recorded legacy instance can still complete with its old ID.
# The owning primary may migrate a completed review by naming its retained
# reviewer report as evidence. The verdict still comes from that report.
# The watcher reconciles that verdict and the exact hold under the work
# lock. Approval leaves the task to ordinary guarded automatic landing.
# A changes verdict releases this review wait and returns it to the owner.
# A returned SHA stays ineligible after delivery, relaunch or a replacement
# review. The v2 record's rejected_heads index extends the saved verdict and
# return history. Landing reads all three sources for upgrades.
# A different tip, hold, or delivery incarnation cannot use the verdict.
set -euo pipefail

if [ "${1:-}" = --help ]; then
  sed -n '2,/^set /s/^# *//p' "$0"
  exit 0
fi
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
: "${FM_HOME:?FM_HOME is required}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
# shellcheck source=bin/fm-wake-lib.sh
. "$HERE/fm-wake-lib.sh"
# shellcheck source=/dev/null
. "$HERE/fm-lease-lib.sh"
# shellcheck source=bin/fm-hold-reason-lib.sh
. "$HERE/fm-hold-reason-lib.sh"
# shellcheck source=/dev/null
. "$HERE/fm-task-inbox-lib.sh"

die() { printf '%s\n' "$*" >&2; exit 1; }

valid_id() { [[ "$1" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]]; }
valid_head() { [[ "$1" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]]; }
valid_instance() { [ "${#1}" -le 64 ] && valid_id "${1#review:}"; }

get_meta() {
  [ -f "$1" ] && [ ! -L "$1" ] && sed -n "s/^$2=//p" "$1"
}

retained_review() ( # <reviewer>
  # shellcheck source=/dev/null # Canonical lint roots.
  . "$HERE/fm-tasks-axi-lib.sh"
  # shellcheck source=/dev/null
  . "$HERE/fm-backlog-transition-lib.sh"
  [ ! -e "$STATE/$1.meta" ] &&
    [ -f "$DATA/$1/report.md" ] && [ ! -L "$DATA/$1" ] && [ ! -L "$DATA/$1/report.md" ] &&
    fm_backlog_task_wait_state "$DATA" "$1"
)

future_reviewer() ( # <reviewer>
  # shellcheck source=/dev/null # Canonical lint roots.
  . "$HERE/fm-tasks-axi-lib.sh"
  # shellcheck source=/dev/null
  . "$HERE/fm-backlog-transition-lib.sh"
  [ ! -e "$STATE/$1.meta" ] && [ ! -L "$STATE/$1.meta" ] || exit 1
  if fm_backlog_row_probe "$DATA" "$1"; then
    [[ "$FM_BACKLOG_ROW_STATE" == queued\ * ]] && [ "$FM_BACKLOG_ROW_KIND" = scout ]
  else
    [ "$FM_BACKLOG_ROW_RESULT" = not_found ] && [ ! -e "$DATA/$1" ] && [ ! -L "$DATA/$1" ]
  fi
)

delivery_head() {
  local project branch
  [ "$(get_meta "$delivery_meta" mode)" = local-only ] || return 1
  project=$(get_meta "$delivery_meta" project) && [ -d "$project" ] || return 1
  branch=$(get_meta "$delivery_meta" branch)
  git -C "$project" rev-parse --verify "refs/heads/${branch:-fm/$id}^{commit}" 2>/dev/null
}

native_hold() {
  local row
  row=$(bash "$HERE/fm-tasks-axi.sh" show "$id" --full) || return 1
  printf '%s\n' "$row" | sed -n '/^  \(held\|hold_kind\|hold_reason\|hold_until\): /p'
}

hold_value() {  # <native snapshot> <field>
  local value
  value=$(sed -n "s/^  $2: //p" <<< "$1") || return 1
  case "$2:$value" in hold_until:-|hold_until:'"-"') return 0 ;; esac
  case "$value" in
    \"*) jq -er 'select(type == "string")' <<< "$value" ;;
    *) printf '%s\n' "$value" ;;
  esac
}

stamp_hold() { # <decoded reason> <until>
  local reason
  local -a flags=()
  case "$2" in ''|-) ;; *) flags=(--until "$2") ;; esac
  reason=$(fm_hold_reason_encode "$1") || return 1
  bash "$HERE/fm-tasks-axi.sh" hold "$id" --kind external --reason "$reason" ${flags[@]+"${flags[@]}"} >/dev/null
}

save() { # jq arguments
  local tmp
  tmp=$(mktemp "$directory/.record.XXXXXX") || return 1
  if ! { jq -e "$@" > "$tmp" && [ -s "$tmp" ] && _fm_atomic_replace "$tmp" "$review_record"; }; then
    rm -f -- "$tmp"
    return 1
  fi
}

finish_link() { # <current native snapshot>
  local hold=$1 previous reason until
  previous=$(jq -er .pending_hold "$review_record") || return 1
  reason=$(hold_value "$previous" hold_reason) || return 1
  until=$(hold_value "$previous" hold_until) || return 1
  if [ "$(hold_value "$previous" held)" = no ]; then
    reason='Independent local review'
    until=''
  fi
  reason="$reason [fm-review=$instance]"
  if [ "$hold" = "$previous" ]; then
    stamp_hold "$reason" "$until" || return 1
    hold=$(native_hold) || return 1
  fi
  [ "$(hold_value "$hold" held)" = yes ] &&
    [ "$(hold_value "$hold" hold_kind)" = external ] &&
    [ "$(hold_value "$hold" hold_reason)" = "$reason" ] &&
    [ "$(hold_value "$hold" hold_until)" = "$until" ] ||
    die 'the backlog did not retain the requested review hold'
  # shellcheck disable=SC2016 # jq expands the filter variable.
  save --arg hold "$hold" '.hold = $hold | del(.pending_hold)' "$review_record"
}

valid_record() {
  [ -f "$review_record" ] && [ ! -L "$review_record" ] &&
    jq -e --arg id "$id" '.delivery == $id and .schema == "fm-local-review.v2"
      and (.head | test("^([0-9a-f]{40}|[0-9a-f]{64})$"))
      and (.generation | type == "string" and length > 0)' "$review_record" >/dev/null
}

# Only a verdict matched to its original hold can start release. The return
# remains owed during retries or after a replacement link changes the tip.
review_returns='def pending_returns:
  (.returns // []) +
  (if .verdict == "changes" and (.release_started == true or .released == true) and .processed != true
   then [{head, generation, instance, evidence}] else [] end);'

# shellcheck disable=SC2016 # jq expands its own variables.
review_rejections='def rejected_heads:
  (.rejected_heads // {}) +
  (if .verdict == "changes" then {(.head):true} else {} end) +
  (reduce (((.returns // []) + (.undelivered_returns // []))[]) as $return
    ({}; .[$return.head] = true));'

review_return_message() { # <head> <instance> <evidence>
  printf 'Independent review requested changes for %s. Review instance: %s. Evidence: %s' "$1" "$2" "$3"
}

settle_stale_returns() { # <observed delivery generation>; caller holds the review lock
  local generation=$1 stale entry head instance evidence message outcome settled=''
  stale=$(jq -c --arg gen "$generation" "$review_returns"' pending_returns[] | select(.generation != $gen)' "$review_record") ||
    return 1
  [ -n "$stale" ] || return 0
  while IFS= read -r entry; do
    head=$(jq -r .head <<< "$entry") || return 1
    instance=$(jq -r .instance <<< "$entry") || return 1
    evidence=$(jq -r .evidence <<< "$entry") || return 1
    message=$(review_return_message "$head" "$instance" "$evidence")
    # A saved message confirms delivery even if the review save failed and the
    # original worker moved it to handled before its generation changed.
    if fm_task_inbox_find_message "$STATE" "$id" "$message" >/dev/null; then
      outcome=delivered
    elif [ "$?" -eq 1 ]; then
      outcome=recipient-generation-changed
    else
      continue
    fi
    entry=$(jq -c --arg result "$outcome" --arg gen "$generation" \
      '. + {result:$result, observed_generation:$gen}' <<< "$entry") || return 1
    settled+="$entry"$'\n'
  done <<< "$stale"
  [ -n "$settled" ] || return 0
  # Stream outcomes on stdin so a large return history does not become an argument.
  # shellcheck disable=SC2016 # jq expands the filter variables.
  save --slurp '
    .[1:] as $outcomes | ($outcomes | INDEX(.instance)) as $settled | .[0] |
    .returns = ((.returns // []) | map(select($settled[.instance] == null))) |
    .undelivered_returns = ((.undelivered_returns // []) +
      [$outcomes[] | select(.result == "recipient-generation-changed")]) |
    if $settled[.instance] then .processed = true else . end' "$review_record" - <<< "$settled"
}

case "${1:-}" in
  link|verdict|--reconcile|--release|approved|landing) ;;
  *) sed -n '2,10s/^# //p' "$0" >&2; exit 2 ;;
esac
operation=$1 id=${2:-}
valid_id "$id" || exit 2
directory="$STATE/local-reviews"
review_record="$directory/$id.json"
delivery_meta="$STATE/$id.meta"
[ ! -L "$directory" ] || die 'unsafe review directory'
if [ "$operation" = approved ] || [ "$operation" = landing ]; then
  if [ ! -e "$review_record" ] && [ ! -L "$review_record" ]; then
    [ "$operation" = landing ] && exit 0
    exit 2
  fi
  if ! valid_record || ! valid_head "${3:-}"; then
    die 'local review record or delivery head is unreadable'
  fi
  generation=$(get_meta "$delivery_meta" spawn_gen) || generation=''
  decision=$(jq -er --arg head "$3" --arg gen "$generation" --arg mode "$operation" "$review_rejections"'
    if (rejected_heads | has($head)) then "independent review returned this revision"
    elif ((.returns // []) | any(.generation == $gen)) then "an independent review return is still being delivered"
    elif .head == $head then
      if .generation == $gen and .verdict == "approve" and .released == true and (has("pending_hold") | not)
      then "allow" else "independent review is pending for this revision" end
    elif $mode == "landing" then "allow"
    else "there is no approval for this revision" end' "$review_record") || die 'local review record is unreadable'
  [ "$decision" = allow ] || die "$decision"
  exit
fi
mkdir -p "$directory"

if [ "$operation" = --reconcile ]; then
  valid_record || exit 0
  jq -e 'has("pending_hold") or (has("verdict") and .processed != true) or ((.returns // []) | length > 0)' \
    "$review_record" >/dev/null || exit 0
  FM_LOCAL_REVIEW_RECONCILE=1 python3 "$HERE/fm_work_lock.py" --wait-seconds 5 "$DATA" bash "$0" --release "$id" || exit
  generation=$(get_meta "$delivery_meta" spawn_gen) || exit 0
  [ -n "$generation" ] || exit 0
  pending=$(jq -c --arg gen "$generation" "$review_returns"' first(pending_returns[] | select(.generation == $gen)) // empty' "$review_record")
  [ -n "$pending" ] || exit 0
  head=$(jq -r .head <<< "$pending")
  instance=$(jq -r .instance <<< "$pending")
  evidence=$(jq -r .evidence <<< "$pending")
  # A return for an older link still goes into the same worker's inbox, but
  # cannot clear the newer link's wait or relaunch its parked worker.
  defer_parked=1
  if [ "$(delivery_head)" = "$head" ] &&
    jq -e --arg instance "$instance" '.instance == $instance and .released == true' "$review_record" >/dev/null; then
    defer_parked=0
  fi
  FM_SEND_IDEMPOTENT=1 FM_SEND_EXPECTED_SPAWN_GEN="$generation" FM_SEND_NO_GUARD=1 \
    FM_SEND_DEFER_PARKED_STATUS="$defer_parked" \
    bash "$HERE/fm-send.sh" "$id" "$(review_return_message "$head" "$instance" "$evidence")" >/dev/null || exit
  fm_lock_acquire_wait "$directory/$id.lock" || exit
  trap 'fm_lock_release "$directory/$id.lock"' EXIT
  valid_record || exit 0
  # A link or a recipient change may have updated this return during delivery.
  # A confirmed inbox write takes precedence over that local disposition.
  # shellcheck disable=SC2016 # jq expands the filter variables.
  save --arg instance "$instance" --arg gen "$generation" '
    .returns = ((.returns // []) | map(select(.instance != $instance or .generation != $gen))) |
    .undelivered_returns = ((.undelivered_returns // []) | map(select(.instance != $instance or .generation != $gen))) |
    if .instance == $instance and .generation == $gen then .processed = true else . end' "$review_record"
  exit 0
fi

if [ "$operation" = link ]; then
  [ "$#" -eq 5 ] || { [ "$#" -eq 6 ] && valid_id "$6"; } || exit 2
  valid_head "$3" && valid_id "$4" && [ "$id" != "$4" ] || exit 2
  valid_instance "$5" || exit 2
  [ -z "${FM_TASK_ID:-}" ] && [ "${FM_AUTODISPATCH:-0}" != 1 ] || die 'only the owning primary can link reviews'
  fm_lease_forbid_branch 'link a local review'
  if [ -z "${FM_WORK_OWNER_FD:-}" ]; then
    exec python3 "$HERE/fm_work_lock.py" --wait-seconds 5 "$DATA" bash "$0" "$@"
  fi
fi

fm_lock_acquire_wait "$directory/$id.lock"
trap 'fm_lock_release "$directory/$id.lock"' EXIT
case "$operation" in
  link)
    head=$3 reviewer=$4 instance=$5 reviewer_meta="$STATE/$4.meta"
    [ "$(delivery_head)" = "$head" ] || die 'the delivery head changed'
    generation=$(get_meta "$delivery_meta" spawn_gen)
    [ -n "$generation" ] || die 'the delivery incarnation is unavailable'
    if [ "$(get_meta "$reviewer_meta" kind)" = scout ]; then
      review_generation=$(get_meta "$reviewer_meta" spawn_gen)
      [ -n "$review_generation" ] || die 'the reviewer incarnation is unavailable'
    elif future_reviewer "$reviewer"; then
      review_generation=queued
    elif retained_review "$reviewer"; then
      review_generation=archived
    else
      die 'the independent review worker or retained report is unavailable'
    fi
    hold=$(native_hold)
    if [ -e "$review_record" ] || [ -L "$review_record" ]; then
      valid_record || die 'the saved review binding is unreadable'
    fi
    if [ -f "$review_record" ] && jq -e --arg instance "$instance" '.instance == $instance' "$review_record" >/dev/null; then
      jq -e --arg head "$head" --arg reviewer "$reviewer" --arg action "${6:-}" \
        --arg gen "$generation" --arg review_gen "$review_generation" \
        '.head == $head and .generation == $gen and .reviewer == $reviewer and
         (.review_generation == $review_gen or (.review_generation == "queued" and $review_gen != "archived")) and
         .action == $action' "$review_record" >/dev/null ||
        die 'the review instance already belongs to another binding'
      if jq -e 'has("pending_hold")' "$review_record" >/dev/null; then
        finish_link "$hold"
        exit
      fi
      jq -e --arg hold "$hold" --arg held "$(hold_value "$hold" held)" \
        '.hold == $hold or (.released == true and $held == "no")' "$review_record" >/dev/null ||
        die 'the review instance already belongs to another binding'
      exit 0
    fi
    previous=/dev/null
    legacy_history=false
    if [ -f "$review_record" ]; then
      previous=$review_record
      if jq -e --arg instance "$instance" '(.instances // {}) | has($instance)' "$review_record" >/dev/null; then
        die 'the review instance has been retired'
      fi
      if jq -e '.legacy_history != false or (has("instances") | not)' "$review_record" >/dev/null; then
        legacy_history=true
        [[ "$instance" == review:* ]] || die 'a fresh review of a legacy binding requires a review:NAME instance'
      fi
    fi
    case "$(hold_value "$hold" held):$(hold_value "$hold" hold_kind)" in
      no:*|yes:external) ;;
      *) die 'the delivery is held for a different purpose' ;;
    esac
    marker_pattern=' \[fm-review=(review:)?[A-Za-z0-9_][A-Za-z0-9._-]*\]$'
    reason=$(hold_value "$hold" hold_reason)
    [[ ! "$reason" =~ $marker_pattern ]] || die 'the external hold belongs to another review instance'
    if [ -f "$review_record" ]; then
      settle_stale_returns "$generation"
    fi
    # Publish a complete intent before changing the backlog. A retry can
    # confirm the same intent if the process stopped after stamping the hold.
    # shellcheck disable=SC2016 # jq expands the filter variables.
    save --slurp --arg id "$id" --arg head "$head" --arg gen "$generation" --arg scout "$reviewer" \
      --arg scout_gen "$review_generation" --arg hold "$hold" --arg action "${6:-}" \
      --arg instance "$instance" --argjson legacy "$legacy_history" \
      "$review_returns $review_rejections"'.[0] as $previous |
       {schema:"fm-local-review.v2", delivery:$id, head:$head, generation:$gen, instance:$instance,
        instances:(($previous.instances // {}) +
          (if $previous then {($previous.instance):true} else {} end) + {($instance):true}),
        returns:($previous | pending_returns),
        undelivered_returns:($previous.undelivered_returns // []),
        rejected_heads:($previous | rejected_heads),
        legacy_history:$legacy, reviewer:$scout, review_generation:$scout_gen,
        pending_hold:$hold, action:$action}' "$previous"
    finish_link "$hold" ;;
  verdict)
    [ "$#" -eq 6 ] && valid_head "$3" && valid_instance "$4" && [ -n "$6" ] || exit 2
    case "$5" in approve|changes) ;; *) exit 2 ;; esac
    valid_record && [ "$(delivery_head)" = "$3" ] || die 'review binding or delivery head changed'
    [ "$(jq -r .instance "$review_record")" = "$4" ] || die 'the verdict belongs to another review instance'
    jq -e 'has("pending_hold") | not' "$review_record" >/dev/null || die 'the review link has not been confirmed'
    reviewer=$(jq -r .reviewer "$review_record")
    valid_id "$reviewer" || die 'invalid review worker'
    review_generation=$(jq -r .review_generation "$review_record")
    if [ "$review_generation" = archived ]; then
      if [ -n "${FM_TASK_ID:-}" ] || [ "${FM_AUTODISPATCH:-0}" = 1 ] ||
        [ "$6" != "$DATA/$reviewer/report.md" ] || ! retained_review "$reviewer" ||
        ! grep -Fq -- "${3:0:12}" "$6"; then
        die 'the owning primary must identify the retained report for this revision'
      fi
      fm_lease_forbid_branch 'migrate an archived local review'
    else
      live_generation=$(get_meta "$STATE/$reviewer.meta" spawn_gen) || live_generation=''
      if [ "${FM_TASK_ID:-}" != "$reviewer" ] || [ "$(get_meta "$STATE/$reviewer.meta" kind)" != scout ] ||
        [ -z "$live_generation" ] || { [ "$review_generation" != queued ] && [ "$review_generation" != "$live_generation" ]; }; then
        die 'the linked review worker must record the verdict'
      fi
      review_generation=$live_generation
    fi
    # shellcheck disable=SC2016 # jq expands the filter variables.
    save --arg head "$3" --arg verdict "$5" --arg evidence "$6" --arg review_gen "$review_generation" '
      select(.head == $head and ((has("verdict") | not) or (.verdict == $verdict and .evidence == $evidence)))
      | .verdict = $verdict | .evidence = $evidence | .review_generation = $review_gen
      | if $verdict == "changes" then .rejected_heads[$head] = true else . end' "$review_record" ||
      die 'the review binding or saved verdict changed' ;;
  --release)
    [ "${FM_LOCAL_REVIEW_RECONCILE:-}" = 1 ] && [ -n "${FM_WORK_OWNER_FD:-}" ] || exit 2
    valid_record || exit 0
    generation=$(get_meta "$delivery_meta" spawn_gen) || exit 0
    [ -n "$generation" ] || exit 0
    settle_stale_returns "$generation"
    head=$(jq -r .head "$review_record")
    [ "$(delivery_head)" = "$head" ] &&
      [ "$generation" = "$(jq -r .generation "$review_record")" ] || exit 0
    if jq -e 'has("pending_hold")' "$review_record" >/dev/null; then
      instance=$(jq -er .instance "$review_record")
      valid_instance "$instance" || die 'invalid pending review instance'
      hold=$(native_hold)
      finish_link "$hold"
      exit
    fi
    if jq -e '.released != true and (.verdict == "approve" or .verdict == "changes")' "$review_record" >/dev/null; then
      hold=$(native_hold)
      if [ "$hold" = "$(jq -r .hold "$review_record")" ]; then
        save '.release_started = true' "$review_record"
        bash "$HERE/fm-tasks-axi.sh" unhold "$id" >/dev/null
      elif ! { [[ "$hold" == *'  held: no'* ]] && jq -e '.release_started == true' "$review_record" >/dev/null; }; then
        exit 0
      fi
      save '.released = true' "$review_record"
    fi
    action=$(jq -r 'select(.released == true) | .action' "$review_record")
    if valid_id "$action"; then
      bash "$HERE/fm-primary-action.sh" resolve "$id" "$action" \
        --evidence "$head: review $(jq -r .instance "$review_record") $(jq -r .verdict "$review_record") by $(jq -r .reviewer "$review_record"): $(jq -r .evidence "$review_record")" >/dev/null
    fi
    if jq -e '.verdict == "approve" and .released == true' "$review_record" >/dev/null; then
      save '.processed = true' "$review_record"
    fi ;;
esac
