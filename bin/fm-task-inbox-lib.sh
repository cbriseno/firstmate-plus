#!/usr/bin/env bash
# fm-task-inbox-lib.sh - the per-task steering inbox: durable records plus a
# constant doorbell.
#
# ONE owner of the steering-inbox contract: the record format, sequence
# allocation, the idempotent re-enqueue dedup, the handled/ acknowledgement,
# the self-describing doorbell line, and the watcher's re-ring ladder policy.
# bin/fm-send.sh writes and rings locally, the host-local remote steer leg
# (bin/fm-remote-secondmate-control.sh cmd_send) writes idempotently and rings
# on the remote host, bin/fm-watch.sh polls and re-rings, and the brief
# scaffold (bin/fm-brief.sh) tells the worker how to read and acknowledge;
# none of them restates the format.
#
# Design (captain-adopted, data/fm-send-reliability-reframe-s1/report.md): the
# payload moves to the filesystem, which is reliable; the terminal carries only
# a short constant doorbell line. While the endpoint remains available, that
# line does not need to be reliable because ringing it again is free. A
# duplicated doorbell is a no-op by construction (the worker finds the inbox
# empty or already handled), and a swallowed doorbell is detected by the
# absence of the worker's acknowledgement and re-rung on a bounded schedule.
# A positively dead or missing endpoint bypasses that schedule without being
# typed into, and its unhandled record surfaces through the ordinary stale wake
# into stuck-crewmate-recovery.
#
# Layout under <state-dir>:
#   <task>.inbox/NNN.msg       one durable steer, numeric sequence, atomic rename
#   <task>.inbox/handled/      the worker's `mv` here IS the acknowledgement
#   <task>.inbox/.seq.lock     serializes sequence allocation across writers
#                              (the session and the away daemon)
#   <task>.inbox/.ring-state   watcher re-ring ladder: "<msg>\t<count>\t<epoch>"
#   <task>.inbox/.busy-state   consecutive busy deferrals: "<msg>\t<count>"
#   <task>.inbox/.escalated    oldest-message name already surfaced as stale,
#                              so later polls suppress another escalation
#   <task>.inbox/.retry-ring   name of a fire-and-forget record still owed its
#                              one retry ring (fm_task_inbox_mark_retry)
#   steering-history/<task>.inbox/  closed records, with handled/ preserved.
#
# Record format (fm_task_inbox_write / fm_task_inbox_body):
#   schema=fm-task-inbox.v1
#   at=<utc timestamp>
#   delivery=fire-and-forget   present only when the re-ring ladder must ignore it
#                              (it still gets one retry ring; see below)
#   sender=firstmate          present on home-local steering from fm-send
#   task-kind=<kind>          phase sampled under the task metadata lock
#   scope-authority=<id>      present on a verified scope change
#   promotion-authority=<id>  present on the verified ship contract
#   --
#   <exact message text; newlines are legal; a marked secondmate request keeps
#    its from-firstmate marker and corr token verbatim in this body>
#
# Allocation scans the active and historical inboxes, including handled/ in
# each, so a citation never changes meaning when a task ID is reused.
# Concurrent writers serialize on .seq.lock; duplicate doorbells cannot
# recreate a handled record.
#
# Re-ring ladder (fm_task_inbox_due_action): an unhandled message older than
# FM_TASK_INBOX_GRACE_SECS is due one delivery attempt per grace period; an
# attempt may ring or be skipped to protect another draft in a proven pending
# composer; an unsubmitted copy of this doorbell is retried. After
# FM_TASK_INBOX_RING_MAX attempts without an acknowledgement it escalates. The
# caller owns the busy and recovery-grade endpoint checks: a busy pane defers
# delivery without spending the attempt budget. Once the message has waited
# the ordinary ladder's 270-second default allowance, a busy or decision-held
# receiver still owes an acknowledgement and the watcher escalates without typing.
# Consecutive busy deferrals are recorded in .busy-state; a non-busy due check
# or acknowledgement resets that count. Pane staleness and completed-turn age
# own wedge detection. Fire-and-forget retries remain outside escalation. A positively
# dead or missing endpoint skips delivery and the ladder and escalates directly.
# This library owns the schedule, durable budgets, and escalation marker.
# If delivery-attempt or busy-deferral bookkeeping fails while the record remains unhandled,
# the caller surfaces that failure instead of retrying silently; a concurrently
# removed inbox is a quiet no-op. Escalation deliberately queues the wake before
# writing the deduplication marker: normal polls surface a message once, while a
# crash or marker failure may produce a rare duplicate rather than silently lose
# a wake.
#
# Retry ring (fm_task_inbox_mark_retry): only while config/wait-no-turns is
# present. A fire-and-forget record never enters the ladder, but when
# fm-send's ring at enqueue did not land
# (fm_task_inbox_ring returned 1 or 2) it marks the record, and one grace later
# the due action is `retry`: once the worker has no open decision of its own,
# the watcher rings once more and spends the mark
# whatever the result, so the record never rings a third time and never
# escalates. A waiting worker does not poll its inbox (bin/fm-brief.sh), so
# without this retry the record could sit unread until a checkpoint. A pending ordinary record's
# ladder rings the same inbox, so the retry waits behind it, and an
# acknowledged record drops its mark. The remote steer leg has no watcher
# ladder and owes no retry.
#
# Inbox names containing bytes outside printable ASCII are unsupported. The
# doorbell refuses them rather than sending terminal control bytes to a pane.
#
# fm_task_inbox_ring requires bin/fm-backend.sh's dispatch (sourced below); the
# other helpers are dependency-light. Sourced by bin/fm-send.sh, bin/fm-watch.sh,
# and tests. No side effects on source beyond its sourced libraries.
#
# Tunables (env):
#   FM_TASK_INBOX_GRACE_SECS   default 90; delivery-attempt grace and spacing
#   FM_TASK_INBOX_RING_MAX     default 3; delivery attempts before escalation
#   FM_TASK_INBOX_BUSY_MAX     legacy helper setting; the watcher does not use it

_FM_TASK_INBOX_LIB_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)"
# Both dependencies are canonical lint roots in their own right. Keep them as
# analysis boundaries here so ShellCheck's external-source traversal does not
# recursively duplicate the full backend graph for every inbox consumer.
# shellcheck source=/dev/null
. "$_FM_TASK_INBOX_LIB_DIR/fm-wake-lib.sh"
# shellcheck source=/dev/null
. "$_FM_TASK_INBOX_LIB_DIR/fm-backend.sh"

FM_TASK_INBOX_SCHEMA='fm-task-inbox.v1'
FM_TASK_INBOX_GRACE_DEFAULT=90
FM_TASK_INBOX_RING_MAX_DEFAULT=3
FM_TASK_INBOX_BUSY_MAX_DEFAULT=2
FM_TASK_INBOX_LOCK_WAIT_DEFAULT=5

fm_task_inbox_grace_secs() {
  local g=${FM_TASK_INBOX_GRACE_SECS:-$FM_TASK_INBOX_GRACE_DEFAULT}
  case "$g" in ''|*[!0-9]*) g=$FM_TASK_INBOX_GRACE_DEFAULT ;; esac
  printf '%s' "$g"
}

fm_task_inbox_ring_max() {
  local m=${FM_TASK_INBOX_RING_MAX:-$FM_TASK_INBOX_RING_MAX_DEFAULT}
  case "$m" in ''|*[!0-9]*) m=$FM_TASK_INBOX_RING_MAX_DEFAULT ;; esac
  printf '%s' "$m"
}

fm_task_inbox_ack_overdue() {  # <record-path>
  local age
  age=$(fm_path_age "$1") || return 1
  [ "$age" -ge "$((FM_TASK_INBOX_GRACE_DEFAULT * FM_TASK_INBOX_RING_MAX_DEFAULT))" ]
}

fm_task_inbox_busy_max() {
  local m=${FM_TASK_INBOX_BUSY_MAX:-$FM_TASK_INBOX_BUSY_MAX_DEFAULT}
  case "$m" in ''|*[!0-9]*) m=$FM_TASK_INBOX_BUSY_MAX_DEFAULT ;; esac
  # Check the length before numeric comparison so oversized input cannot overflow.
  if [ "${#m}" -gt 9 ] || [ "$m" -eq 0 ]; then
    m=$FM_TASK_INBOX_BUSY_MAX_DEFAULT
  fi
  printf '%s' "$m"
}

# Persist before returning the new count, so a fresh watcher continues the same
# bounded wait. A removed or acknowledged record is a quiet no-op.
fm_task_inbox_record_busy() {  # <state-dir> <task-id> <record-path>
  local dir base previous count
  dir=$(fm_task_inbox_dir "$1" "$2")
  base=${3##*/}
  { IFS=$'\t' read -r previous count < "$dir/.busy-state"; } 2>/dev/null || true
  [ "${previous:-}" = "$base" ] || count=0
  case "${count:-}" in ''|*[!0-9]*) count=0 ;; esac
  [ -f "$3" ] || { printf '0'; return 0; }
  count=$((count + 1))
  if ! { printf '%s\t%s\n' "$base" "$count" > "$dir/.busy-state"; } 2>/dev/null; then
    [ -f "$3" ] || { printf '0'; return 0; }
    return 1
  fi
  printf '%s' "$count"
}

fm_task_inbox_clear_busy() {  # <state-dir> <task-id>
  local dir
  dir=$(fm_task_inbox_dir "$1" "$2")
  rm -f "$dir/.busy-state" 2>/dev/null
}

fm_task_inbox_dir() {  # <state-dir> <task-id>
  printf '%s/%s.inbox' "$1" "$2"
}

fm_task_inbox_handled_dir() {  # <state-dir> <task-id>
  printf '%s/%s.inbox/handled' "$1" "$2"
}

fm_task_inbox_history_dir() {  # <active-inbox-dir>
  printf '%s/steering-history/%s' "${1%/*}" "${1##*/}"
}

fm_task_inbox_retire() (  # <state-dir> <task-id>; caller holds task metadata lock
  local dir archive lock sub record name
  dir=$(fm_task_inbox_dir "$1" "$2")
  [ -e "$dir" ] || [ -L "$dir" ] || return 0
  [ -d "$dir" ] && [ ! -L "$dir" ] && [ ! -L "$dir/handled" ] || return 1
  lock="$dir/.seq.lock"
  fm_task_inbox_lock_acquire "$lock" || return 1
  trap 'fm_lock_release "$lock" || true' EXIT
  archive=$(fm_task_inbox_history_dir "$dir")
  for sub in '' /handled; do
    for record in "$dir$sub"/*.msg; do
      [ -e "$record" ] || [ -L "$record" ] || continue
      name=${record##*/}
      fm_task_inbox_seq_of "$name" >/dev/null || continue
      [ -f "$record" ] && [ ! -L "$record" ] || return 1
      [ ! -L "${archive%/*}" ] && [ ! -L "$archive" ] && [ ! -L "$archive$sub" ] || return 1
      (umask 077; mkdir -p -- "$archive$sub") || return 1
      [ ! -e "$archive$sub/$name" ] && [ ! -L "$archive$sub/$name" ] || return 1
      mv -- "$record" "$archive$sub/$name" || return 1
    done
  done
  rm -rf -- "$dir"
)

# Numeric sequence of one record basename, or fail for a non-record name.
fm_task_inbox_seq_of() {  # <basename>
  local n=${1%.msg}
  [ "$n" != "$1" ] || return 1
  case "$n" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' "$((10#$n))"
}

# Next unused sequence. Caller must hold .seq.lock.
fm_task_inbox_next_seq() {  # <inbox-dir>
  local dir=$1 max=0 d f n history
  history=$(fm_task_inbox_history_dir "$dir")
  for d in "$dir" "$dir/handled" "$history" "$history/handled"; do
    for f in "$d"/*.msg; do
      [ -e "$f" ] || continue
      n=$(fm_task_inbox_seq_of "${f##*/}") || continue
      [ "$n" -le "$max" ] || max=$n
    done
  done
  printf '%03d' "$((max + 1))"
}

fm_task_inbox_lock_acquire() {  # <lock-path>
  local lock=$1 wait=${FM_TASK_INBOX_LOCK_WAIT_SECS:-$FM_TASK_INBOX_LOCK_WAIT_DEFAULT}
  local probe
  case "$wait" in ''|*[!0-9]*) wait=$FM_TASK_INBOX_LOCK_WAIT_DEFAULT ;; esac
  probe=$(mktemp "${lock%/*}/.lock-probe.XXXXXX") || return 1
  rm -f "$probe" || return 1
  if [ ! -e "$lock" ] && [ ! -L "$lock" ]; then
    fm_lock_try_create "$lock" && return 0
  fi
  fm_lock_acquire_wait_max "$lock" "$wait"
}

# Write one record into the next sequence slot: temp-write, then atomic
# rename. Prints the record path. Caller must hold .seq.lock.
_fm_task_inbox_write_record_locked() {  # <inbox-dir> <text> [delivery-mode] [provenance]
  local dir=$1 text=$2 delivery_mode=${3:-} provenance=${4:-} seq tmp rec status=0
  seq=$(fm_task_inbox_next_seq "$dir")
  rec="$dir/$seq.msg"
  tmp=$(mktemp "$dir/.staging.XXXXXX") || return 1
  {
    printf 'schema=%s\n' "$FM_TASK_INBOX_SCHEMA"
    printf 'at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    [ "$delivery_mode" != fire-and-forget ] || printf 'delivery=fire-and-forget\n'
    [ -z "$provenance" ] || printf '%s\n' "$provenance"
    printf -- '--\n'
    printf '%s' "$text"
  } > "$tmp" && mv "$tmp" "$rec" || status=1
  [ "$status" -eq 0 ] || { rm -f "$tmp"; return 1; }
  printf '%s' "$rec"
}

# Durably enqueue one steer: temp-write, then atomic rename into the next
# sequence slot. Prints the record path. Fails without a partial record.
fm_task_inbox_write() {  # <state-dir> <task-id> <text> [delivery-mode] [provenance]
  local state=$1 task=$2 text=$3 delivery_mode=${4:-} provenance=${5:-} dir lock rec status=0
  dir=$(fm_task_inbox_dir "$state" "$task")
  mkdir -p "$dir/handled" || return 1
  lock="$dir/.seq.lock"
  fm_task_inbox_lock_acquire "$lock" || return 1
  rec=$(_fm_task_inbox_write_record_locked "$dir" "$text" "$delivery_mode" "$provenance") || status=1
  fm_lock_release "$lock"
  [ "$status" -eq 0 ] || return 1
  printf '%s' "$rec"
}

# Durably enqueue one steer at most once: when a record with the exact same
# body already exists - unhandled or already acknowledged in handled/ - no new
# record is written and the existing record's path is printed instead.
# Dependency publications may additionally match the same origin and status
# across the addressed and observer message formats, including handled records.
# This is the enqueue primitive for a transport that can fail with completion
# unknown (the remote steer leg over ssh): the caller's safe recovery is to run
# the same enqueue again, and this dedup is what makes the re-run land on the
# same record instead of a duplicate the worker would act on twice. Two
# distinct logical requests never collapse in practice because a marked
# secondmate request embeds a per-request correlation token in its body. The
# local plane keeps plain fm_task_inbox_write: its outcome is synchronous, so
# a repeated identical local steer is a deliberate new instruction.
fm_task_inbox_write_idempotent() {  # <state-dir> <task-id> <text> [delivery-mode] [origin] [publication] [provenance]
  local dir lock rec status=0
  dir=$(fm_task_inbox_dir "$1" "$2")
  mkdir -p "$dir/handled" || return 1
  lock="$dir/.seq.lock"
  fm_task_inbox_lock_acquire "$lock" || return 1
  rec=$(fm_task_inbox_find_message "$@") || status=$?
  if [ "$status" -eq 1 ]; then
    status=0
    rec=$(_fm_task_inbox_write_record_locked "$dir" "$3" "${4:-}" "${7:-}") || status=1
  fi
  fm_lock_release "$lock"
  [ "$status" -eq 0 ] || return 1
  printf '%s' "$rec"
}

# Read-only lookup of a durable receipt, pending or acknowledged.
# Returns 1 for no matching record and 2 when the inbox cannot be inspected.
fm_task_inbox_find_line_prefix() {  # <state-dir> <task-id> <literal prefix at the start of a body line>
  [ -n "$3" ] || return 2
  fm_task_inbox_find_message "$1" "$2" "$3" '' '' '' '' line-prefix
}

fm_task_inbox_find_message() {  # <state-dir> <task-id> <text> [delivery-mode] [origin] [publication] [provenance] [line-prefix]
  local dir text=$3 delivery_mode=${4:-} origin=${5:-} publication=${6:-} f body header previous identity mate child
  local request_header="Task ${5:-} is waiting for your response. Its current status:" request_identity=''
  local read_status result=1
  if [[ "$text" = "$request_header"$'\n'*$'\n''Wait identity: '* ]]; then
    request_identity=${text##*$'\n'}
  fi
  dir=$(fm_task_inbox_dir "$1" "$2")
  [ -e "$dir" ] || return 1
  [ -d "$dir" ] && [ -r "$dir" ] && [ -x "$dir" ] || return 2
  if [ -e "$dir/handled" ] && ! { [ -d "$dir/handled" ] && [ -r "$dir/handled" ] && [ -x "$dir/handled" ]; }; then
    return 2
  fi
  for f in "$dir"/*.msg "$dir/handled"/*.msg; do
    [ -e "$f" ] || f="$dir/handled/${f##*/}"
    [ -e "$f" ] || continue
    # Preserve trailing newlines in the exact message and tolerate an
    # acknowledgement that moves its file while this lookup is reading.
    read_status=0
    body=$(fm_task_inbox_body "$f" "$delivery_mode" 2>/dev/null && printf '.') || read_status=$?
    if [ "$read_status" -eq 2 ] && [ "${f%/*}" = "$dir" ]; then
      f="$dir/handled/${f##*/}"
      read_status=0
      body=$(fm_task_inbox_body "$f" "$delivery_mode" 2>/dev/null && printf '.') || read_status=$?
    fi
    case "$read_status" in
      0) ;;
      1) continue ;;
      *) result=2; continue ;;
    esac
    if [ "${8:-}" = line-prefix ]; then
      [[ $'\n'"${body%.}" == *$'\n'"$text"* ]] || continue
    elif [ "${body%.}" != "$text" ]; then
      [ -n "$origin" ] && [ -n "$publication" ] || continue
      { IFS= read -r header; IFS= read -r previous; IFS= read -r identity; } <<< "${body%.}" || true
      case "$header" in
        "Task $origin sent you this status:"|"Your dependency $origin published this status:") ;;
        "$request_header")
          if [ -n "$request_identity" ] && [[ "$identity" = 'Wait identity: '* ]]; then
            # A retry can carry a reworded status. A reopened wait can carry
            # the same status as before, but must get its own request.
            [ "$identity" = "$request_identity" ] || continue
            previous=$publication
          fi
          ;;
        'Your declared pause condition has been reached.'*)
          [ "$previous" = "Task $origin: $publication" ] || continue
          previous=$publication
          ;;
        *)
          [[ "$origin" = *:* ]] || continue
          mate=${origin%%:*}; child=${origin#*:}
          [ "$header" = "Task $mate sent you this status:" ] || continue
          [[ "$previous" = *" [from=$child]" ]] || continue
          previous=${previous%" [from=$child]"}
          previous=${previous//"data/remote-secondmates/$mate/data/"/data/}
          ;;
      esac
      [ "$previous" = "$publication" ] || continue
    fi
    [ ! -e "$dir/handled/${f##*/}" ] || f="$dir/handled/${f##*/}"
    printf '%s' "$f"
    return 0
  done
  return "$result"
}

# The exact enqueued text back out of a record.
# An optional delivery mode filters the same open record. Return 1 for a mode
# mismatch, or 2 if the record could not be read completely.
fm_task_inbox_body() {  # <record-path> [delivery-mode]
  local line mode=''
  [ -f "$1" ] || return 2
  {
    while IFS= read -r line; do
      case "$line" in
        delivery=fire-and-forget) mode=fire-and-forget ;;
        --)
          if [ "$#" -gt 1 ] && [ "$mode" != "$2" ]; then return 1; fi
          cat || return 2
          return 0
          ;;
      esac
    done
  } < "$1" || return 2
  return 2
}

# The constant self-describing doorbell line for the inbox containing a record.
# It names the inbox by the literal "$FM_TASK_INBOX", which bin/fm-spawn.sh
# exports into every launch as the inbox's absolute path, so the worker can
# resolve it from its own environment even after losing its brief context.
# The short `<task>.inbox` name follows as the fallback for a worker launched
# before that export, whose brief carries the full path (bin/fm-dod-lib.sh
# role contract, bin/fm-brief.sh inbox section). No absolute path is printed,
# so the line's length never grows with the home's depth: a long line wraps
# past what a harness composer read can prove, and a Herdr submit then reports
# it did not reach the pane on every re-ring. The leading `: ` is the POSIX
# shell no-op, so the same line typed into a pane whose agent has exited (a
# bare shell) runs nothing; see the dead-pane note in the header. A
# non-printable inbox name fails without output so terminal controls never
# reach the pane's line discipline.
fm_task_inbox_doorbell_line() {  # <record-path>
  local dir=${1%/*} abs name quoted LC_ALL=C
  abs=$(cd "$dir" 2>/dev/null && pwd) || abs=$dir
  abs=${abs%/handled}
  name=${abs##*/}
  case "$name" in
    ''|*[![:print:]]*) return 1 ;;
  esac
  quoted=$(printf '%s' "$name" | sed "s/'/'\\\\''/g")
  printf ": Firstmate instruction waiting: list \"\$FM_TASK_INBOX\"/*.msg in your '%s' steering inbox, read and act on each in numeric order, then mv each into its handled/." \
    "$quoted"
}

# Ring the doorbell, best-effort: one endpoint-liveness pre-check, one advisory
# composer pre-check, then the backend's submit machinery with a minimal retry
# budget. Returns 0 for confirmed submission, 1 when the composer holds
# someone else's text (or our doorbell while the agent is busy), 2 when
# submission could not be confirmed, and 3 when the endpoint is dead or missing.
# The acknowledgement move remains the proof the recipient handled the record.
# The skip is deliberately narrow: only an exact `pending` verdict can defer,
# because there our Enter could submit someone's real half-typed content.
# `pending-unproven` and `unknown` still ring - the worst outcome is a garbled
# CONSTANT line the worker recovers semantically, while skipping on ambiguous
# verdicts would starve a harness whose idle screen the classifier cannot
# positively identify (that classifier is advisory here by design).
# A pending composer holding exactly our own doorbell line is a previous ring
# whose Enter never landed, so on an agent not reported busy it is submitted
# rather than skipped; skipping it would block every later ring. On both paths
# a lost first Enter gets one confirmed retry.
fm_task_inbox_ring() {  # <backend> <target> <record-path> [expected-label]
  local backend=$1 target=$2 rec=$3 label=${4:-} line cstate verdict attempt
  case "$(fm_backend_agent_state "$backend" "$target" 2>/dev/null || true)" in
    dead|missing) return 3 ;;
  esac
  if ! line=$(fm_task_inbox_doorbell_line "$rec"); then
    return 2
  fi
  cstate=$(fm_backend_composer_state "$backend" "$target" "$label" 2>/dev/null) || cstate=unknown
  case "$cstate" in
    pending)
      fm_task_inbox_composer_holds "$backend" "$target" "$line" "$label" \
        && [ "$(fm_backend_busy_state "$backend" "$target" 2>/dev/null)" != busy ] \
        || return 1
      for attempt in 1 2; do
        fm_backend_send_key "$backend" "$target" Enter "$label" >/dev/null 2>&1 || return 2
        sleep 0.3
        cstate=$(fm_backend_composer_state "$backend" "$target" "$label" 2>/dev/null) || return 2
        [ "$cstate" != empty ] || return 0
        [ "$attempt" = 1 ] && [ "$cstate" = pending ] &&
          fm_task_inbox_composer_holds "$backend" "$target" "$line" "$label" &&
          [ "$(fm_backend_busy_state "$backend" "$target" 2>/dev/null)" != busy ] || return 2
      done
      ;;
  esac
  # Accepted residual race: terminal input and Enter are separate delivery
  # steps, so an agent exiting after the liveness check could leave a bare
  # shell only a suffix; the `: ` prefix protects complete lines only. Do not
  # add process-bound atomic delivery here unless an incident reopens this.
  if ! verdict=$(fm_backend_send_text_submit "$backend" "$target" "$line" 2 0.4 0.3 "$label" 2>/dev/null); then
    return 2
  fi
  [ "$verdict" = empty ] || return 2
}

# Whether the composer's content, ignoring line wrapping, is exactly <line>.
fm_task_inbox_composer_holds() {  # <backend> <target> <line> [expected-label]
  local cap held
  fm_backend_source "$1" || return 1
  cap=$(fm_backend_capture "$1" "$2" "$FM_COMPOSER_CAPTURE_LINES" "${4:-}" 2>/dev/null) || return 1
  held=$(fm_composer_extract_selected_content styled=0 "$cap") || return 1
  [ -n "$held" ] && [ "$(printf '%s' "$held" | tr -d '[:space:]')" = "$(printf '%s' "$3" | tr -d '[:space:]')" ]
}

fm_task_inbox_is_fire_and_forget() {  # <record-path>
  local rec=$1
  if [ ! -f "$rec" ]; then
    rec="${rec%/*}/handled/${rec##*/}"
    [ -f "$rec" ] || return 1
  fi
  awk '
    $0 == "--" { exit }
    $0 == "delivery=fire-and-forget" { found=1 }
    END { exit(found ? 0 : 1) }
  ' "$rec"
}

# Oldest escalation-tracked unhandled record, or fail when none is due.
fm_task_inbox_oldest_unhandled() {  # <state-dir> <task-id>
  local dir best='' best_n=0 f n
  dir=$(fm_task_inbox_dir "$1" "$2")
  for f in "$dir"/*.msg; do
    [ -e "$f" ] || continue
    fm_task_inbox_is_fire_and_forget "$f" && continue
    n=$(fm_task_inbox_seq_of "${f##*/}") || continue
    if [ -z "$best" ] || [ "$n" -lt "$best_n" ]; then
      best=$f
      best_n=$n
    fi
  done
  [ -n "$best" ] || return 1
  printf '%s' "$best"
}

# Owe a fire-and-forget record its one retry ring (see the header). A newer
# mark replaces an older one: a ring names the whole inbox, not one record.
fm_task_inbox_mark_retry() {  # <state-dir> <task-id> <record-path>
  local dir
  dir=$(fm_task_inbox_dir "$1" "$2")
  { printf '%s\n' "${3##*/}" > "$dir/.retry-ring"; } 2>/dev/null
}

# Spend the retry mark after its ring, only while it still names that record:
# a newer mark written meanwhile is owed its own retry and survives. Fails only
# when the processed record's mark stays behind.
fm_task_inbox_clear_retry() {  # <state-dir> <task-id> <record-path>
  local dir
  dir=$(fm_task_inbox_dir "$1" "$2")
  [ "$(cat "$dir/.retry-ring" 2>/dev/null)" = "${3##*/}" ] || return 0
  rm -f "$dir/.retry-ring" 2>/dev/null
}

# The re-ring ladder decision for one task. Prints exactly one of:
#   quiet                     nothing due (healthy, within grace or spacing,
#                             or already escalated for the current oldest)
#   ring <record-path>        one doorbell re-ring is due
#   escalate <record-path> <count>   attempt budget spent; surface as stale
#   retry <record-path>       a fire-and-forget record's one retry ring is due
# An empty inbox also resets the ladder bookkeeping so the next message starts
# a fresh ladder.
fm_task_inbox_due_action() {  # <state-dir> <task-id>
  local dir oldest base now grace max ladder rec_base count last
  dir=$(fm_task_inbox_dir "$1" "$2")
  if ! oldest=$(fm_task_inbox_oldest_unhandled "$1" "$2"); then
    rm -f "$dir/.ring-state" "$dir/.escalated" "$dir/.busy-state" 2>/dev/null || true
    # The one retry ring exists only while config/wait-no-turns is present.
    # Absent, a mark is left untouched and the inbox stays quiet, as before.
    if [ -e "${FM_CONFIG_OVERRIDE:-${FM_HOME:-}/config}/wait-no-turns" ]; then
      base=$(cat "$dir/.retry-ring" 2>/dev/null || true)
      if ! fm_task_inbox_seq_of "$base" >/dev/null || [ ! -f "$dir/$base" ]; then
        rm -f "$dir/.retry-ring" 2>/dev/null || true
      elif [ "$(fm_path_age "$dir/.retry-ring")" -ge "$(fm_task_inbox_grace_secs)" ]; then
        printf 'retry %s' "$dir/$base"
        return 0
      fi
    fi
    printf 'quiet'
    return 0
  fi
  base=${oldest##*/}
  grace=$(fm_task_inbox_grace_secs)
  if [ "$(fm_path_age "$oldest")" -lt "$grace" ]; then
    printf 'quiet'
    return 0
  fi
  count=0
  last=0
  ladder=$(cat "$dir/.ring-state" 2>/dev/null || true)
  IFS=$'\t' read -r rec_base count last <<EOF
$ladder
EOF
  if [ -n "$rec_base" ] && [ "$rec_base" != "$base" ]; then
    count=0
    last=0
  fi
  case "$count" in ''|*[!0-9]*) count=0 ;; esac
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  if [ "$(cat "$dir/.escalated" 2>/dev/null || true)" = "$base" ]; then
    printf 'quiet'
    return 0
  fi
  max=$(fm_task_inbox_ring_max)
  if [ "$count" -ge "$max" ]; then
    printf 'escalate %s %s' "$oldest" "$count"
    return 0
  fi
  now=$(date +%s)
  if [ "$((now - last))" -lt "$grace" ]; then
    printf 'quiet'
    return 0
  fi
  printf 'ring %s' "$oldest"
}

# Advance the ladder after a delivery attempt. A failed ring or a composer-
# protected skip still consumes budget so neither an unreadable pane nor a
# permanently blocked composer can retry silently forever. A positively dead or
# missing endpoint never enters the ladder: the watcher escalates it directly.
# A concurrently removed inbox is a successful no-op; otherwise failure means
# the caller must surface the unwritable ladder while the record remains
# unhandled.
fm_task_inbox_record_ring() {  # <state-dir> <task-id> <record-path>
  local dir base ladder rec_base count last
  dir=$(fm_task_inbox_dir "$1" "$2")
  base=${3##*/}
  count=0
  ladder=$(cat "$dir/.ring-state" 2>/dev/null || true)
  IFS=$'\t' read -r rec_base count last <<EOF
$ladder
EOF
  [ "$rec_base" = "$base" ] || count=0
  case "$count" in ''|*[!0-9]*) count=0 ;; esac
  [ -d "$dir" ] || return 0
  if ! { printf '%s\t%s\t%s\n' "$base" "$((count + 1))" "$(date +%s)" > "$dir/.ring-state"; } 2>/dev/null; then
    [ -d "$dir" ] || return 0
    return 1
  fi
}

# Mark the current oldest as escalated after its stale wake is durably queued,
# suppressing another wake on later polls. Wake-before-marker ordering favors
# at-least-once recovery: a crash or marker failure can cause a rare duplicate;
# stuck-crewmate-recovery owns the message from here.
fm_task_inbox_record_escalated() {  # <state-dir> <task-id> <record-path>
  local dir
  dir=$(fm_task_inbox_dir "$1" "$2")
  [ -d "$dir" ] || return 0
  if ! { printf '%s\n' "${3##*/}" > "$dir/.escalated"; } 2>/dev/null; then
    [ -d "$dir" ] || return 0
    return 1
  fi
}

fm_task_inbox_escalation_pending() {  # <inbox-directory> -> unacknowledged record name
  local dir=$1 base
  [ -f "$dir/.escalated" ] && [ ! -L "$dir/.escalated" ] || return 1
  IFS= read -r base < "$dir/.escalated" && fm_task_inbox_seq_of "$base" >/dev/null || return 1
  [ -f "$dir/$base" ] && [ ! -L "$dir/$base" ] || return 1
  printf '%s\n' "$base"
}
